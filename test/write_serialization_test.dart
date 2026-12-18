import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:cloud_kit_database/cloud_kit_database.dart';

import 'package:sync_engine/src/crypto/encryptor.dart';
import 'package:sync_engine/src/sync_coordinator.dart';

/// 记录写入并发度的伪后端：saveRecord 中故意让出事件循环，
/// 若写操作未被串行化，inFlight 会 >1。
class _RecordingDb extends CloudKitDatabase {
  int inFlight = 0;
  int maxConcurrent = 0;
  final List<String> saved = [];
  final firstWriteStarted = Completer<void>();
  final releaseFirstWrite = Completer<void>();

  @override
  Future<void> setContainerId(String containerId) async {}

  @override
  Future<void> saveRecord({
    required String recordType,
    required String recordName,
    required Map<String, dynamic> data,
    Map<String, String> assetPaths = const {},
  }) async {
    inFlight++;
    if (inFlight > maxConcurrent) maxConcurrent = inFlight;
    if (!firstWriteStarted.isCompleted) {
      firstWriteStarted.complete();
      await releaseFirstWrite.future;
    }
    await Future<void>.delayed(Duration.zero); // 制造交错机会
    await Future<void>.delayed(Duration.zero);
    saved.add(recordName);
    inFlight--;
  }
}

void main() {
  final key = Uint8List.fromList(List.generate(32, (i) => i + 1));

  SyncRecord rec(String id) => SyncRecord(
    id: id,
    collection: 'c',
    data: const {},
    updatedAt: DateTime.fromMillisecondsSinceEpoch(0),
  );

  test('单条与批量推送共用串行写链：任一时刻最多一个写在途', () async {
    final db = _RecordingDb();
    SyncCoordinator.instance.debugConfigure(
      db: db,
      encryptor: DataEncryptor.fromKey(key),
    );

    // 批量与单条并发触发（单条现在返回可 await 的真实完成 Future）
    final batch = SyncCoordinator.instance.pushRecords([
      rec('a'),
      rec('b'),
      rec('c'),
    ]);
    final single = SyncCoordinator.instance.pushRecord(rec('d'));

    await db.firstWriteStarted.future;
    await Future<void>.delayed(Duration.zero);
    expect(db.maxConcurrent, 1, reason: '首条上传挂起时后续写不得进入后端');
    expect(db.saved, isEmpty);
    db.releaseFirstWrite.complete();
    final result = await batch;
    final singleOk = await single;

    expect(db.maxConcurrent, 1, reason: 'P1：写操作必须串行，不得并发写后端');
    expect(singleOk, isTrue, reason: 'pushRecord 可 await 且反映真实成败');
    expect(result.successCount, 3);
    expect(db.saved.length, 4);
  });
}
