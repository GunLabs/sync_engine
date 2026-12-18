import 'dart:async';
import 'dart:convert';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:framework/framework_core.dart';
import 'package:sync_engine/src/crypto/key_manager.dart';
import 'package:encrypt/encrypt.dart';
import 'package:sync_engine/src/crypto/encryptor.dart';

// 固定测试密钥（32 字节，不涉及 KeyManager/Keychain）
final _testKey = Uint8List.fromList(List.generate(32, (i) => i + 1));

DataEncryptor _makeEncryptor() => DataEncryptor.fromKey(_testKey);

class _KeyErrorRecords extends LogOutput {
  final values = <LogRecord>[];
  @override
  void write(LogRecord record) => values.add(record);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final platform in [false, true]) {
    test('生产create密钥失败安全传播且可重试 platform=$platform', () async {
      const channel = MethodChannel(
        'plugins.it_nomads.com/flutter_secure_storage',
      );
      const marker = 'SYNTHETIC_SYNC_KEY_SECRET';
      final records = _KeyErrorRecords();
      final output = <String>[];
      var fail = true;
      KeyManager.instance.resetCache();
      LogService.instance.registerOutput(records);
      addTearDown(() {
        KeyManager.instance.resetCache();
        LogService.instance.unregisterOutput(records);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method != 'read') return null;
            if (!fail) return base64Encode(_testKey);
            if (platform)
              throw PlatformException(
                code: 'read_failed',
                message: marker,
                details: marker,
                stacktrace: marker,
              );
            return '$marker!';
          });
      final error = await runZoned(
        () async {
          try {
            await DataEncryptor.create();
          } on Object catch (error) {
            return error;
          }
          return null;
        },
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => output.add(line),
        ),
      );
      expect(
        error,
        platform ? isA<PlatformException>() : isA<FormatException>(),
      );
      expect('$error'.contains(marker), isFalse);
      expect(records.values.where((r) => r.error != null), isNotEmpty);
      expect(
        records.values.any(
          (r) => '${r.error} ${r.stackTrace}'.contains(marker),
        ),
        isFalse,
      );
      expect(output, isNotEmpty);
      expect(output.any((line) => line.contains(marker)), isFalse);
      if (error is FormatException) expect(error.source, isNull);
      fail = false;
      final cipher = await DataEncryptor.create();
      expect(
        cipher.decryptToString(cipher.encryptString('preserved')),
        'preserved',
      );
    });
  }
  group('DataEncryptor encrypt / decrypt (AES-GCM)', () {
    test('字符串加解密往返', () {
      final enc = _makeEncryptor();
      const plain = 'hello, sync engine!';
      expect(enc.decryptToString(enc.encryptString(plain)), plain);
    });

    test('字节加解密往返', () {
      final enc = _makeEncryptor();
      final data = Uint8List.fromList([1, 2, 3, 4, 255, 0]);
      expect(enc.decrypt(enc.encrypt(data)), data);
    });

    test('相同明文每次生成不同密文（随机 IV）', () {
      final enc = _makeEncryptor();
      final c1 = enc.encryptString('same input');
      final c2 = enc.encryptString('same input');
      expect(c1, isNot(equals(c2)));
    });

    test('写入使用 v2(GCM) 格式前缀', () {
      final enc = _makeEncryptor();
      expect(enc.encryptString('x'), startsWith('v2:'));
    });

    test('空字符串往返（GCM 允许空输入，仅产生 tag）', () {
      final enc = _makeEncryptor();
      expect(enc.decryptToString(enc.encryptString('')), '');
    });

    test('长文本往返', () {
      final enc = _makeEncryptor();
      final long = 'x' * 10000;
      expect(enc.decryptToString(enc.encryptString(long)), long);
    });
  });

  group('DataEncryptor 认证性（防篡改）', () {
    test('篡改密文导致解密抛出（GCM tag 校验失败）', () {
      final enc = _makeEncryptor();
      final blob = enc.encryptString('secret payload'); // v2:iv:cipher+tag
      final lastColon = blob.lastIndexOf(':');
      final cipher = blob.substring(lastColon + 1);
      // 改动密文段第一个字符为另一个合法 base64 字符
      final flipped = (cipher[0] == 'A' ? 'B' : 'A') + cipher.substring(1);
      final tampered = '${blob.substring(0, lastColon + 1)}$flipped';

      expect(tampered, isNot(equals(blob)));
      expect(() => enc.decryptToString(tampered), throwsA(anything));
    });
  });

  group('DataEncryptor 写入格式开关（灰度迁移）', () {
    test('writeAuthenticated=false 写旧版 CBC 格式（无 v2 前缀）且可读回', () {
      final enc = DataEncryptor.fromKey(_testKey, writeAuthenticated: false);
      final blob = enc.encryptString('phase-1 payload');

      expect(blob, isNot(startsWith('v2:')), reason: '过渡期必须写无前缀的 CBC');
      expect(enc.decryptToString(blob), 'phase-1 payload');
    });

    test('同一密钥下：CBC 写出的数据能被默认(GCM 写)的读端读取', () {
      // 模拟「阶段1 设备写 CBC」→「任意版本设备读」：读路径与写开关无关。
      final cbcWriter = DataEncryptor.fromKey(
        _testKey,
        writeAuthenticated: false,
      );
      final reader = DataEncryptor.fromKey(
        _testKey,
      ); // 默认 writeAuthenticated=true
      expect(reader.decryptToString(cbcWriter.encryptString('x')), 'x');
    });
  });

  group('DataEncryptor 向后兼容（读取旧 AES-CBC）', () {
    test('旧 CBC 格式数据仍可解密', () {
      // 用与生产历史一致的方式手工生成旧格式：<ivB64>:<cipherB64>，无前缀。
      final cbc = Encrypter(AES(Key(_testKey), mode: AESMode.cbc));
      final iv = IV.fromSecureRandom(16);
      final legacy =
          '${iv.base64}:${cbc.encrypt('legacy note', iv: iv).base64}';

      expect(legacy, isNot(startsWith('v2:')));
      expect(_makeEncryptor().decryptToString(legacy), 'legacy note');
    });
  });

  group('DataEncryptor 错误处理', () {
    test('格式错误抛出 FormatException', () {
      final enc = _makeEncryptor();
      expect(
        () => enc.decrypt('invalid_no_colon'),
        throwsA(isA<FormatException>()),
      );
    });

    test('空字符串抛出 FormatException', () {
      final enc = _makeEncryptor();
      expect(() => enc.decrypt(''), throwsA(isA<FormatException>()));
    });
  });
}
