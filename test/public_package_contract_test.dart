import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('public package metadata is ready for release', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    final readme = File('README.md').readAsStringSync();
    final license = File('LICENSE').readAsStringSync();
    final changelog = File('CHANGELOG.md').readAsStringSync();
    expect(pubspec, contains('name: sync_engine'));
    expect(pubspec, contains('version: 0.1.0'));
    expect(pubspec, contains("publish_to: 'none'"));
    expect(
      pubspec,
      contains('https://github.com/GunLabs/cloud_kit_database.git'),
    );
    expect(pubspec, contains('ref: v0.1.0'));
    expect(pubspec, isNot(contains('path: ../cloud_kit_database')));
    expect(license, contains('MIT License'));
    expect(license, contains('Copyright (c) 2026 GunLabs'));
    expect(readme, contains('https://github.com/GunLabs/sync_engine.git'));
    expect(readme, isNot(contains('docs/sync_engine')));
    expect(readme, isNot(contains('workspace-client')));
    expect(readme, isNot(contains('packages/sync_engine')));
    expect(readme, isNot(contains('../../')));
    expect(changelog, contains('## 0.1.0'));
  });
}
