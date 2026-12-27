import 'dart:convert';
import 'dart:io';

import 'package:lightkiln/services/app/upgrade_backup.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const paths = MethodChannel('plugins.flutter.io/path_provider');
  late Directory dir;
  String? documents;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('lightkiln_backup_');
    documents = p.join(dir.path, 'documents');
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      paths,
      (call) async => switch (call.method) {
        'getApplicationSupportDirectory' => p.join(dir.path, 'support'),
        _ => documents,
      },
    );
  });
  tearDown(() => dir.deleteSync(recursive: true));

  Future<void> start(String version) {
    PackageInfo.setMockInitialValues(
      appName: 'Lightkiln',
      packageName: 'lightkiln',
      version: version,
      buildNumber: '1',
      buildSignature: '',
    );
    return UpgradeBackup.run();
  }

  List<Directory> backups() {
    final root = Directory(p.join(dir.path, 'support', 'backups'));
    return root.existsSync() ? (root.listSync().cast<Directory>()..sort((a, b) => a.path.compareTo(b.path))) : [];
  }

  test('backs up only when the version changed, and copies the original', () async {
    SharedPreferences.setMockInitialValues({'export_folder': '/照片', 'sr_pace': 1.5});
    File(p.join(dir.path, 'documents', 'Lightkiln', 'presets', '我的.xmp'))
      ..createSync(recursive: true)
      ..writeAsStringSync('<x/>');
    await start('3.0.0');
    final first = backups().single;
    expect(first.path, endsWith('_old'));
    expect(jsonDecode(File(p.join(first.path, 'shared_preferences.json')).readAsStringSync()), {
      'flutter.export_folder': '/照片',
      'flutter.sr_pace': 1.5,
    });
    expect(File(p.join(first.path, 'presets', '我的.xmp')).readAsStringSync(), '<x/>');

    await start('3.0.0');
    expect(backups(), hasLength(1));
    await start('3.0.1');
    expect([for (final d in backups()) p.basename(d.path)], contains(endsWith('_3.0.0')));
  });

  test('without a documents folder the settings are still backed up, and only once', () async {
    SharedPreferences.setMockInitialValues({'a': 1});
    documents = null;
    await start('3.0.0');
    await start('3.0.0');
    expect(File(p.join(backups().single.path, 'shared_preferences.json')).existsSync(), isTrue);
  });

  test('empty settings but presets: backed up as well', () async {
    SharedPreferences.setMockInitialValues({});
    File(p.join(dir.path, 'documents', 'Lightkiln', 'presets', '我的.xmp')).createSync(recursive: true);
    await start('3.0.0');
    expect(File(p.join(backups().single.path, 'presets', '我的.xmp')).existsSync(), isTrue);
  });

  test('not completed: tries again next time', () async {
    SharedPreferences.setMockInitialValues({'a': 1});
    // A file of the same name is in the way of the folder.
    File(p.join(dir.path, 'support', 'backups')).createSync(recursive: true);
    await start('3.0.0');
    File(p.join(dir.path, 'support', 'backups')).deleteSync();
    await start('3.0.0');
    expect(backups(), hasLength(1));
  });

  test('a fresh installation is not backed up', () async {
    SharedPreferences.setMockInitialValues({});
    await start('3.0.0');
    expect(backups(), isEmpty);
  });

  test('keeps the latest three', () async {
    SharedPreferences.setMockInitialValues({'a': 1});
    for (final old in ['20260101-000000_1.0.0', '20260102-000000_1.0.1', '20260103-000000_1.0.2']) {
      Directory(p.join(dir.path, 'support', 'backups', old)).createSync(recursive: true);
    }
    await start('3.0.0');
    expect(backups().map((d) => p.basename(d.path)).take(2), ['20260102-000000_1.0.1', '20260103-000000_1.0.2']);
    expect(backups(), hasLength(3));
  });
}
