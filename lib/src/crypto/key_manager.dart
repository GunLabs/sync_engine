import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:framework/framework_core.dart';
import 'package:path_provider/path_provider.dart';

/// 主加密密钥（AES-256，32 字节）的托管单例，密钥存于 Keychain / Keystore。
///
/// ## 跨设备同步前置条件
/// iOS / macOS 使用 `synchronizable: true`，**依赖用户开启「iCloud 钥匙串」**
/// 才能在多台设备间拿到同一把密钥；用户若未开启，各设备会各自生成独立密钥。
///
/// ## 已知风险：跨设备首启脑裂（暂未处理）
/// 本类的单飞缓存只防**同一进程内**并发。跨设备仍存在竞态：设备 A 生成并写入
/// 密钥后，在 iCloud Keychain **同步到达设备 B 之前**，B 也走首启逻辑生成了
/// **另一把**密钥 → 两端各自加密、互不可解，且**当前没有恢复 / 对账路径**。
/// 若未来出现实际跨设备丢数据，需要单独引入「条件写 + 设备时间戳对账」机制
/// （会改变产品语义，需先与产品确认）。
///
/// ## [deleteKey] 是破坏性操作
/// 删除密钥后，所有用该密钥加密的数据将**永久不可解**，无法找回。
class KeyManager {
  static final KeyManager _instance = KeyManager._internal();
  static KeyManager get instance => _instance;
  KeyManager._internal();

  static const AndroidOptions _androidOptions = AndroidOptions();

  static const IOSOptions _iosOptions = IOSOptions(
    accessibility: KeychainAccessibility.first_unlock,
    synchronizable: true,
  );

  // macOS 沙盒 / Debug 签名下 Data Protection Keychain 需要
  // keychain-access-groups entitlement，否则会 -34018。
  // 改用 legacy login keychain（usesDataProtectionKeychain: false）。
  static const MacOsOptions _macOsOptions = MacOsOptions(
    accessibility: KeychainAccessibility.first_unlock,
    synchronizable: true,
    usesDataProtectionKeychain: false,
  );

  static const MacOsOptions _macOsLocalOptions = MacOsOptions(
    accessibility: KeychainAccessibility.first_unlock,
    synchronizable: false,
    usesDataProtectionKeychain: false,
  );

  // 选项统一在构造器配好，read/write/delete 不再各自传，
  // 杜绝某处选项不一致（如漏配 synchronizable）导致查不到已存密钥。
  final _storage = const FlutterSecureStorage(
    aOptions: _androidOptions,
    iOptions: _iosOptions,
    mOptions: _macOsOptions,
  );

  final _macOsLocalStorage = const FlutterSecureStorage(
    aOptions: _androidOptions,
    iOptions: _iosOptions,
    mOptions: _macOsLocalOptions,
  );

  Future<File>? _macOsFallbackFile;

  // A consistent key alias for the main database encryption key
  // We use a generic name so it could potentially be shared or configured
  static const String _kMainKeyAlias = 'common.sync.main_key';

  // 主密钥长度：32 字节 = 256 bits（AES-256）
  static const int _kKeyLengthBytes = 32;

  // 进程内单飞缓存：首启并发时所有调用方共享同一个 in-flight Future，
  // 避免各自生成不同密钥导致后写覆盖先写、已加密数据丢失。
  // ponytail: 仅防同 isolate 内并发；跨 isolate 不处理（本项目无此场景）
  Future<Uint8List>? _cachedKey;

  /// Gets the main encryption key (32 bytes / 256 bits).
  /// If it doesn't exist, it generates a new one and stores it.
  /// [refresh] skips the process cache before reading the current account's key.
  Future<Uint8List> getMainKey({bool refresh = false}) {
    if (refresh) {
      _cachedKey = null;
    }
    return _cachedKey ??= _loadOrCreateKey();
  }

  /// 读取已存在的主密钥；密钥不存在时返回 null，不会创建新密钥。
  ///
  /// [refresh] 用于系统账户切换等外部状态变化后，跳过进程内缓存重新读取。
  Future<Uint8List?> getStoredMainKey({bool refresh = false}) async {
    if (!refresh && _cachedKey != null) {
      return _cachedKey;
    }
    if (refresh) {
      _cachedKey = null;
    }

    try {
      final base64Key = await _readMainKey();
      if (base64Key == null) {
        return null;
      }
      final key = _decodeMainKey(base64Key);
      _cachedKey = Future<Uint8List>.value(key);
      return key;
    } catch (e) {
      _cachedKey = null;
      final safeError = _safeKeyAccessError(e);
      LogService.instance.error(
        'KeyVault',
        'Error reading stored key',
        error: safeError,
      );
      throw safeError;
    }
  }

  Future<Uint8List> _loadOrCreateKey() async {
    try {
      final storedKey = await getStoredMainKey(refresh: true);
      if (storedKey != null) {
        return storedKey;
      }

      LogService.instance.warn(
        'KeyVault',
        'No existing key found. Generating new master key.',
      );
      final newKey = _generateRandomBytes(_kKeyLengthBytes);
      final base64Key = base64Encode(newKey);

      // Store it securely（选项已在 _storage 构造器统一配置）
      await _writeMainKey(base64Key);

      return newKey;
    } catch (e) {
      _cachedKey = null; // 失败不缓存，允许下次重试
      final safeError = _safeKeyAccessError(e);
      LogService.instance.error(
        'KeyVault',
        'Error accessing keychain',
        error: safeError,
      );
      throw safeError;
    }
  }

  Object _safeKeyAccessError(Object error) {
    // 存储/解码异常可能携带主密钥；日志和调用方只接收无原始载荷的异常。
    return switch (error) {
      FormatException() => const FormatException('Invalid main-key encoding'),
      PlatformException() => PlatformException(
        code: 'key_access_failed',
        message: 'Unable to access the main key',
      ),
      StateError() => StateError('Invalid or unavailable 32-byte main key'),
      FileSystemException() => const FileSystemException(
        'Main-key storage I/O failed',
      ),
      ArgumentError() => ArgumentError('Invalid main-key storage argument'),
      _ => Exception('Unexpected main-key access failure'),
    };
  }

  Uint8List _decodeMainKey(String base64Key) {
    final key = base64Decode(base64Key);
    if (key.length != _kKeyLengthBytes) {
      // 损坏/截断/历史格式：就近失败，避免把错误长度的密钥交给下游 AES 产生难定位的错
      throw StateError(
        '[KeyVault] 主密钥长度异常: ${key.length}（应为 $_kKeyLengthBytes）',
      );
    }
    return key;
  }

  /// Reset/Delete the key (Dangerous: will lose access to all encrypted data)
  Future<void> deleteKey() async {
    _cachedKey = null; // 同步清掉内存缓存，否则删除后仍返回旧密钥
    await _storage.delete(key: _kMainKeyAlias);
    if (_shouldUseMacOsLocalFallback) {
      try {
        await _macOsLocalStorage.delete(key: _kMainKeyAlias);
      } catch (_) {}
      try {
        final file = await _resolveMacOsFallbackFile();
        if (await file.exists()) {
          await file.delete();
        }
      } catch (_) {}
    }
  }

  /// 仅供测试：清除进程内密钥缓存，使单例在用例间回到冷启动状态。
  @visibleForTesting
  void resetCache() => _cachedKey = null;

  Uint8List _generateRandomBytes(int length) {
    final random = Random.secure();
    return Uint8List.fromList(
      List<int>.generate(length, (_) => random.nextInt(256)),
    );
  }

  bool get _shouldUseMacOsLocalFallback {
    return !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;
  }

  bool _isMacOsMissingEntitlementError(Object e) {
    if (!_shouldUseMacOsLocalFallback || e is! PlatformException) {
      return false;
    }
    final code = e.code;
    final message = e.message ?? '';
    final details = '${e.details ?? ''}';
    return code.contains('-34018') ||
        message.contains('-34018') ||
        message.contains('required entitlement') ||
        details.contains('-34018');
  }

  Future<String?> _readMainKey() async {
    // macOS：优先读 App Support 文件副本。Debug/沙盒下 Keychain 常失败，
    // 且 synchronizable 读返回 null 时旧逻辑不会落到文件，导致误生成新密钥。
    if (_shouldUseMacOsLocalFallback) {
      final fileKey = await _readMainKeyFromFileFallback();
      if (fileKey != null) {
        return fileKey;
      }
    }

    String? keychainKey;
    try {
      keychainKey = await _storage.read(key: _kMainKeyAlias);
    } catch (e) {
      if (!_isMacOsMissingEntitlementError(e)) rethrow;
      LogService.instance.warn(
        'KeyVault',
        'Keychain synchronizable unavailable on macOS, fallback to local keychain storage.',
      );
    }

    if (keychainKey == null && _shouldUseMacOsLocalFallback) {
      try {
        keychainKey = await _macOsLocalStorage.read(key: _kMainKeyAlias);
      } catch (localError) {
        if (!_isMacOsMissingEntitlementError(localError)) rethrow;
        LogService.instance.warn(
          'KeyVault',
          'Local keychain unavailable on macOS, fallback to app-support file storage.',
        );
      }
    }

    if (keychainKey != null && _shouldUseMacOsLocalFallback) {
      try {
        await _writeMainKeyToFileFallback(keychainKey);
      } catch (_) {
        // 镜像到文件失败不阻塞 Keychain 命中
      }
    }

    return keychainKey;
  }

  Future<void> _writeMainKey(String value) async {
    var wroteKeychain = false;
    try {
      await _storage.write(key: _kMainKeyAlias, value: value);
      wroteKeychain = true;
    } catch (e) {
      if (!_isMacOsMissingEntitlementError(e)) rethrow;
      LogService.instance.warn(
        'KeyVault',
        'Write synchronizable key failed on macOS, fallback to local keychain storage.',
      );
      try {
        await _macOsLocalStorage.write(key: _kMainKeyAlias, value: value);
        wroteKeychain = true;
      } catch (localError) {
        if (!_isMacOsMissingEntitlementError(localError)) rethrow;
        LogService.instance.warn(
          'KeyVault',
          'Write local keychain failed on macOS, fallback to app-support file storage.',
        );
      }
    }

    if (_shouldUseMacOsLocalFallback) {
      await _writeMainKeyToFileFallback(value);
      return;
    }
    if (!wroteKeychain) {
      throw StateError('[KeyVault] Failed to persist main key');
    }
  }

  Future<File> _resolveMacOsFallbackFile() {
    return _macOsFallbackFile ??= () async {
      final dir = await getApplicationSupportDirectory();
      final fallbackDir = Directory('${dir.path}/key_vault');
      if (!await fallbackDir.exists()) {
        await fallbackDir.create(recursive: true);
      }
      return File('${fallbackDir.path}/main_key.b64');
    }();
  }

  Future<String?> _readMainKeyFromFileFallback() async {
    final file = await _resolveMacOsFallbackFile();
    if (!await file.exists()) {
      return null;
    }
    final text = (await file.readAsString()).trim();
    return text.isEmpty ? null : text;
  }

  Future<void> _writeMainKeyToFileFallback(String value) async {
    final file = await _resolveMacOsFallbackFile();
    await file.writeAsString(value, flush: true);
  }
}
