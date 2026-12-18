import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:sync_engine/src/crypto/key_manager.dart';

void main() {
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    KeyManager.instance.resetCache(); // 单例缓存跨用例存活，逐例清掉保证隔离
  });

  group('KeyManager.getMainKey', () {
    test('生成 32 字节密钥', () async {
      final key = await KeyManager.instance.getMainKey();
      expect(key.length, 32);
    });

    test('多次调用返回相同密钥', () async {
      final key1 = await KeyManager.instance.getMainKey();
      final key2 = await KeyManager.instance.getMainKey();
      expect(key1, equals(key2));
    });

    test('密钥全部为字节（0-255）', () async {
      final key = await KeyManager.instance.getMainKey();
      expect(key.every((b) => b >= 0 && b <= 255), isTrue);
    });

    test('首启并发调用返回同一把密钥（单飞）', () async {
      // 冷缓存下两个调用方同时请求，必须共享同一把生成的密钥
      final keys = await Future.wait([
        KeyManager.instance.getMainKey(),
        KeyManager.instance.getMainKey(),
      ]);
      expect(keys[0], equals(keys[1]));
    });

    test('已存密钥长度异常时抛错（就近失败）', () async {
      // 模拟损坏/截断：存入仅 3 字节的值
      FlutterSecureStorage.setMockInitialValues({
        'common.sync.main_key': base64Encode([1, 2, 3]),
      });
      KeyManager.instance.resetCache();
      expect(KeyManager.instance.getMainKey(), throwsStateError);
    });

    test('缺少已存密钥时读取不生成新密钥', () async {
      await KeyManager.instance.getMainKey();
      KeyManager.instance.resetCache();
      FlutterSecureStorage.setMockInitialValues({});

      final stored = await KeyManager.instance.getStoredMainKey(refresh: true);

      expect(stored, isNull);
      expect(
        await const FlutterSecureStorage().read(key: 'common.sync.main_key'),
        isNull,
      );
    });
  });

  group('KeyManager.deleteKey', () {
    test('deleteKey 后 getMainKey 生成新密钥', () async {
      final key1 = await KeyManager.instance.getMainKey();
      await KeyManager.instance.deleteKey();
      FlutterSecureStorage.setMockInitialValues({});
      final key2 = await KeyManager.instance.getMainKey();
      // 新密钥不太可能与旧密钥相同（32 字节随机）
      expect(key1, isNot(equals(key2)));
    });
  });
}
