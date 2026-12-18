import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:cloud_kit_database/cloud_kit_database.dart';
import 'package:framework/framework_core.dart' show StorageService;

import 'package:sync_engine/src/crypto/encryptor.dart';
import 'package:sync_engine/src/sync_coordinator.dart';

const _outboxKey = 'sync_engine.outbox.v1';

/// 内存 StorageService。
class _FakeStorage implements StorageService {
  _FakeStorage([Map<String, String>? seed]) : _m = {...?seed};
  final Map<String, String> _m;
  bool rejectWrites = false;
  bool throwWrites = false;
  Completer<void>? nextWriteStarted;
  Completer<void>? nextWriteGate;

  @override
  Future<bool> setString(String key, String value) async {
    final gate = nextWriteGate;
    nextWriteGate = null;
    nextWriteStarted?.complete();
    nextWriteStarted = null;
    if (gate != null) await gate.future;
    if (throwWrites) throw StateError('storage unavailable');
    if (rejectWrites) return false;
    _m[key] = value;
    return true;
  }

  @override
  Future<String?> getString(String key) async => _m[key];

  @override
  Future<void> remove(String key) async => _m.remove(key);

  @override
  Future<bool> exists(String key) async => _m.containsKey(key);

  /// 当前 outbox 里的 record id 集合（解析存储内容）。
  Set<String> pendingIds() {
    final raw = _m[_outboxKey];
    if (raw == null || raw.isEmpty) return {};
    return (jsonDecode(raw) as Map).values
        .map((value) => SyncRecord.fromJson(value as String).id)
        .toSet();
  }
}

/// 伪后端：记录保存；fail=true 时 saveRecord 抛错。
class _FakeDb extends CloudKitDatabase {
  _FakeDb({this.fail = false});
  bool fail;
  final List<String> saved = [];
  final List<Map<String, dynamic>> savedData = [];
  final List<Completer<void>> gates = [];
  int calls = 0;
  int? failOnCall;

  @override
  Future<void> setContainerId(String containerId) async {}

  @override
  Future<void> saveRecord({
    required String recordType,
    required String recordName,
    required Map<String, dynamic> data,
    Map<String, String> assetPaths = const {},
  }) async {
    final call = calls++;
    if (call < gates.length) await gates[call].future;
    if (fail || call == failOnCall) throw Exception('boom');
    saved.add(recordName);
    savedData.add(data);
  }
}

void main() {
  final key = Uint8List.fromList(List.generate(32, (i) => i + 1));
  DataEncryptor enc() => DataEncryptor.fromKey(key);

  SyncRecord rec(String id) => SyncRecord(
    id: id,
    collection: 'c',
    data: const {'k': 'v'},
    updatedAt: DateTime.fromMillisecondsSinceEpoch(0),
  );

  test('old_ack_retains_latest_pending', () async {
    final db = _FakeDb()..failOnCall = 1;
    db.gates.addAll([Completer<void>(), Completer<void>()]);
    final storage = _FakeStorage();
    final coordinator = SyncCoordinator.instance;
    coordinator.debugConfigure(db: db, encryptor: enc());
    await coordinator.debugSetupOutbox(storage);
    final v1 = rec('same');
    final v2 = SyncRecord(
      id: v1.id,
      collection: v1.collection,
      data: const {'k': 'new'},
      updatedAt: v1.updatedAt,
    );
    final first = coordinator.pushRecord(v1);
    await Future<void>.delayed(Duration.zero);
    final second = coordinator.pushRecord(v2);
    await Future<void>.delayed(Duration.zero);
    db.gates[0].complete();
    expect(await first, isTrue);
    db.gates[1].complete();
    expect(await second, isFalse);
    expect(storage.pendingIds(), {'same'});
    final pending = await coordinator.readPendingRecords();
    expect(pending.single.toJson(), v2.toJson());
  });

  test('enqueue_waits_for_ack_storage_commit', () async {
    final db = _FakeDb()..failOnCall = 1;
    db.gates.add(Completer<void>());
    final storage = _FakeStorage();
    final coordinator = SyncCoordinator.instance;
    coordinator.debugConfigure(db: db, encryptor: enc());
    await coordinator.debugSetupOutbox(storage);
    final v1 = rec('storage-gate');
    final v2 = SyncRecord(
      id: v1.id,
      collection: v1.collection,
      data: const {'k': 'latest'},
      updatedAt: v1.updatedAt,
    );
    final first = coordinator.pushRecord(v1);
    await Future<void>.delayed(Duration.zero);
    final started = Completer<void>();
    final gate = Completer<void>();
    storage.nextWriteStarted = started;
    storage.nextWriteGate = gate;
    db.gates.single.complete();
    await started.future;
    final second = coordinator.pushRecord(v2);
    await Future<void>.delayed(Duration.zero);
    expect(
      (await coordinator.readPendingRecords()).single.toJson(),
      v1.toJson(),
    );
    gate.complete();
    expect(await first, isTrue);
    expect(await second, isFalse);
    expect(
      (await coordinator.readPendingRecords()).single.toJson(),
      v2.toJson(),
    );
    expect((jsonDecode(storage._m[_outboxKey]!) as Map).values, [v2.toJson()]);
  });

  test('ack_uses_payload_captured_before_upload', () async {
    final db = _FakeDb()..failOnCall = 1;
    db.gates.add(Completer<void>());
    final coordinator = SyncCoordinator.instance;
    coordinator.debugConfigure(db: db, encryptor: enc());
    await coordinator.debugSetupOutbox(_FakeStorage());
    final record = SyncRecord(
      id: 'mutable',
      collection: 'c',
      data: {'k': 'before'},
      updatedAt: DateTime.fromMillisecondsSinceEpoch(0),
    );
    final first = coordinator.pushRecord(record);
    await Future<void>.delayed(Duration.zero);
    record.data['k'] = 'after';
    final second = coordinator.pushRecord(record);
    await Future<void>.delayed(Duration.zero);
    db.gates.single.complete();
    expect(await first, isTrue);
    expect(await second, isFalse);
    expect((await coordinator.readPendingRecords()).single.data, {
      'k': 'after',
    });
  });

  for (final batch in [false, true]) {
    test(
      'enqueue_captures_mutable_payload_${batch ? 'batch' : 'single'}',
      () async {
        final db = _FakeDb();
        final storage = _FakeStorage();
        final coordinator = SyncCoordinator.instance;
        coordinator.debugConfigure(db: db, encryptor: enc());
        await coordinator.debugSetupOutbox(storage);
        final record = SyncRecord(
          id: 'mutable-enqueue',
          collection: 'c',
          data: {'k': 'queued'},
          updatedAt: DateTime.fromMillisecondsSinceEpoch(0),
        );
        final push = batch
            ? coordinator.pushRecords([record])
            : coordinator.pushRecord(record);
        record.data['k'] = 'changed';
        await push;
        expect(storage.pendingIds(), isEmpty);
        final uploaded = SyncRecord.fromJson(
          enc().decryptToString(db.savedData.single['payload'] as String),
        );
        expect(uploaded.data, {'k': 'queued'});
      },
    );
  }

  test('collection_scopes_ack', () async {
    final db = _FakeDb()..failOnCall = 1;
    db.gates.add(Completer<void>());
    final storage = _FakeStorage();
    final coordinator = SyncCoordinator.instance;
    coordinator.debugConfigure(db: db, encryptor: enc());
    await coordinator.debugSetupOutbox(storage);
    final note = rec('shared');
    final folder = SyncRecord(
      id: note.id,
      collection: 'folders',
      data: note.data,
      updatedAt: note.updatedAt,
    );
    final first = coordinator.pushRecord(note);
    await Future<void>.delayed(Duration.zero);
    final second = coordinator.pushRecord(folder);
    await Future<void>.delayed(Duration.zero);
    db.gates[0].complete();
    expect(await first, isTrue);
    expect(await second, isFalse);
    expect((jsonDecode(storage._m[_outboxKey]!) as Map).values, [
      folder.toJson(),
    ]);
  });

  test('legacy_id_key_migrates_before_removal', () async {
    final pending = rec('legacy');
    final storage = _FakeStorage({
      _outboxKey: jsonEncode({pending.id: pending.toJson()}),
    });
    final db = _FakeDb(fail: true);
    SyncCoordinator.instance.debugConfigure(db: db, encryptor: enc());
    await SyncCoordinator.instance.debugSetupOutbox(storage);
    expect((jsonDecode(storage._m[_outboxKey]!) as Map).keys, [
      jsonEncode([pending.collection, pending.id]),
    ]);
    await SyncCoordinator.instance.acknowledgePendingRecord(pending);
    expect(storage.pendingIds(), isEmpty);
  });

  for (final newer in [false, true]) {
    test(
      'migration_keeps_canonical_${newer ? 'newer' : 'equal_time'}',
      () async {
        final canonical = rec('collision');
        final legacy = SyncRecord(
          id: canonical.id,
          collection: canonical.collection,
          data: const {'k': 'old'},
          updatedAt: DateTime.fromMillisecondsSinceEpoch(newer ? -1 : 0),
        );
        final storage = _FakeStorage({
          _outboxKey: jsonEncode({
            canonical.id: legacy.toJson(),
            jsonEncode([canonical.collection, canonical.id]): canonical
                .toJson(),
          }),
        });
        SyncCoordinator.instance.debugConfigure(
          db: _FakeDb(fail: true),
          encryptor: enc(),
        );
        await SyncCoordinator.instance.debugSetupOutbox(storage);
        expect((jsonDecode(storage._m[_outboxKey]!) as Map).values, [
          canonical.toJson(),
        ]);
      },
    );
  }

  for (final throws in [false, true]) {
    test(
      'failed_migration_preserves_source_${throws ? 'throw' : 'false'}',
      () async {
        final pending = rec('legacy');
        final raw = jsonEncode({pending.id: pending.toJson()});
        final storage = _FakeStorage({_outboxKey: raw})
          ..throwWrites = throws
          ..rejectWrites = !throws;
        SyncCoordinator.instance.debugConfigure(
          db: _FakeDb(),
          encryptor: enc(),
        );
        await expectLater(
          SyncCoordinator.instance.debugSetupOutbox(storage),
          throwsA(isA<StateError>()),
        );
        expect(storage._m[_outboxKey], raw);
      },
    );

    test(
      'failed_ack_write_retains_pending_${throws ? 'throw' : 'false'}',
      () async {
        final db = _FakeDb()..gates.add(Completer<void>());
        final storage = _FakeStorage();
        final coordinator = SyncCoordinator.instance;
        coordinator.debugConfigure(db: db, encryptor: enc());
        await coordinator.debugSetupOutbox(storage);
        final pending = rec('persist');
        final push = coordinator.pushRecord(pending);
        await Future<void>.delayed(Duration.zero);
        storage.throwWrites = throws;
        storage.rejectWrites = !throws;
        final failed = expectLater(push, throwsA(isA<StateError>()));
        db.gates.single.complete();
        await failed;
        expect(storage.pendingIds(), {'persist'});
        final records = await coordinator.readPendingRecords();
        expect(records.single.toJson(), pending.toJson());
        storage.throwWrites = storage.rejectWrites = false;
        await coordinator.acknowledgePendingRecord(pending);
        expect(storage.pendingIds(), isEmpty);
      },
    );
  }

  test('init_retries_after_failed_outbox_migration', () async {
    final pending = rec('retry');
    final raw = jsonEncode({pending.id: pending.toJson()});
    final storage = _FakeStorage({_outboxKey: raw})..rejectWrites = true;
    final db = _FakeDb();
    final coordinator = SyncCoordinator.instance;
    coordinator.debugConfigure(db: db, encryptor: enc());
    await expectLater(
      coordinator.init(containerId: 'test', outboxStorage: storage),
      throwsA(isA<StateError>()),
    );
    expect(storage._m[_outboxKey], raw);

    storage.rejectWrites = false;
    await coordinator.init(containerId: 'test', outboxStorage: storage);
    expect(await coordinator.pushRecord(rec('new')), isTrue);
    expect(db.saved, ['retry', 'new']);
    expect(storage.pendingIds(), isEmpty);
  });

  test('replay_can_be_disabled_without_acknowledging_pending', () async {
    final pending = rec('compat');
    final raw = jsonEncode({
      jsonEncode(['c', 'compat']): pending.toJson(),
    });
    final storage = _FakeStorage({_outboxKey: raw});
    final db = _FakeDb();
    final coordinator = SyncCoordinator.instance;
    coordinator.debugConfigure(db: db, encryptor: enc());
    await coordinator.debugSetupOutbox(storage, replayOutboxOnInit: false);
    final records = await coordinator.readPendingRecords();
    expect(records.single.toJson(), pending.toJson());
    expect(db.saved, isEmpty);
    expect(storage._m[_outboxKey], raw);
  });

  test('malformed_entry_survives_migration_and_valid_ack', () async {
    final pending = rec('valid');
    final storage = _FakeStorage({
      _outboxKey: jsonEncode({
        pending.id: pending.toJson(),
        'broken': '{invalid',
        'unknown': 42,
      }),
    });
    SyncCoordinator.instance.debugConfigure(db: _FakeDb(), encryptor: enc());
    await SyncCoordinator.instance.debugSetupOutbox(storage);
    expect(jsonDecode(storage._m[_outboxKey]!), {
      'broken': '{invalid',
      'unknown': 42,
    });
  });

  for (final legacy in [false, true]) {
    test(
      'invalid_key_blocks_${legacy ? 'migration' : 'enqueue'}_overwrite',
      () async {
        final pending = rec('blocked');
        final raw = jsonEncode({
          jsonEncode(['c', 'blocked']): 42,
          if (legacy) pending.id: pending.toJson(),
        });
        final storage = _FakeStorage({_outboxKey: raw});
        final coordinator = SyncCoordinator.instance;
        coordinator.debugConfigure(db: _FakeDb(), encryptor: enc());
        if (legacy) {
          await expectLater(
            coordinator.debugSetupOutbox(storage),
            throwsA(isA<StateError>()),
          );
        } else {
          await coordinator.debugSetupOutbox(storage);
          await expectLater(
            coordinator.pushRecord(pending),
            throwsA(isA<StateError>()),
          );
        }
        expect(storage._m[_outboxKey], raw);
      },
    );
  }

  test('unreadable_source_blocks_new_writes', () async {
    final storage = _FakeStorage({_outboxKey: '{invalid'});
    final coordinator = SyncCoordinator.instance;
    final db = _FakeDb();
    coordinator.debugConfigure(db: db, encryptor: enc());
    await expectLater(
      coordinator.debugSetupOutbox(storage),
      throwsFormatException,
    );
    await expectLater(
      coordinator.pushRecord(rec('new')),
      throwsA(isA<StateError>()),
    );
    expect(storage._m[_outboxKey], '{invalid');
    expect(db.saved, isEmpty);
  });

  test('failed_enqueue_preserves_memory_and_does_not_upload', () async {
    final storage = _FakeStorage()..rejectWrites = true;
    final db = _FakeDb();
    final coordinator = SyncCoordinator.instance;
    coordinator.debugConfigure(db: db, encryptor: enc());
    await coordinator.debugSetupOutbox(storage);
    final pending = rec('write-failure');
    await expectLater(
      coordinator.pushRecord(pending),
      throwsA(isA<StateError>()),
    );
    final records = await coordinator.readPendingRecords();
    expect(records.single.toJson(), pending.toJson());
    expect(db.saved, isEmpty);
  });

  test('batch_ack_failure_reports_error', () async {
    final storage = _FakeStorage();
    final db = _FakeDb()..gates.add(Completer<void>());
    final coordinator = SyncCoordinator.instance;
    coordinator.debugConfigure(db: db, encryptor: enc());
    await coordinator.debugSetupOutbox(storage);
    final statuses = <SyncStatus>[];
    final subscription = coordinator.statusStream.listen(statuses.add);
    try {
      final batch = coordinator.pushRecords([rec('batch')]);
      await Future<void>.delayed(Duration.zero);
      storage.rejectWrites = true;
      final failed = expectLater(batch, throwsA(isA<StateError>()));
      db.gates.single.complete();
      await failed;
      await Future<void>.delayed(Duration.zero);
      expect(statuses.last, SyncStatus.error);
      expect((await coordinator.readPendingRecords()).single.id, 'batch');
    } finally {
      await subscription.cancel();
    }
  });

  test('推送成功后记录从 outbox 出队', () async {
    final db = _FakeDb();
    final storage = _FakeStorage();
    SyncCoordinator.instance.debugConfigure(db: db, encryptor: enc());
    await SyncCoordinator.instance.debugSetupOutbox(storage);

    final ok = await SyncCoordinator.instance.pushRecord(rec('r1'));

    expect(ok, isTrue);
    expect(db.saved, ['r1']);
    expect(storage.pendingIds(), isEmpty, reason: '成功后必须出队');
  });

  test('推送失败时记录保留在 outbox（崩溃可重放）', () async {
    final db = _FakeDb(fail: true);
    final storage = _FakeStorage();
    SyncCoordinator.instance.debugConfigure(db: db, encryptor: enc());
    await SyncCoordinator.instance.debugSetupOutbox(storage);

    final ok = await SyncCoordinator.instance.pushRecord(rec('r2'));

    expect(ok, isFalse);
    expect(db.saved, isEmpty);
    expect(storage.pendingIds(), {'r2'}, reason: '失败必须保留以便重放');
  });

  test('init 重放：崩溃残留的未推送项被自动补推并出队', () async {
    // 预置一条「上次崩溃前未推送」的记录
    final pending = rec('r3');
    final storage = _FakeStorage({
      _outboxKey: jsonEncode({pending.id: pending.toJson()}),
    });
    final db = _FakeDb();

    SyncCoordinator.instance.debugConfigure(db: db, encryptor: enc());
    await SyncCoordinator.instance.debugSetupOutbox(storage); // load + replay

    expect(db.saved, ['r3'], reason: '重启后应补推未完成项');
    expect(storage.pendingIds(), isEmpty, reason: '补推成功后出队');
  });
}
