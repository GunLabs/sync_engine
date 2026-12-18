import 'package:flutter_test/flutter_test.dart';
import 'package:sync_engine/sync_engine.dart';

void main() {
  test('批量推送结果明确区分成功、部分成功、失败与空批次', () {
    const success = SyncBatchPushResult(successCount: 2, totalCount: 2);
    const partial = SyncBatchPushResult(successCount: 1, totalCount: 2);
    const failure = SyncBatchPushResult(successCount: 0, totalCount: 2);
    const empty = SyncBatchPushResult(successCount: 0, totalCount: 0);

    expect(success.isSuccess, isTrue);
    expect(success.isPartial, isFalse);
    expect(partial.isPartial, isTrue);
    expect(partial.isFailure, isFalse);
    expect(failure.isFailure, isTrue);
    expect(empty.isEmpty, isTrue);
    expect(empty.isFailure, isFalse);
  });
}
