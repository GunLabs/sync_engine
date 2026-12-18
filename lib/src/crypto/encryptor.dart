import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:encrypt/encrypt.dart';
import 'key_manager.dart';

/// 端到端加密器。
///
/// **读取**永远按格式前缀双路自动分流：
///   - `v2:<ivB64>:<cipher+tag B64>` → AES-GCM（认证加密，可检测篡改/损坏）
///   - `<ivB64>:<cipherB64>`（无前缀）→ 旧 AES-CBC
///
/// **写入**由 [writeAuthenticated] 控制，用于灰度迁移：
///   - `false`（默认，过渡期）：写旧版 **AES-CBC** 格式，确保尚未升级、只会读 CBC 的旧客户端
///     仍能读到新写入的数据（旧客户端读不到会触发其历史「自动删孤儿」逻辑而丢数据）。
///   - `true`（旧版淘汰后）：写 **AES-GCM**，获得防篡改的认证加密。
///
/// 迁移两阶段：先发只读 GCM + 写 CBC 的版本并等其渗透，再由 app 传 `writeAuthenticated: true` 翻转。
/// base64 字母表不含 `:`，故 IV 段不会出现冒号，`v2:` 前缀与旧格式无歧义。
class DataEncryptor {
  /// AES-GCM 格式前缀。后续如需再演进格式，新增 `v3:` 等并在 [decrypt] 分流即可。
  static const _v2Prefix = 'v2:';

  /// GCM nonce 长度（标准 96-bit）。
  static const _gcmIvLength = 12;

  /// CBC IV 长度（128-bit 块）。
  static const _cbcIvLength = 16;

  final Encrypter _gcm; // 读 + （翻转后）写
  final Encrypter _cbc; // 读 + （过渡期）写
  final bool _writeAuthenticated;

  DataEncryptor._(Uint8List keyBytes, {required bool writeAuthenticated})
      : _gcm = Encrypter(AES(Key(keyBytes), mode: AESMode.gcm)),
        _cbc = Encrypter(AES(Key(keyBytes), mode: AESMode.cbc)),
        _writeAuthenticated = writeAuthenticated;

  /// 用已知密钥创建（仅供测试，绕过 KeyManager/Keychain）。
  /// 测试默认写 GCM，便于断言认证特性；生产默认见 [create]。
  @visibleForTesting
  factory DataEncryptor.fromKey(
    Uint8List keyBytes, {
    bool writeAuthenticated = true,
  }) =>
      DataEncryptor._(keyBytes, writeAuthenticated: writeAuthenticated);

  /// 生产创建。默认 [writeAuthenticated] = false（过渡期写 CBC，兼容旧客户端读取）。
  static Future<DataEncryptor> create({bool writeAuthenticated = false}) async {
    final Uint8List keyBytes = await KeyManager.instance.getMainKey();
    return DataEncryptor._(keyBytes, writeAuthenticated: writeAuthenticated);
  }

  /// 加密字节。格式由 [writeAuthenticated] 决定（GCM 带 `v2:` 前缀 / CBC 无前缀）。
  String encrypt(Uint8List data) {
    if (_writeAuthenticated) {
      final iv = IV.fromSecureRandom(_gcmIvLength);
      return '$_v2Prefix${iv.base64}:${_gcm.encryptBytes(data, iv: iv).base64}';
    }
    // 过渡期：写旧版 AES-CBC 格式（无前缀），与历史数据及旧客户端读取兼容。
    final iv = IV.fromSecureRandom(_cbcIvLength);
    return '${iv.base64}:${_cbc.encryptBytes(data, iv: iv).base64}';
  }

  /// 加密字符串。
  String encryptString(String text) {
    return encrypt(Uint8List.fromList(utf8.encode(text)));
  }

  /// 解密。按前缀自动选择 GCM(新) 或 CBC(旧)。
  ///
  /// GCM tag 校验失败会抛异常——调用方必须把「解密失败」当作密钥不匹配/数据损坏处理，
  /// **绝不能据此删除数据**（密钥错误与篡改在密文层面不可区分）。
  Uint8List decrypt(String combined) {
    if (combined.startsWith(_v2Prefix)) {
      return _split(
        combined.substring(_v2Prefix.length),
        _gcm,
        'Invalid v2 encrypted format',
      );
    }
    // 旧 AES-CBC 数据。
    return _split(combined, _cbc, 'Invalid encrypted format');
  }

  Uint8List _split(String body, Encrypter encrypter, String errMsg) {
    final sep = body.indexOf(':');
    if (sep <= 0 || sep == body.length - 1) throw FormatException(errMsg);
    final iv = IV.fromBase64(body.substring(0, sep));
    final encrypted = Encrypted.fromBase64(body.substring(sep + 1));
    return Uint8List.fromList(encrypter.decryptBytes(encrypted, iv: iv));
  }

  /// 解密为字符串。
  String decryptToString(String combined) {
    return utf8.decode(decrypt(combined));
  }
}
