import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:cloud_kit_database/cloud_kit_database.dart';

import 'package:sync_engine/src/crypto/encryptor.dart';
import 'package:sync_engine/src/sync_coordinator.dart';

/// 伪 CloudKit 后端：返回预置记录，并记录所有删除调用。
class _FakeDb extends CloudKitDatabase {
  final List<Map<Object?, Object?>> records;
  final List<String> deleted = [];

  _FakeDb(this.records);

  @override
  Future<void> setContainerId(String containerId) async {}

  @override
  Future<List<Map<Object?, Object?>>> queryRecords({
    required String recordType,
  }) async => records;

  @override
  Future<void> deleteRecord({required String recordName}) async {
    deleted.add(recordName);
  }
}

void main() {
  // 固定测试密钥（32 字节，不触碰 KeyManager/Keychain）
  final key = Uint8List.fromList(List.generate(32, (i) => i + 1));

  test('pullRecords：解密失败的记录被跳过且绝不删除云端，正常记录仍返回', () async {
    final enc = DataEncryptor.fromKey(key);

    final good = SyncRecord(
      id: 'g1',
      collection: 'notes',
      data: const {'k': 'v'},
      updatedAt: DateTime.fromMillisecondsSinceEpoch(0),
    );

    final fake = _FakeDb([
      {'recordName': 'bad1', 'payload': 'not-a-valid-cipher'}, // 解密必失败
      {'recordName': 'g1', 'payload': enc.encryptString(good.toJson())},
    ]);

    SyncCoordinator.instance.debugConfigure(db: fake, encryptor: enc);

    final result = await SyncCoordinator.instance.pullRecords(silent: true);

    expect(result.map((r) => r.id), ['g1'], reason: '坏记录被跳过，好记录返回');
    expect(fake.deleted, isEmpty, reason: 'P0 回归：解密失败绝不删除云端记录');
  });
}
