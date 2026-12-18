import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:framework/framework_core.dart';
import 'package:sync_engine/src/crypto/key_manager.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  const marker = 'SYNTHETIC_KEY_SECRET';
  final valid = List<int>.generate(32, (i) => i);
  final records = _Records();
  setUp(() {
    KeyManager.instance.resetCache();
    records.values.clear();
    LogService.instance.registerOutput(records);
  });
  tearDown(() {
    KeyManager.instance.resetCache();
    LogService.instance.unregisterOutput(records);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });
  for (final create in [false, true]) {
    for (final fault in ['format', 'platform', 'state', 'length']) {
      test('密钥异常不外泄并可重试 create=$create fault=$fault', () async {
        var failed = true;
        final output = <String>[];
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              if (call.method != 'read') return null;
              if (!failed) return base64Encode(valid);
              if (fault == 'platform') {
                throw PlatformException(
                  code: 'read_failed',
                  message: marker,
                  details: {'key': marker},
                  stacktrace: marker,
                );
              }
              if (fault == 'state') throw StateError(marker);
              return fault == 'format' ? '$marker!' : 'AQ==';
            });
        final error = await runZoned(
          () async {
            try {
              if (create) {
                await KeyManager.instance.getMainKey();
              } else {
                await KeyManager.instance.getStoredMainKey(refresh: true);
              }
            } on Object catch (error) {
              return error;
            }
            return null;
          },
          zoneSpecification: ZoneSpecification(
            print: (_, _, _, line) => output.add(line),
          ),
        );
        expect(error, isNotNull);
        expect(error, switch (fault) {
          'format' => isA<FormatException>(),
          'length' => isA<StateError>(),
          _ => isA<PlatformException>(),
        });
        expect(records.values.where((r) => r.error != null), isNotEmpty);
        expect(output, isNotEmpty);
        expect('$error'.contains(marker), isFalse);
        expect(output.any((line) => line.contains(marker)), isFalse);
        expect(
          records.values.any(
            (r) => '${r.message} ${r.error} ${r.stackTrace}'.contains(marker),
          ),
          isFalse,
        );
        for (final safeError in [
          error,
          ...records.values.map((r) => r.error),
        ]) {
          if (safeError is FormatException) expect(safeError.source, isNull);
          if (safeError is PlatformException) {
            expect(safeError.details, isNull);
            expect(safeError.stacktrace, isNull);
          }
        }
        failed = false;
        expect(
          await (create
              ? KeyManager.instance.getMainKey()
              : KeyManager.instance.getStoredMainKey(refresh: true)),
          valid,
        );
        final keys = await Future.wait([
          KeyManager.instance.getMainKey(),
          KeyManager.instance.getMainKey(),
        ]);
        expect(keys[0], valid);
        expect(keys[1], valid);
      });
    }
  }
  test('macOS 本地Keychain fallback读写再次失败均安全传播和重试', () async {
    final directory = await Directory.systemTemp.createTemp(
      'key_error_safety_',
    );
    const paths = MethodChannel('plugins.flutter.io/path_provider');
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(paths, (_) async => directory.path);
    addTearDown(() async {
      debugDefaultTargetPlatformOverride = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(paths, null);
      await directory.delete(recursive: true);
    });
    for (final writing in [false, true]) {
      KeyManager.instance.resetCache();
      records.values.clear();
      final output = <String>[];
      var failed = true;
      var attempts = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == (writing ? 'write' : 'read') && failed) {
              attempts++;
              if (attempts == 1) {
                throw PlatformException(code: '-34018', message: marker);
              }
              throw PlatformException(
                code: 'local_failed',
                message: marker,
                details: marker,
                stacktrace: marker,
              );
            }
            return call.method == 'read' && !writing
                ? base64Encode(valid)
                : null;
          });
      final error = await runZoned(
        () async {
          try {
            await KeyManager.instance.getMainKey();
          } on Object catch (error) {
            return error;
          }
          return null;
        },
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => output.add(line),
        ),
      );
      expect(attempts, 2);
      expect(error, isA<PlatformException>());
      expect('$error'.contains(marker), isFalse);
      expect(output.any((line) => line.contains(marker)), isFalse);
      expect(
        records.values.any(
          (r) => '${r.error} ${r.stackTrace}'.contains(marker),
        ),
        isFalse,
      );
      failed = false;
      expect(await KeyManager.instance.getMainKey(), hasLength(32));
      final fallback = File('${directory.path}/key_vault/main_key.b64');
      expect(await fallback.exists(), isTrue);
      await fallback.delete();
    }
  });
}

class _Records extends LogOutput {
  final values = <LogRecord>[];
  @override
  void write(LogRecord record) => values.add(record);
}
