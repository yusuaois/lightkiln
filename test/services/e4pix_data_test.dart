// First start after e4pix 2.x: its settings, presets, LUTs and watermark pictures are copied to the folders
// of this version.

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:lightkiln/services/app/e4pix_data.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late List<String> log;
  String? documents;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('lightkiln_e4pix_data_');
    documents = p.join(dir.path, 'Documents');
    Directory(documents!).createSync();
    Directory(p.join(dir.path, 'data', 'new')).createSync(recursive: true);
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (call) async => call.method == 'getApplicationDocumentsDirectory' ? documents : p.join(dir.path, 'data', 'new'),
    );
    log = [];
    final before = debugPrint;
    debugPrint = (message, {wrapWidth}) => log.add('$message');
    addTearDown(() {
      debugPrint = before;
      dir.deleteSync(recursive: true);
    });
  });

  File at(String path) => File(p.joinAll([dir.path, ...path.split('/')]));
  void put(String path, String content) => at(path)
    ..createSync(recursive: true)
    ..writeAsStringSync(content);

  /// Path and content of every file below [folder].
  Map<String, String> files(String folder) => {
    if (Directory(p.join(dir.path, folder)).existsSync())
      for (final f in Directory(p.join(dir.path, folder)).listSync(recursive: true).whereType<File>())
        p.relative(f.path, from: p.join(dir.path, folder)).replaceAll(r'\', '/'): f.readAsStringSync(),
  };
  Map<String, Object?> settings() =>
      jsonDecode(at('data/new/shared_preferences.json').readAsStringSync()) as Map<String, Object?>;

  void putOld({String folder = 'e4pix'}) {
    put(
      'data/$folder/shared_preferences.json',
      '{"flutter.locale":"zh","flutter.ai_key_x":"secret","flutter.e4pix_deleted_presets":"[\\"Warm\\"]"}',
    );
    put('data/$folder/luts/film.cube', 'cube');
    put('data/$folder/luts/readme.txt', '-');
    put('data/$folder/lensfun/a.xml', '-');
    put('Documents/presets/我的.xmp', 'mine');
    put('Documents/presets/notes.txt', '-');
    put('Documents/e4pix/custom_watermarks/logo_1.png', 'logo');
    put('Documents/debug_log.txt', '-');
  }

  for (final folder in ['e4pix', 'com.yusuaois.e4pix']) {
    test(
      'copies settings, presets, LUTs and watermark pictures, and leaves the old files as they are ($folder)',
      () async {
        putOld(folder: folder);
        final old = {...files('data/$folder'), ...files('Documents')};
        await E4pixData.copy();
        expect(settings(), {
          'flutter.locale': 'zh',
          'flutter.ai_key_x': 'secret',
          'flutter.lightkiln_deleted_presets': '["Warm"]',
        });
        expect(files('data/new').keys, unorderedEquals(['shared_preferences.json', 'luts/film.cube']));
        expect(files('Documents/Lightkiln'), {'presets/我的.xmp': 'mine', 'custom_watermarks/logo_1.png': 'logo'});
        expect(
          {...files('data/$folder'), ...files('Documents')}..removeWhere((path, _) => path.startsWith('Lightkiln/')),
          old,
        );
        expect(log, isEmpty);
      },
    );
  }

  test('only at the first start: later nothing is copied, not even what the user deleted since', () async {
    putOld();
    await E4pixData.copy();
    at('Documents/Lightkiln/presets/我的.xmp').deleteSync();
    put('data/e4pix/shared_preferences.json', '{"flutter.locale":"en"}');
    await E4pixData.copy();
    expect(settings()['flutter.locale'], 'zh');
    expect(at('Documents/Lightkiln/presets/我的.xmp').existsSync(), isFalse);
  });

  test('an interrupted copy starts again and replaces nothing', () async {
    putOld();
    put('Documents/Lightkiln/presets/我的.xmp', 'changed');
    await E4pixData.copy();
    expect(files('Documents/Lightkiln'), {'presets/我的.xmp': 'changed', 'custom_watermarks/logo_1.png': 'logo'});
    expect(settings(), isNotEmpty);
  });

  test('without e4pix nothing is written', () async {
    put('Documents/presets/我的.xmp', 'of another program');
    await E4pixData.copy();
    expect(files('data'), isEmpty);
    expect(files('Documents'), {'presets/我的.xmp': 'of another program'});
  });

  test(
    'damaged settings: uses their backup, or starts with new ones; the rest is copied, and the log does not quote them',
    () async {
      putOld();
      const damaged = '{"flutter.ai_key_x":"secret","fl';
      put('data/e4pix/shared_preferences.json', damaged);
      await E4pixData.copy();
      expect(at('data/new/shared_preferences.json').existsSync(), isFalse);
      expect(files('Documents/Lightkiln'), hasLength(2));

      put('data/e4pix/shared_preferences.json.bak', '{"flutter.locale":"zh"}');
      await E4pixData.copy();
      expect(settings(), {'flutter.locale': 'zh'});
      expect(log.join('\n'), isNot(contains('secret')));
    },
  );

  test(
    'settings of an earlier build of 3.0.0: the lens database is placed again, since the new folder has none',
    () async {
      put(
        'data/e4pix/shared_preferences.json',
        '{"flutter.assets_release_version_lensfun":"3.0.0","flutter.assets_release_hashes_presets":"{}"}',
      );
      await E4pixData.copy();
      expect(settings(), {'flutter.assets_release_hashes_presets': '{}'});
    },
  );

  test('a Linux desktop without a documents folder: settings and LUTs are copied', () async {
    putOld();
    documents = null;
    await E4pixData.copy();
    expect(files('data/new').keys, unorderedEquals(['shared_preferences.json', 'luts/film.cube']));
  }, skip: !Platform.isLinux);
}
