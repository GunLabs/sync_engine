import 'dart:convert';

import 'package:crypto/crypto.dart';

/// 同步引擎日志允许输出的稳定摘要。
///
/// 原始标识和异常正文只参与本地 hash 计算，绝不作为日志字段输出。
abstract final class SyncLogRedactor {
  static const _hashDomain = 'sync_engine_log_v1:';

  static String identityHash(Object? value) =>
      _hash(value?.toString() ?? 'null');

  static String errorSummary(Object? error) {
    final type = error?.runtimeType.toString() ?? 'null';
    return 'error_type=$type error_hash=${_hash(error?.toString() ?? 'null')}';
  }

  static String _hash(String value) {
    final bytes = utf8.encode('$_hashDomain$value');
    return sha256.convert(bytes).toString().substring(0, 16);
  }
}
