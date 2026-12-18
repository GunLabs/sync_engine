import 'dart:async';
import 'package:flutter/services.dart';
import 'package:framework/framework_core.dart' show StorageService;

import 'package:cloud_kit_database/cloud_kit_database.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sync_engine/src/crypto/encryptor.dart';
import 'package:sync_engine/sync_engine.dart';

final class VersionedCloud extends CloudKitDatabase {
  final records = <String, Map<String, dynamic>>{};
  final tags = <String, int>{};
  int conditionalWrites = 0;
  int fetches = 0;
  Object? fetchError;
  Object? saveError;
  String? tagOverride;
  Future<void> Function()? beforeConditionalSave;

  @override
  Future<CloudKitRecordSnapshot?> fetchRecord({
    required String recordType,
    required String recordName,
  }) async {
    fetches++;
    if (fetchError case final error?) throw error;
    final data = records[recordName];
    if (data == null) return null;
    return CloudKitRecordSnapshot(
      recordType: recordType,
      recordName: recordName,
      recordChangeTag: tagOverride ?? tags[recordName].toString(),
      data: Map.of(data),
    );
  }

  @override
  Future<bool> saveRecordConditionally({
    required String recordType,
    required String recordName,
    required Map<String, dynamic> data,
    required String? expectedChangeTag,
    Map<String, String> assetPaths = const {},
  }) async {
    conditionalWrites++;
    if (saveError case final error?) throw error;
    await beforeConditionalSave?.call();
    if (tags[recordName]?.toString() != expectedChangeTag) return false;
    await saveRecord(
      recordType: recordType,
      recordName: recordName,
      data: data,
    );
    return true;
  }

  @override
  Future<void> saveRecord({
    required String recordType,
    required String recordName,
    required Map<String, dynamic> data,
    Map<String, String> assetPaths = const {},
  }) async {
    records[recordName] = Map.of(data);
    tags[recordName] = (tags[recordName] ?? 0) + 1;
  }
}

class MemoryOutbox implements StorageService {
  final values = <String, String>{};
  @override
  Future<bool> setString(String key, String value) async {
    values[key] = value;
    return true;
  }

  @override
  Future<String?> getString(String key) async => values[key];
  @override
  Future<void> remove(String key) async {
    values.remove(key);
  }

  @override
  Future<bool> exists(String key) async => values.containsKey(key);
}

void main() {
  final encryptor = DataEncryptor.fromKey(
    Uint8List.fromList(List.filled(32, 7)),
  );
  final coordinator = SyncCoordinator.instance;

  setUp(
    () =>
        coordinator.debugSetupOutbox(MemoryOutbox(), replayOutboxOnInit: false),
  );

  SyncRecord record(int version, {bool deleted = false}) => SyncRecord(
    id: 'same-note',
    collection: 'notes',
    updatedAt: DateTime.fromMillisecondsSinceEpoch(version),
    isDeleted: deleted,
    data: {'title': 'v$version'},
  );

  Future<void> seed(VersionedCloud cloud, SyncRecord value) => cloud.saveRecord(
    recordType: 'EncryptedData',
    recordName: value.id,
    data: {
      'collection': value.collection,
      'payload': encryptor.encryptString(value.toJson()),
      'updatedAt': value.updatedAt.millisecondsSinceEpoch,
      'version': 1,
    },
  );

  Future<SyncPushResult> push(VersionedCloud cloud, SyncRecord value) {
    coordinator.debugConfigure(db: cloud, encryptor: encryptor);
    return coordinator.pushRecordConditionally(
      value,
      compareRecords: (a, b) => a.updatedAt.compareTo(b.updatedAt),
    );
  }

  test('空云 create 与较旧云 update 条件成功', () async {
    final cloud = VersionedCloud();
    expect((await push(cloud, record(1))).kind, SyncPushKind.uploaded);
    expect((await push(cloud, record(2))).kind, SyncPushKind.uploaded);
    expect(cloud.tags['same-note'], 2);
    expect(cloud.conditionalWrites, 2);
    expect(
      cloud.records['same-note']!.keys,
      unorderedEquals(['collection', 'payload', 'updatedAt', 'version']),
    );
  });

  test('比较后并发出现新版，CAS 拒绝后重新读取云胜者', () async {
    final cloud = VersionedCloud();
    await seed(cloud, record(1));
    cloud.beforeConditionalSave = () async {
      cloud.beforeConditionalSave = null;
      await seed(cloud, record(3));
    };
    final result = await push(cloud, record(2));
    expect(result.kind, SyncPushKind.remoteWinner);
    expect(result.remoteRecord!.updatedAt, record(3).updatedAt);
    expect(cloud.conditionalWrites, 1);
    expect(cloud.fetches, 2);
  });

  test('持续 CAS 冲突最多三轮，不冒充 uploaded', () async {
    final cloud = VersionedCloud();
    await seed(cloud, record(1));
    cloud.beforeConditionalSave = () => seed(cloud, record(1));
    final result = await push(cloud, record(2));
    expect(result.kind, SyncPushKind.failed);
    expect(result.failure, SyncPushFailure.conflict);
    expect(cloud.fetches, 3);
    expect(cloud.conditionalWrites, 3);
    expect(
      (await coordinator.readPendingRecords()).single.toJson(),
      record(2).toJson(),
    );
  });

  test('旧 cloud winner 清理只匹配旧文件快照，不清新入队内容', () async {
    final cloud = VersionedCloud();
    await seed(cloud, record(2));
    expect((await push(cloud, record(1))).kind, SyncPushKind.remoteWinner);
    final started = Completer<void>();
    final gate = Completer<void>();
    cloud.beforeConditionalSave = () async {
      started.complete();
      await gate.future;
    };
    final newer = push(cloud, record(3));
    await started.future;
    await coordinator.acknowledgePendingRecord(record(1));
    expect(
      (await coordinator.readPendingRecords()).single.toJson(),
      record(3).toJson(),
    );
    gate.complete();
    expect((await newer).kind, SyncPushKind.uploaded);
    expect(await coordinator.readPendingRecords(), isEmpty);
  });

  test('create 竞态不覆写随后创建的新版', () async {
    final cloud = VersionedCloud();
    cloud.beforeConditionalSave = () async {
      cloud.beforeConditionalSave = null;
      await seed(cloud, record(3, deleted: true));
    };
    expect((await push(cloud, record(2))).kind, SyncPushKind.remoteWinner);
    expect(cloud.tags['same-note'], 1);
    expect(await coordinator.readPendingRecords(), hasLength(1));
  });

  for (final failure in [
    StateError('network'),
    UnsupportedError('platform'),
    MissingPluginException(),
    PlatformException(code: 'UNAVAILABLE'),
  ]) {
    test('fetch error 不当作 absent create: ${failure.runtimeType}', () async {
      final cloud = VersionedCloud()..fetchError = failure;
      final result = await push(cloud, record(2));
      expect(result.kind, SyncPushKind.failed);
      expect(
        result.failure,
        failure is StateError
            ? SyncPushFailure.transport
            : SyncPushFailure.unsupported,
      );
      expect(cloud.conditionalWrites, 0);
    });
  }

  test('已有云记录没有系统 tag 时禁止保存', () async {
    final cloud = VersionedCloud()..tagOverride = '';
    await seed(cloud, record(1));
    final result = await push(cloud, record(2));
    expect(result.failure, SyncPushFailure.invalidRecord);
    expect(cloud.conditionalWrites, 0);
  });

  test('无法解密的云记录保留并返回失败', () async {
    final cloud = VersionedCloud();
    await cloud.saveRecord(
      recordType: 'EncryptedData',
      recordName: 'same-note',
      data: {'collection': 'notes', 'payload': 'invalid'},
    );
    expect(
      (await push(cloud, record(2))).failure,
      SyncPushFailure.invalidRecord,
    );
    expect(cloud.conditionalWrites, 0);
  });

  for (final bad in ['id', 'collection', 'outerCollection']) {
    test('解密后身份不匹配禁止覆盖 $bad', () async {
      final cloud = VersionedCloud();
      final remote = SyncRecord(
        id: bad == 'id' ? 'different' : 'same-note',
        collection: bad == 'collection' ? 'templates' : 'notes',
        data: {},
        updatedAt: record(1).updatedAt,
      );
      await cloud.saveRecord(
        recordType: 'EncryptedData',
        recordName: 'same-note',
        data: {
          'collection': bad == 'outerCollection' ? 'templates' : 'notes',
          'payload': encryptor.encryptString(remote.toJson()),
        },
      );
      expect(
        (await push(cloud, record(2))).failure,
        SyncPushFailure.invalidRecord,
      );
      expect(cloud.conditionalWrites, 0);
      expect(await coordinator.readPendingRecords(), hasLength(1));
    });
  }

  test('conditional save 平台不支持时不调用旧无条件写入', () async {
    final cloud = VersionedCloud()..saveError = UnsupportedError('unavailable');
    expect((await push(cloud, record(2))).failure, SyncPushFailure.unsupported);
    expect(cloud.records, isEmpty);
    expect(await coordinator.readPendingRecords(), hasLength(1));
  });

  for (final deleted in [false, true]) {
    test('旧 pending 不覆盖云新版 deleted=$deleted', () async {
      final cloud = VersionedCloud();
      final remote = record(2, deleted: deleted);
      await cloud.saveRecord(
        recordType: 'EncryptedData',
        recordName: remote.id,
        data: {
          'collection': 'notes',
          'payload': encryptor.encryptString(remote.toJson()),
          'updatedAt': 2,
          'version': 1,
        },
      );
      coordinator.debugConfigure(db: cloud, encryptor: encryptor);
      final result = await coordinator.pushRecordConditionally(
        record(1),
        compareRecords: (a, b) => a.updatedAt.compareTo(b.updatedAt),
      );
      expect(result.kind, SyncPushKind.remoteWinner);
      expect(result.remoteRecord!.toJson(), remote.toJson());
      final saved = SyncRecord.fromJson(
        encryptor.decryptToString(
          cloud.records[remote.id]!['payload'] as String,
        ),
      );
      expect(saved.toJson(), remote.toJson());
      expect(cloud.tags[remote.id], 1);
    });
  }
}
