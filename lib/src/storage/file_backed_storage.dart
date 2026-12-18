import 'dart:io';

import 'package:framework/framework_core.dart' show StorageService, LogService;
import 'package:path_provider/path_provider.dart';

import '../diagnostics/sync_log_redactor.dart';

/// 基于文件的 [StorageService] 实现，用作 outbox 的默认持久化后端。
///
/// 选文件而非 Keychain / SharedPreferences：outbox 可能存较大的记录，
/// Keychain 体积受限且慢，SharedPreferences 会在启动时全量载入内存拖慢冷启动；
/// 文件无大小压力、app 私有（与本地数据库同一信任级别）。
///
/// 每个 key 一个文件，存于 `<应用支持目录>/[subdir]/`。目录在首次访问时惰性创建，
/// 故构造是同步的，可直接 `init(outboxStorage: FileBackedStorage())`。
class FileBackedStorage implements StorageService {
  FileBackedStorage({this.subdir = 'sync_engine'});

  final String subdir;
  Directory? _dir;

  static const _logTag = 'SyncEngine.FileStorage';

  Future<Directory> _ensureDir() async {
    final cached = _dir;
    if (cached != null) return cached;
    final base = await getApplicationSupportDirectory();
    final d = Directory('${base.path}/$subdir');
    if (!await d.exists()) await d.create(recursive: true);
    return _dir = d;
  }

  File _file(Directory dir, String key) => File('${dir.path}/$key');

  @override
  Future<bool> setString(String key, String value) async {
    try {
      final dir = await _ensureDir();
      await _file(dir, key).writeAsString(value);
      return true;
    } catch (e, st) {
      LogService.instance.error(
        _logTag,
        'setString failed | key_hash=${SyncLogRedactor.identityHash(key)} '
        '${SyncLogRedactor.errorSummary(e)}',
        stackTrace: st,
      );
      return false;
    }
  }

  @override
  Future<String?> getString(String key) async {
    try {
      final dir = await _ensureDir();
      final f = _file(dir, key);
      return await f.exists() ? await f.readAsString() : null;
    } catch (e, st) {
      LogService.instance.error(
        _logTag,
        'getString failed | key_hash=${SyncLogRedactor.identityHash(key)} '
        '${SyncLogRedactor.errorSummary(e)}',
        stackTrace: st,
      );
      return null;
    }
  }

  @override
  Future<void> remove(String key) async {
    try {
      final dir = await _ensureDir();
      final f = _file(dir, key);
      if (await f.exists()) await f.delete();
    } catch (e, st) {
      LogService.instance.error(
        _logTag,
        'remove failed | key_hash=${SyncLogRedactor.identityHash(key)} '
        '${SyncLogRedactor.errorSummary(e)}',
        stackTrace: st,
      );
    }
  }

  @override
  Future<bool> exists(String key) async {
    final dir = await _ensureDir();
    return _file(dir, key).exists();
  }
}
