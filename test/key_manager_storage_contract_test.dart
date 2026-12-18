import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sync_engine/src/crypto/key_manager.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('钥匙串选项与文件路径保持原契约', () {
    final source = File(
      'lib/src/crypto/key_manager.dart',
    ).readAsStringSync();
    expect(source, contains("_kMainKeyAlias = 'common.sync.main_key'"));
    expect(
      source,
      contains('accessibility: KeychainAccessibility.first_unlock'),
    );
    expect(source, contains('synchronizable: true'));
    expect(source, contains('usesDataProtectionKeychain: false'));
    expect(source, contains(r"Directory('${dir.path}/key_vault')"));
    expect(source, contains('main_key.b64'));
    expect(source, contains("'KeyVault'"));
  });

  // 单例会缓存 macOS 文件路径，两个场景必须共用同一个临时目录。
  test('macOS 沿用已有文件密钥，deleteKey 会删掉文件副本', () async {
    final directory = await Directory.systemTemp.createTemp('key_file_contract_');
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    const paths = MethodChannel('plugins.flutter.io/path_provider');
    FlutterSecureStorage.setMockInitialValues({});
    addTearDown(() async {
      debugDefaultTargetPlatformOverride = null;
      KeyManager.instance.resetCache();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(paths, null);
      await directory.delete(recursive: true);
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(paths, (_) async => directory.path);
    final file = File('${directory.path}/key_vault/main_key.b64');
    await file.parent.create(recursive: true);
    final expected = Uint8List.fromList(List<int>.generate(32, (i) => i + 1));
    await file.writeAsString(base64Encode(expected));
    KeyManager.instance.resetCache();

    expect(await KeyManager.instance.getMainKey(), expected);
    expect(
      await const FlutterSecureStorage().read(key: 'common.sync.main_key'),
      isNull,
    );
    expect(await file.readAsString(), base64Encode(expected));

    await file.delete();
    KeyManager.instance.resetCache();
    FlutterSecureStorage.setMockInitialValues({});
    await KeyManager.instance.getMainKey();
    expect(await file.exists(), isTrue);

    await KeyManager.instance.deleteKey();

    expect(await file.exists(), isFalse);
    expect(await KeyManager.instance.getStoredMainKey(refresh: true), isNull);
  });
}
