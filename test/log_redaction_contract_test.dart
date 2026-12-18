import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sync_engine/src/diagnostics/sync_log_redactor.dart';

void main() {
  test('同步引擎日志源码不输出 record ID、storage key 或异常对象', () {
    const files = [
      'lib/src/sync_coordinator.dart',
      'lib/src/storage/file_backed_storage.dart',
    ];

    for (final path in files) {
      final source = File(path).readAsStringSync();
      expect(source, isNot(contains('error: e')), reason: path);
      expect(source, isNot(contains(r'error: error')), reason: path);
    }

    final coordinator = File(files[0]).readAsStringSync();
    for (final forbidden in [
      r"'Deleted record: $recordName'",
      r"'Uploading ${record.id} to CloudKit...'",
      r"'Success: ${record.id}'",
      r"'Push failed for ${record.id}'",
    ]) {
      expect(coordinator, isNot(contains(forbidden)), reason: forbidden);
    }

    final storage = File(files[1]).readAsStringSync();
    for (final forbidden in [
      r"'setString failed (key=$key)'",
      r"'getString failed (key=$key)'",
      r"'remove failed (key=$key)'",
    ]) {
      expect(storage, isNot(contains(forbidden)), reason: forbidden);
    }
  });

  test('错误摘要仅包含运行时类型和 hash', () {
    const rawUuid = '550e8400-e29b-41d4-a716-446655440000';
    const rawError = 'account=private@example.com URL=https://private.example';

    final summary = SyncLogRedactor.errorSummary(StateError(rawError));
    final identity = SyncLogRedactor.identityHash(rawUuid);

    expect(summary, contains('error_type=StateError'));
    expect(summary, contains('error_hash='));
    expect(summary, isNot(contains(rawError)));
    expect(summary, isNot(contains('private.example')));
    expect(identity, isNot(contains(rawUuid)));
  });
}
