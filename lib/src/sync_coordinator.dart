import 'dart:convert';
import 'dart:async';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart'
    show MissingPluginException, PlatformException;
import 'package:framework/framework_core.dart' show LogService, StorageService;
import 'package:cloud_kit_database/cloud_kit_database.dart';

import 'crypto/encryptor.dart';
import 'diagnostics/sync_log_redactor.dart';

enum SyncStatus { idle, syncing, success, error }

enum SyncPushKind { uploaded, remoteWinner, failed }

enum SyncPushFailure {
  notReady,
  unsupported,
  invalidRecord,
  transport,
  conflict,
}

/// 远端胜者需由调用方持久应用，不能视作上传 ACK。
class SyncPushResult {
  const SyncPushResult.uploaded()
    : kind = SyncPushKind.uploaded,
      remoteRecord = null,
      failure = null;
  const SyncPushResult.remoteWinner(SyncRecord record)
    : kind = SyncPushKind.remoteWinner,
      remoteRecord = record,
      failure = null;
  const SyncPushResult.failed(SyncPushFailure reason)
    : kind = SyncPushKind.failed,
      remoteRecord = null,
      failure = reason;

  final SyncPushKind kind;
  final SyncRecord? remoteRecord;
  final SyncPushFailure? failure;
}

/// 同步进度信息（用于批量推送/拉取时向 UI 报告进度）
class SyncProgress {
  final int current;
  final int total;
  final String? currentRecordId;

  SyncProgress({
    required this.current,
    required this.total,
    this.currentRecordId,
  });

  double get percentage => total > 0 ? current / total : 0.0;

  @override
  String toString() => 'SyncProgress($current/$total)';
}

/// 批量推送结果。
class SyncBatchPushResult {
  final int successCount;
  final int totalCount;

  const SyncBatchPushResult({
    required this.successCount,
    required this.totalCount,
  });

  bool get isSuccess => successCount == totalCount;
  bool get isEmpty => totalCount == 0;
  bool get isPartial => successCount > 0 && successCount < totalCount;
  bool get isFailure => totalCount > 0 && successCount == 0;
}

// Definition of a generic record to be synced
class SyncRecord {
  final String id;
  final String collection; // e.g. 'notes', 'folders'
  final Map<String, dynamic> data;
  final DateTime updatedAt;
  final bool isDeleted;

  SyncRecord({
    required this.id,
    required this.collection,
    required this.data,
    required this.updatedAt,
    this.isDeleted = false,
  });

  String toJson() => jsonEncode({
    'id': id,
    'collection': collection,
    'data': data,
    'updatedAt': updatedAt.millisecondsSinceEpoch,
    'isDeleted': isDeleted,
  });

  static SyncRecord fromJson(String json) {
    final map = jsonDecode(json);
    return SyncRecord(
      id: map['id'],
      collection: map['collection'],
      data: map['data'],
      updatedAt: DateTime.fromMillisecondsSinceEpoch(map['updatedAt']),
      isDeleted: map['isDeleted'] ?? false,
    );
  }
}

/// 同步协调器（进程级单例）。
///
/// 默认推送保持按 `recordName` 覆盖；条件推送使用调用方版本比较及服务端 CAS。
/// 拉取返回容器全部记录，合并 / 去重 / Last-Write-Wins 由调用方依据 `SyncRecord.updatedAt`
/// 在写入本地库时自行裁决。所有写操作（单条 / 批量 / 删除）经统一串行链，互不并发。
class SyncCoordinator {
  static final SyncCoordinator _instance = SyncCoordinator._internal();
  static SyncCoordinator get instance => _instance;
  SyncCoordinator._internal();

  static const _logTag = 'SyncEngine';

  CloudKitDatabase _db = CloudKitDatabase();
  DataEncryptor? _encryptor;

  /// 持久化推送队列（outbox）。null = 未启用（内存语义，行为同旧版）。
  _Outbox? _outbox;

  /// 仅供测试：注入伪后端 / 加密器，绕过真实 CloudKit 与 Keychain。
  @visibleForTesting
  void debugConfigure({CloudKitDatabase? db, DataEncryptor? encryptor}) {
    if (db != null) _db = db;
    if (encryptor != null) _encryptor = encryptor;
  }

  /// 仅供测试：注入 outbox 存储并执行 load + 重放（模拟 init 的 outbox 装配）。
  @visibleForTesting
  Future<void> debugSetupOutbox(
    StorageService storage, {
    bool replayOutboxOnInit = true,
  }) async {
    await _loadOutbox(storage);
    if (replayOutboxOnInit) await _replayOutbox();
  }

  /// 已初始化使用的 CloudKit 容器 ID（用于检测运行时容器变化）。
  String? _containerId;

  final _statusController = StreamController<SyncStatus>.broadcast();
  Stream<SyncStatus> get statusStream => _statusController.stream;

  /// 同步进度流（批量操作时发出进度事件）
  final _progressController = StreamController<SyncProgress>.broadcast();
  Stream<SyncProgress> get progressStream => _progressController.stream;

  // 所有写操作（单条/批量推送、删除）串行经过此 future 链，
  // 保证任一时刻只有一个 CloudKit 写在途，避免对同一记录的并发竞争。
  Future<void> _writeLock = Future<void>.value();

  // 状态流并发管理：用在途计数驱动 syncing/terminal，避免逐条 emit 抖动；
  // 用单调 token 让新操作作废上一次挂起的 idle 回退，避免 2s 延迟清空互相覆盖。
  int _inFlight = 0;
  bool _windowError = false;
  int _idleToken = 0;

  bool get isReady => _encryptor != null;

  /// 把写操作排进串行链，返回真实完成的 Future（调用方可 await 成败）。
  Future<T> _serialized<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _writeLock = _writeLock.then((_) async {
      try {
        completer.complete(await action());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  /// 单个写操作：开窗 → 串行执行 → 关窗（驱动状态流）。
  Future<bool> _runWrite(Future<bool> Function() action) {
    _beginOp();
    return _serialized(action).then(
      (ok) {
        _endOp(ok: ok);
        return ok;
      },
      onError: (Object e, StackTrace st) {
        _endOp(ok: false);
        throw e;
      },
    );
  }

  void _emitStatus(SyncStatus s) {
    if (!_statusController.isClosed) _statusController.add(s);
  }

  void _beginOp() {
    if (_inFlight == 0) {
      _windowError = false;
      _emitStatus(SyncStatus.syncing);
    }
    _inFlight++;
    _idleToken++; // 作废任何挂起的 idle 回退
  }

  void _endOp({required bool ok}) {
    if (!ok) _windowError = true;
    _inFlight--;
    if (_inFlight <= 0) {
      _inFlight = 0;
      _emitStatus(_windowError ? SyncStatus.error : SyncStatus.success);
      _scheduleIdle();
    }
  }

  void _scheduleIdle() {
    final token = _idleToken;
    Future.delayed(const Duration(seconds: 2), () {
      if (token == _idleToken && _inFlight == 0) {
        _emitStatus(SyncStatus.idle);
      }
    });
  }

  /// Initialize the engine (Load keys)
  ///
  /// [writeAuthenticated] 控制写入加密格式（迁移开关）：
  ///   - false（默认，过渡期）：写旧版 AES-CBC，兼容尚未升级的旧客户端读取。
  ///   - true（旧版淘汰后翻转）：写 AES-GCM 认证加密。
  /// 读取始终自动兼容两种格式，与此开关无关。
  ///
  /// [outboxStorage] 可选的持久化推送队列存储。传入后，未成功推送的记录会落盘，
  /// App 崩溃/被杀后在下次 init 时自动重放，避免丢失。null = 不持久化（行为同旧版）。
  /// [replayOutboxOnInit] 为 false 时只加载队列，供调用方迁移并显式确认。
  Future<void> init({
    required String containerId,
    bool writeAuthenticated = false,
    StorageService? outboxStorage,
    bool replayOutboxOnInit = true,
  }) async {
    if (_containerId != null && isReady) {
      if (_containerId != containerId) {
        // 引擎已用别的容器初始化。运行时切换容器（如多账号）当前不支持——
        // 静默忽略会让调用方误以为已切换，这里显式告警；需要切换应扩展引擎或重启进程。
        LogService.instance.warn(
          _logTag,
          'Already initialized; ignoring re-init.',
        );
      }
      return;
    }

    try {
      // 设置 CloudKit 容器 ID，确保使用正确的容器
      await _db.setContainerId(containerId);
      final encryptor =
          _encryptor ??
          await DataEncryptor.create(writeAuthenticated: writeAuthenticated);
      if (outboxStorage != null) await _loadOutbox(outboxStorage);
      _encryptor = encryptor;
      _containerId = containerId;
      LogService.instance.info(
        _logTag,
        'Initialized with secure key (write=${writeAuthenticated ? 'GCM' : 'CBC'}).',
      );
    } catch (e, st) {
      LogService.instance.error(
        _logTag,
        'Init failed | ${SyncLogRedactor.errorSummary(e)}',
        stackTrace: st,
      );
      rethrow;
    }

    if (outboxStorage != null) {
      // 重放不阻塞 init：未推送项进入串行写链，成功后自动出队。
      if (replayOutboxOnInit) {
        unawaited(
          _replayOutbox().catchError((Object e, StackTrace st) {
            LogService.instance.warn(
              _logTag,
              'Outbox replay failed; pending records retained. | ${SyncLogRedactor.errorSummary(e)}',
              stackTrace: st,
            );
          }),
        );
      }
    }
  }

  Future<void> _loadOutbox(StorageService storage) async {
    _outbox = _Outbox(storage);
    await _outbox!.load();
  }

  /// 读取兼容迁移所需的待推送记录，不上传或确认记录。
  Future<List<SyncRecord>> readPendingRecords() async =>
      _outbox?.pendingRecords() ?? const <SyncRecord>[];

  /// 兼容迁移完成后，仅确认与所给载荷相同的待推送版本。
  Future<void> acknowledgePendingRecord(SyncRecord record) async {
    await _outbox?.removeAcknowledged(record);
  }

  /// 重放 outbox 中所有未完成的推送（成功后从 outbox 删除）。
  Future<void> _replayOutbox() async {
    final pending = _outbox?.pendingRecords() ?? const <SyncRecord>[];
    if (pending.isEmpty) return;
    LogService.instance.info(
      _logTag,
      'Replaying ${pending.length} pending record(s) from outbox.',
    );
    await Future.wait(pending.map((r) => _runWrite(() => _pushAndClear(r))));
  }

  /// 加密并上传单条记录。返回的 Future 在该记录真正写入完成（或失败）后才完成，
  /// 与批量推送 / 删除共用同一条串行写链，保证不会并发写同一记录。
  ///
  /// 若启用了 outbox，记录会在入队前先落盘（崩溃可重放），推送成功后出队。
  Future<bool> pushRecord(SyncRecord record) async {
    if (!isReady) {
      LogService.instance.warn(
        _logTag,
        'pushRecord called but not ready; ignoring.',
      );
      return false;
    }
    final queued = SyncRecord.fromJson(record.toJson());
    await _outbox?.put(queued);
    return _runWrite(() => _pushAndClear(queued));
  }

  /// 严格推送不降级；远端胜者的文件镜像留到调用方持久应用后确认。
  Future<SyncPushResult> pushRecordConditionally(
    SyncRecord record, {
    required int Function(SyncRecord, SyncRecord) compareRecords,
  }) async {
    if (!isReady) return const SyncPushResult.failed(SyncPushFailure.notReady);
    final queued = SyncRecord.fromJson(record.toJson());
    await _outbox?.put(queued);
    var ok = false;
    _beginOp();
    try {
      final result = await _serialized(() async {
        final result = await _executeConditionalPush(queued, compareRecords);
        if (result.kind == SyncPushKind.uploaded) {
          await _outbox?.removeAcknowledged(queued);
        }
        return result;
      });
      ok = result.kind != SyncPushKind.failed;
      return result;
    } finally {
      _endOp(ok: ok);
    }
  }

  /// 推送单条并在成功后从 outbox 出队。
  Future<bool> _pushAndClear(SyncRecord record) async {
    final uploaded = SyncRecord.fromJson(record.toJson());
    final ok = await _executePush(uploaded);
    if (ok) await _outbox?.removeAcknowledged(uploaded);
    return ok;
  }

  /// 批量推送多条记录，带进度回调
  /// [records] 待推送的记录列表
  /// [onProgress] 可选的进度回调
  ///
  /// 整批共用一个状态窗口（一次 syncing → 一次 terminal），逐条进度走 progressStream。
  /// 每条记录仍通过同一条串行写链，与并发的单条推送 / 删除互不交错。
  Future<SyncBatchPushResult> pushRecords(
    List<SyncRecord> records, {
    void Function(SyncProgress progress)? onProgress,
  }) async {
    if (!isReady || records.isEmpty) {
      return const SyncBatchPushResult(successCount: 0, totalCount: 0);
    }

    // 整批先落盘（崩溃后可重放未完成项），再逐条推送、成功即出队。
    final queued = records.map((r) => SyncRecord.fromJson(r.toJson())).toList();
    await _outbox?.putAll(queued);

    _beginOp();
    int successCount = 0;
    var allOk = true;
    try {
      for (int i = 0; i < queued.length; i++) {
        final record = queued[i];
        final ok = await _serialized(() => _pushAndClear(record));
        if (ok) {
          successCount++;
        } else {
          allOk = false;
        }

        final progress = SyncProgress(
          current: i + 1,
          total: records.length,
          currentRecordId: record.id,
        );
        if (!_progressController.isClosed) _progressController.add(progress);
        onProgress?.call(progress);
      }
    } catch (_) {
      allOk = false;
      rethrow;
    } finally {
      _endOp(ok: allOk);
    }

    LogService.instance.info(
      _logTag,
      'Batch push completed: $successCount/${records.length}',
    );
    return SyncBatchPushResult(
      successCount: successCount,
      totalCount: records.length,
    );
  }

  /// 删除 CloudKit 中的记录（同样走串行写链）。
  Future<bool> deleteRecord(String recordName) {
    if (!isReady) return Future.value(false);
    return _runWrite(() => _executeDelete(recordName));
  }

  Future<bool> _executeDelete(String recordName) async {
    try {
      await _db.deleteRecord(recordName: recordName);
      LogService.instance.debug(
        _logTag,
        'Deleted record | record_hash=${SyncLogRedactor.identityHash(recordName)}',
      );
      return true;
    } catch (e, st) {
      LogService.instance.error(
        _logTag,
        'Delete failed | record_hash=${SyncLogRedactor.identityHash(recordName)} '
        '${SyncLogRedactor.errorSummary(e)}',
        stackTrace: st,
      );
      return false;
    }
  }

  Future<SyncPushResult> _executeConditionalPush(
    SyncRecord record,
    int Function(SyncRecord, SyncRecord) compare,
  ) async {
    try {
      compare(record, record);
      for (var attempt = 0; attempt < 3; attempt++) {
        final cloud = await _db.fetchRecord(
          recordType: 'EncryptedData',
          recordName: record.id,
        );
        if (cloud != null) {
          final remote = _decodeConditionalRecord(cloud, record);
          if (compare(remote, record) >= 0)
            return SyncPushResult.remoteWinner(remote);
        }
        final saved = await _db.saveRecordConditionally(
          recordType: 'EncryptedData',
          recordName: record.id,
          expectedChangeTag: cloud?.recordChangeTag,
          data: {
            'collection': record.collection,
            'payload': _encryptor!.encryptString(record.toJson()),
            'updatedAt': record.updatedAt.millisecondsSinceEpoch,
            'version': 1,
          },
        );
        if (saved) return const SyncPushResult.uploaded();
      }
      return const SyncPushResult.failed(SyncPushFailure.conflict);
    } catch (error, stack) {
      LogService.instance.warn(
        _logTag,
        '条件推送失败，保留待同步记录 | ${SyncLogRedactor.errorSummary(error)}',
        stackTrace: stack,
      );
      final reason = switch (error) {
        UnsupportedError() ||
        UnimplementedError() ||
        MissingPluginException() => SyncPushFailure.unsupported,
        PlatformException(code: 'UNAVAILABLE') => SyncPushFailure.unsupported,
        FormatException() => SyncPushFailure.invalidRecord,
        _ => SyncPushFailure.transport,
      };
      return SyncPushResult.failed(reason);
    }
  }

  SyncRecord _decodeConditionalRecord(
    CloudKitRecordSnapshot cloud,
    SyncRecord local,
  ) {
    try {
      if (cloud.recordType != 'EncryptedData' ||
          cloud.recordName != local.id ||
          cloud.recordChangeTag.isEmpty) {
        throw const FormatException('云记录系统身份无效');
      }
      final remote = SyncRecord.fromJson(
        _encryptor!.decryptToString(cloud.data['payload'] as String),
      );
      if (remote.id != local.id ||
          remote.collection != local.collection ||
          cloud.data['collection'] != remote.collection) {
        throw const FormatException('云记录业务身份不匹配');
      }
      return remote;
    } catch (_) {
      throw const FormatException('无法验证云端记录，禁止覆盖');
    }
  }

  /// 纯写入：加密 + 上传，返回成败。不直接触碰状态流（由 _runWrite/_beginOp 统一管理）。
  Future<bool> _executePush(SyncRecord record) async {
    if (!isReady) {
      LogService.instance.warn(
        _logTag,
        'pushRecord called but not ready; ignoring.',
      );
      return false;
    }
    try {
      final jsonString = record.toJson();
      final encryptedPayload = _encryptor!.encryptString(jsonString);

      final data = {
        'collection': record.collection,
        'payload': encryptedPayload,
        'updatedAt': record.updatedAt.millisecondsSinceEpoch,
        'version': 1,
      };

      LogService.instance.debug(
        _logTag,
        'Uploading record | record_hash=${SyncLogRedactor.identityHash(record.id)}',
      );

      await _db.saveRecord(
        recordType: 'EncryptedData',
        recordName: record.id,
        data: data,
      );

      LogService.instance.debug(
        _logTag,
        'Push succeeded | record_hash=${SyncLogRedactor.identityHash(record.id)}',
      );
      return true;
    } catch (e, st) {
      LogService.instance.error(
        _logTag,
        'Push failed | record_hash=${SyncLogRedactor.identityHash(record.id)} '
        '${SyncLogRedactor.errorSummary(e)}',
        stackTrace: st,
      );
      return false;
    }
  }

  /// Download and decrypt records from CloudKit Private Database
  ///
  /// [silent] 为 true 时不发出状态事件
  /// [collection] 可选，按集合类型过滤（如 'tasks', 'categories'）
  Future<List<SyncRecord>> pullRecords({
    bool silent = false,
    String? collection,
  }) async {
    if (!isReady) return [];

    if (!silent) _beginOp();
    try {
      final result = await _pullInternal(collection: collection);
      if (!silent) _endOp(ok: true);
      return result;
    } catch (e, st) {
      // serverRejectedRequest (code 15) 通常表示新容器 Schema 尚未创建，
      // 视为空结果而非错误，等首次 push 时 CloudKit 会自动创建 Schema。
      if (e.toString().contains('serverRejectedRequest')) {
        LogService.instance.info(
          _logTag,
          'Schema not found (new container), treating as empty.',
        );
        if (!silent) _endOp(ok: true);
        return [];
      }
      LogService.instance.error(
        _logTag,
        'Pull failed | ${SyncLogRedactor.errorSummary(e)}',
        stackTrace: st,
      );
      if (!silent) _endOp(ok: false);
      rethrow;
    }
  }

  /// 拉取 + 解密。解密/解析失败的记录仅隔离计数，**绝不删除云端**（见 P0）。
  Future<List<SyncRecord>> _pullInternal({String? collection}) async {
    LogService.instance.debug(_logTag, 'Fetching records from CloudKit...');
    final records = await _db.queryRecords(recordType: 'EncryptedData');
    LogService.instance.debug(_logTag, 'Found ${records.length} records.');

    final result = <SyncRecord>[];
    var undecryptableCount = 0;

    for (final cloudRecord in records) {
      final payload = cloudRecord['payload'];
      if (payload is String) {
        try {
          final jsonString = _encryptor!.decryptToString(payload);
          final record = SyncRecord.fromJson(jsonString);

          // 按 collection 过滤
          if (collection != null && record.collection != collection) continue;

          result.add(record);
        } catch (_) {
          // 解密/解析失败：可能是密钥不匹配（轮换、新设备未同步密钥）或数据损坏。
          // 绝不在此删除云端记录——历史上的「自动删孤儿」会在密钥不对时清空整个云端。
          // 真正的清理留给用户显式操作或带 keyVersion 的迁移任务。
          undecryptableCount++;
        }
      }
    }

    if (undecryptableCount > 0) {
      LogService.instance.warn(
        _logTag,
        'Skipped $undecryptableCount undecryptable record(s); '
        'NOT deleting (possible key mismatch).',
      );
    }

    return result;
  }
}

/// 持久化推送队列。以 JSON `[collection,id]` 为 key 存储记录载荷。
///
/// 落盘的是明文记录（与 app 本地数据库同一信任级别——数据本就存在本地库里，
/// 单独加密 outbox 是无意义的安全表演）。磁盘写入串行化以避免并发覆盖。
///
/// ponytail: 每次改动重写整张 map（O(n) 写）。同步队列通常很小，足够；
/// 若 pending 量级变大，改为「每记录一个文件」即可。
class _Outbox {
  _Outbox(this._storage);

  static const _key = 'sync_engine.outbox.v1';
  static const _logTag = 'SyncEngine.Outbox';

  final StorageService _storage;
  final Map<String, dynamic> _pending = {}; // 保留无法解析的旧项，避免覆盖丢失。
  Future<void> _io = Future<void>.value(); // 串行化磁盘写
  bool _loaded = false;

  static String _recordKey(SyncRecord record) =>
      jsonEncode([record.collection, record.id]);

  SyncRecord? _parse(dynamic value) {
    try {
      return SyncRecord.fromJson(value as String);
    } catch (e, st) {
      LogService.instance.warn(
        _logTag,
        'Invalid pending record; preserving source. | ${SyncLogRedactor.errorSummary(e)}',
        stackTrace: st,
      );
      return null;
    }
  }

  Future<void> load() async {
    try {
      final raw = await _storage.getString(_key);
      if (raw == null || raw.isEmpty) {
        _loaded = true;
        return;
      }
      final map = (jsonDecode(raw) as Map).cast<String, dynamic>();
      _pending
        ..clear()
        ..addAll(map);
    } catch (e, st) {
      // 无法读出整个队列时阻止写入，避免覆盖未知的旧来源。
      LogService.instance.warn(
        _logTag,
        'Failed to load outbox. | ${SyncLogRedactor.errorSummary(e)}',
        stackTrace: st,
      );
      rethrow;
    }
    await _migrateKeys();
    _loaded = true;
  }

  Future<void> _migrateKeys() async {
    final records = <String, SyncRecord>{};
    final next = <String, dynamic>{};
    for (final entry in _pending.entries) {
      final record = _parse(entry.value);
      if (record == null) {
        next[entry.key] = entry.value;
      } else {
        records[entry.key] = record;
      }
    }
    for (final entry in records.entries) {
      final key = _recordKey(entry.value);
      final existing = next.containsKey(key) ? _parse(next[key]) : null;
      if (next.containsKey(key) && existing == null) {
        throw StateError('Outbox migration would overwrite an invalid entry');
      }
      if (existing == null ||
          entry.value.updatedAt.isAfter(existing.updatedAt) ||
          (entry.value.updatedAt == existing.updatedAt && entry.key == key)) {
        next[key] = _pending[entry.key];
      }
    }
    if (jsonEncode(next) == jsonEncode(_pending)) return;
    await _persist(next);
    _pending
      ..clear()
      ..addAll(next);
  }

  List<SyncRecord> pendingRecords() =>
      _pending.values.map(_parse).whereType<SyncRecord>().toList();

  Future<void> put(SyncRecord record) => putAll([record]);

  Future<void> putAll(Iterable<SyncRecord> records) {
    final entries = {
      for (final record in records) _recordKey(record): record.toJson(),
    };
    return _queueIo(() async {
      for (final key in entries.keys) {
        if (_pending.containsKey(key) && _parse(_pending[key]) == null) {
          throw StateError('Outbox write would overwrite an invalid entry');
        }
      }
      _pending.addAll(entries);
      await _persist(_pending);
    });
  }

  Future<void> removeAcknowledged(SyncRecord record) {
    final key = _recordKey(record);
    final uploaded = record.toJson();
    return _queueIo(() async {
      if (_pending[key] != uploaded) return;
      final next = {..._pending}..remove(key);
      await _persist(next);
      _pending.remove(key);
    });
  }

  Future<void> _queueIo(Future<void> Function() action) {
    final result = _io.then((_) {
      if (!_loaded) throw StateError('Outbox has not loaded successfully');
      return action();
    });
    _io = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<void> _persist(Map<String, dynamic> pending) async {
    try {
      if (!await _storage.setString(_key, jsonEncode(pending))) {
        throw StateError('Outbox storage rejected write');
      }
    } catch (e, st) {
      LogService.instance.warn(
        _logTag,
        'Failed to persist outbox. | ${SyncLogRedactor.errorSummary(e)}',
        stackTrace: st,
      );
      rethrow;
    }
  }
}
