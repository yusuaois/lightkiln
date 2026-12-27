// Files in the preset folder: an update never loses the user's presets, and a name in use is not
// replaced without asking.
//
// Follows the real path: PresetNotifier.build releases the bundled .xmp files to a temporary
// documents folder and parses them. PackageInfo fakes the version, SharedPreferences the
// preferences.

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/models/adjustment_params.dart';
import 'package:lightkiln/core/models/v1_document_interop.dart';
import 'package:lightkiln/render/thumbnail_renderer.dart';
import 'package:lightkiln/services/app/assets_init.dart';
import 'package:lightkiln/services/app/e4pix_data.dart';
import 'package:lightkiln/services/export/xmp_export.dart';
import 'package:lightkiln/services/export/xmp_import.dart';
import 'package:lightkiln/services/lens/lensfun_database.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/utils/documents_folder.dart';
import 'package:lightkiln/widgets/develop/sections/preset/preset_section.dart';

import 'helpers/damage.dart';
import 'helpers/log_lines.dart';

const _hashesKey = 'assets_release_hashes_presets';
const _versionKey = 'assets_release_version_presets';

/// A readable preset that differs from all bundled ones.
String _xmp(String exposure) =>
    '''
<x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="test">
  <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
    <rdf:Description xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"
      crs:Exposure2012="$exposure" />
  </rdf:RDF>
</x:xmpmeta>
''';

/// The Kodak Portra 400 bundled with 2.10.1.
const _oldPortra = '''
<x:xmpmeta xmlns:x="adobe:ns:meta/">
  <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
    <rdf:Description xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"
      crs:Exposure2012="+0.35"
      crs:Contrast2012="+4"
      crs:Highlights2012="-15"
      crs:Shadows2012="+8"
      crs:Whites2012="+4"
      crs:Blacks2012="-8"
      crs:Temperature="6200"
      crs:Tint="+8"
      crs:Saturation="-8"
      crs:Vibrance="+12"
      crs:Sharpness="14"
    />
  </rdf:RDF>
</x:xmpmeta>''';

String _sha(String content) => sha256.convert(utf8.encode(content.replaceAll('\r\n', '\n'))).toString();

/// Lets file access that the app started under the fake clock proceed until [done], then finishes
/// the animations.
Future<void> _pumpUntil(WidgetTester tester, bool Function() done) async {
  final waited = Stopwatch()..start();
  while (!done()) {
    if (waited.elapsed > const Duration(seconds: 10)) fail('timed out');
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await tester.pump();
  }
  await tester.pumpAndSettle();
}

/// Document of the current photo, replaced by the test.
class _ShownDocument extends DocumentNotifier {
  @override
  DocumentState build() => const DocumentState();

  void show(String path, double exposure) => state = DocumentState(
    path: path,
    doc: EditDocument.original(const SourceInfo(60, 40))
        .withV1Global(AdjustmentParams.neutral.copyWith(exposure: exposure)),
  );
}

/// Does not listen for a new image or new shaders. The real one reads its own state when the
/// container is disposed.
class _Thumbnails extends ThumbnailRenderer {
  @override
  ThumbnailRenderState build() => const ThumbnailRenderState();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
  late Directory docs;
  late String dir;

  setUp(() async {
    docs = await Directory.systemTemp.createTemp('lightkiln_preset_files_');
    dir = p.join(docs.path, 'Lightkiln', 'presets');
    await Directory(dir).create(recursive: true);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      pathProvider,
      (_) async => docs.path,
    );
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(pathProvider, null);
    await docs.delete(recursive: true);
  });

  /// Starts the app once as [version] and returns the preset notifier, with the list read.
  Future<(PresetNotifier, ProviderContainer)> launch(String version, {_ShownDocument? shown}) async {
    PackageInfo.setMockInitialValues(
      appName: 'Lightkiln',
      packageName: 'lightkiln',
      version: version,
      buildNumber: '0',
      buildSignature: '',
    );
    final container = ProviderContainer(
      overrides: [
        thumbnailRendererProvider.overrideWith(_Thumbnails.new),
        if (shown != null) documentProvider.overrideWith(() => shown),
      ],
    );
    addTearDown(container.dispose);
    await container.read(presetNotifierProvider.future);
    return (container.read(presetNotifierProvider.notifier), container);
  }

  File file(String name) => File(p.join(dir, '$name.xmp'));
  void write(String name, String content) => file(name).writeAsStringSync(content);
  String read(String name) => file(name).readAsStringSync();

  /// The names on disk without extension, sorted.
  List<String> names() =>
      [for (final e in Directory(dir).listSync()) p.basenameWithoutExtension(e.path)]..sort();

  /// The names in the list, without "Original".
  List<String> listed(ProviderContainer c) => [
    for (final preset in c.read(presetNotifierProvider).requireValue)
      if (preset.id != 'origin') preset.id,
  ]..sort();

  /// The bundled presets as packaged: name → content.
  Future<Map<String, String>> shipped() async {
    final manifest = await AssetManifest.loadFromAssetBundle(rootBundle);
    return {
      for (final key in manifest.listAssets())
        if (key.startsWith('assets/presets/') && key.endsWith('.xmp'))
          p.basenameWithoutExtension(key): await rootBundle.loadString(key, cache: false),
    };
  }

  test('Linux without a documents folder: the presets are in the data folder of the app', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      pathProvider,
      (call) async => call.method == 'getApplicationDocumentsDirectory' ? null : docs.path,
    );
    dir = p.join(docs.path, 'presets');
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      final (notifier, container) = await launch('A');
      expect(await notifier.saveCurrentAs('My Look'), PresetNameResult.ok);
      expect(names(), containsAll(['My Look', 'Vintage Warm']));
      expect(listed(container), names());
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  test('a file that cannot be read is not in the list, and the log says why', () async {
    write('Mine', _xmp('+0.30'));
    write('Cut', '<x:xmpmeta');
    late ProviderContainer container;
    final lines = await logLines(() async => (_, container) = await launch('A'));
    expect(listed(container), allOf(contains('Mine'), isNot(contains('Cut'))));
    expect(lines.where((line) => line.startsWith('[Presets]')), [
      startsWith('[Presets] cannot read "Cut.xmp", 10 B, starts with 3C 78 3A 78 6D 70 6D 65 74 61: FormatException: '),
    ]);
  });

  test('Windows without its documents folder: an error instead of presets in another folder', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      pathProvider,
      (call) async => call.method == 'getApplicationDocumentsDirectory' ? null : docs.path,
    );
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    try {
      await expectLater(documentsFolder(), throwsA(isA<MissingPlatformDirectoryException>()));
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  group('update', () {
    test('saved, edited and renamed presets stay, and deleted ones and old names do not come back', () async {
      final builtin = await shipped();
      final (notifier, _) = await launch('A');
      expect(names(), [...builtin.keys]..sort());

      await notifier.saveCurrentAs('My Look');
      write('Vintage Warm', _xmp('+0.30'));
      await notifier.delete('Bright Food');
      await notifier.rename('Clean Portrait', 'Portrait 2');
      final before = {for (final name in names()) name: read(name)};

      final (_, container) = await launch('B');
      expect({for (final name in names()) name: read(name)}, before);
      expect(listed(container), before.keys);
      expect(names(), isNot(contains('Bright Food')));
      expect(names(), isNot(contains('Clean Portrait')));
    });

    test('from an old version without a record: nothing is deleted or replaced, and the old version number stays', () async {
      SharedPreferences.setMockInitialValues({'sidecar_enabled': false, 'assets_init_version_presets': '2.10.1'});
      write('My Look', _xmp('+0.50'));
      write('Vintage Warm', _xmp('+0.30'));
      final builtin = await shipped();

      await launch('B');
      expect(read('My Look'), _xmp('+0.50'));
      expect(read('Vintage Warm'), _xmp('+0.30'));
      expect(names(), {...builtin.keys, 'My Look'}.toList()..sort());
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('assets_init_version_presets'), '2.10.1');

      await launch('C');
      expect(read('My Look'), _xmp('+0.50'));
      expect(read('Vintage Warm'), _xmp('+0.30'));
    });

    test('a bundled preset that differs only in line breaks counts as unchanged', () async {
      final original = (await shipped())['Vintage Warm']!.replaceAll('\r\n', '\n');
      write('Vintage Warm', original.replaceAll('\n', '\r\n'));
      await launch('A');
      final prefs = await SharedPreferences.getInstance();
      expect(jsonDecode(prefs.getString(_hashesKey)!), containsPair('Vintage Warm.xmp', _sha(original)));
    });

    test('a user preset whose name differs from a bundled one only in case is unchanged', () async {
      write('vintage warm', _xmp('+0.30'));
      await launch('A');
      await launch('B');
      expect(read('vintage warm'), _xmp('+0.30'));
      expect(names(), contains('vintage warm'));
    }, skip: Platform.isWindows ? false : 'only a case-insensitive file system has this collision');

    test('a bundled preset renamed only in case is still there after an update', () async {
      final (notifier, _) = await launch('A');
      final content = read('Vintage Warm');
      await notifier.rename('Vintage Warm', 'vintage warm');
      await launch('B');
      await launch('C');
      expect(names(), contains('vintage warm'));
      expect(names(), isNot(contains('Vintage Warm')));
      expect(read('vintage warm'), content);
    });

    test('a deleted name does not come back in another case either', () async {
      final target = Directory(p.join(docs.path, 'released'))..createSync();
      PackageInfo.setMockInitialValues(
        appName: 'Lightkiln',
        packageName: 'lightkiln',
        version: 'A',
        buildNumber: '1',
        buildSignature: '',
      );
      await AssetsInit.releaseIfNeeded(
        namespace: 'deleted_case',
        assetPrefix: 'assets/presets/',
        fileExtension: '.xmp',
        targetDirPath: target.path,
        owner: AssetsOwner.user,
        deletedBasenames: const {'vintage warm'},
      );
      final released = [for (final f in target.listSync()) p.basenameWithoutExtension(f.path)];
      expect(released, isNotEmpty);
      expect(released, isNot(contains('Vintage Warm')));
    });

    test('replacing a bundled preset with a name that differs only in case and then deleting it: it does not come back after an update', () async {
      final (notifier, container) = await launch('A');
      await notifier.saveCurrentAs('vintage warm', replace: true);
      final saved = listed(container).singleWhere((name) => name.toLowerCase() == 'vintage warm');
      await notifier.delete(saved);
      await launch('B');
      expect([for (final name in names()) name.toLowerCase()], isNot(contains('vintage warm')));
    }, skip: Platform.isWindows ? false : 'only a case-insensitive file system has this collision');

    test('content of a bundled preset changed: replaced if nobody edited it, otherwise left alone', () async {
      const old = 'old content';
      SharedPreferences.setMockInitialValues({
        _versionKey: 'A',
        _hashesKey: jsonEncode({'Vintage Warm.xmp': _sha(old), 'Bright Food.xmp': _sha(old)}),
      });
      write('Vintage Warm', old);
      write('Bright Food', _xmp('+0.30'));
      final builtin = await shipped();

      await launch('B');
      expect(read('Vintage Warm'), builtin['Vintage Warm']);
      expect(read('Bright Food'), _xmp('+0.30'));
    });

    group('put there before the record existed:', () {
      const old = 'old line 1\nold line 2\n';
      const versionKey = 'assets_release_version_untracked', hashesKey = 'assets_release_hashes_untracked';
      late Directory target;
      File released(String name) => File(p.join(target.path, '$name.xmp'));

      setUp(() => target = Directory(p.join(docs.path, 'untracked'))..createSync());

      Future<void> release({Set<String> deleted = const {}}) async {
        PackageInfo.setMockInitialValues(
          appName: 'Lightkiln',
          packageName: 'lightkiln',
          version: 'B',
          buildNumber: '1',
          buildSignature: '',
        );
        await AssetsInit.releaseIfNeeded(
          namespace: 'untracked',
          assetPrefix: 'assets/presets/',
          fileExtension: '.xmp',
          targetDirPath: target.path,
          owner: AssetsOwner.user,
          deletedBasenames: deleted,
          releasedBeforeRecords: {
            for (final name in ['Vintage Warm', 'Bright Food', 'Clean Portrait']) '$name.xmp': _sha(old),
          },
        );
      }

      test('unedited ones (LF or CRLF) are replaced, edited ones stay, deleted ones do not come back', () async {
        final builtin = await shipped();
        released('Vintage Warm').writeAsStringSync(old);
        released('Bright Food').writeAsStringSync(old.replaceAll('\n', '\r\n'));
        released('Clean Portrait').writeAsStringSync('$old+1');
        await release(deleted: {'Moody Landscape'});
        expect(released('Vintage Warm').readAsStringSync(), builtin['Vintage Warm']);
        expect(released('Bright Food').readAsStringSync(), builtin['Bright Food']);
        expect(released('Clean Portrait').readAsStringSync(), '$old+1');
        expect(released('Moody Landscape').existsSync(), isFalse);

        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString(versionKey), 'B');
        expect(
          jsonDecode(prefs.getString(hashesKey)!),
          containsPair('Vintage Warm.xmp', _sha(builtin['Vintage Warm']!)),
        );
      });

      test('once there is a record, only the record counts', () async {
        SharedPreferences.setMockInitialValues({versionKey: 'A', hashesKey: jsonEncode(<String, String>{})});
        released('Vintage Warm').writeAsStringSync(old);
        await release();
        expect(released('Vintage Warm').readAsStringSync(), old);
      });
    });

    group('upgrading from 2.10.1:', () {
      const name = 'Kodak Portra 400';
      const prefs = {'sidecar_enabled': false, 'assets_init_version_presets': '2.10.1'};
      setUp(() => SharedPreferences.setMockInitialValues(prefs));

      for (final (ending, content) in [('LF', _oldPortra), ('CRLF', _oldPortra.replaceAll('\n', '\r\n'))]) {
        test('an unedited bundled preset is replaced ($ending)', () async {
          write(name, content);
          await launch('B');
          expect(read(name), (await shipped())[name]);
          expect(read(name), isNot(contains('crs:Sharpness')));
        });
      }

      test('one with a single number changed stays', () async {
        final changed = _oldPortra.replaceFirst(RegExp('crs:Contrast2012="[^"]*"'), 'crs:Contrast2012="+1"');
        expect(changed, isNot(_oldPortra));
        write(name, changed);
        await launch('B');
        expect(read(name), changed);
      });

      test('deleted ones do not come back, new ones are added', () async {
        SharedPreferences.setMockInitialValues({...prefs, 'lightkiln_deleted_presets': jsonEncode([name, 'Fuji Eterna'])});
        await launch('B');
        expect(names(), isNot(contains(name)));
        expect(names(), isNot(contains('Fuji Eterna')));
        expect(names(), contains('Fuji Provia 100F'));
      });

      test('from the folders of e4pix: own and edited presets come along, and the bundled ones are not there twice', () async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
          pathProvider,
          (call) async =>
              call.method == 'getApplicationDocumentsDirectory' ? docs.path : p.join(docs.path, 'data', 'lightkiln'),
        );
        Directory(p.join(docs.path, 'data', 'lightkiln')).createSync(recursive: true);
        void old(String path, String content) => File(p.join(docs.path, path))
          ..createSync(recursive: true)
          ..writeAsStringSync(content);
        old('data/e4pix/shared_preferences.json', jsonEncode({'flutter.e4pix_deleted_presets': jsonEncode(['Fuji Eterna'])}));
        old('presets/$name.xmp', _oldPortra);
        old('presets/Vintage Warm.xmp', _xmp('+0.30'));
        old('presets/My Look.xmp', _xmp('+0.50'));

        await E4pixData.copy();
        final settings =
            jsonDecode(File(p.join(docs.path, 'data', 'lightkiln', 'shared_preferences.json')).readAsStringSync())
                as Map<String, dynamic>;
        SharedPreferences.setMockInitialValues({
          for (final MapEntry(:key, :value) in settings.entries) key.replaceFirst('flutter.', ''): value as Object,
        });
        final (_, container) = await launch('B');

        final bundled = await shipped();
        expect(names(), [...bundled.keys.where((name) => name != 'Fuji Eterna'), 'My Look']..sort());
        expect(listed(container), names());
        expect(read(name), bundled[name]);
        expect(read('Vintage Warm'), _xmp('+0.30'));
        expect(read('My Look'), _xmp('+0.50'));
      }, skip: !Platform.isWindows && !Platform.isLinux);

      test('a new preset does not overwrite an existing file of the same name', () async {
        write('Fuji Eterna', _xmp('+0.30'));
        await launch('B');
        expect(read('Fuji Eterna'), _xmp('+0.30'));
      });

      test('once there is a record, only the record counts', () async {
        SharedPreferences.setMockInitialValues({
          ...prefs,
          _versionKey: 'A',
          _hashesKey: jsonEncode({'$name.xmp': _sha('something else')}),
        });
        write(name, _oldPortra);
        await launch('B');
        expect(read(name), _oldPortra);
      });
    });

    test("removed from the bundled list: deleted if unedited, otherwise kept and from then on the user's", () async {
      SharedPreferences.setMockInitialValues({
        _versionKey: 'A',
        _hashesKey: jsonEncode({'Gone.xmp': _sha(_xmp('1')), 'Gone Changed.xmp': _sha(_xmp('1'))}),
      });
      write('Gone', _xmp('1'));
      write('Gone Changed', _xmp('2'));

      await launch('B');
      expect(names(), isNot(contains('Gone')));
      expect(read('Gone Changed'), _xmp('2'));

      write('Gone Changed', _xmp('1'));
      await launch('C');
      expect(read('Gone Changed'), _xmp('1'));
    });
  });

  test('a damaged preset: the others are listed as usual, and opening, updating or saving others does not change a byte of it', () async {
    await launch('A');
    final random = math.Random(4);
    final good = _xmp('+0.50');
    write('My Look', good);
    final broken = {
      for (var i = 0; i < 40; i++)
        'Broken $i': i.isEven ? damaged(random, utf8.encode(good)) : utf8.encode(damagedText(random, good)),
      // The name of a bundled preset.
      'Vintage Warm': utf8.encode(good.substring(0, 60)),
    };
    for (final MapEntry(:key, :value) in broken.entries) {
      file(key).writeAsBytesSync(value);
    }
    for (final version in ['A', 'B']) {
      final (notifier, container) = await launch(version);
      expect(listed(container), allOf(contains('My Look'), isNot(contains('Vintage Warm'))));
      expect(await notifier.saveCurrentAs('Saved in $version'), PresetNameResult.ok);
      expect(await notifier.saveCurrentAs('Vintage Warm'), PresetNameResult.taken);
      expect({for (final name in broken.keys) name: file(name).readAsBytesSync()}, broken);
    }
  });

  test('bundled presets: every field is recognized, the name fits, and exposure, white balance, sharpening and noise reduction are not set', () async {
    final builtin = await shipped();
    expect(builtin, hasLength(22));
    for (final MapEntry(key: name, value: xmp) in builtin.entries) {
      expect(name.length, lessThanOrEqualTo(21), reason: name);
      final (params, corrections) = XmpImport.parsePreset(xmp);
      expect(corrections, isEmpty, reason: name);
      // Removing any field changes what is read, so no field is written without being recognized.
      final fields = [
        ...RegExp(r'crs:\w+="[^"]*"').allMatches(xmp),
        ...RegExp(r'<crs:(\w+)>.*?</crs:\1>', dotAll: true).allMatches(xmp),
      ];
      expect(fields, isNotEmpty, reason: name);
      for (final field in fields) {
        final (without, _) = XmpImport.parsePreset(xmp.replaceRange(field.start, field.end, ''));
        expect(jsonEncode(without.toJson()), isNot(jsonEncode(params.toJson())), reason: '$name: ${field[0]}');
      }
    }
  });

  group('order:', () {
    /// The names in the list, in its order, without "Original".
    List<String> ordered(ProviderContainer c) =>
        [for (final preset in c.read(presetNotifierProvider).requireValue) preset.id].skip(1).toList();

    test('"Original", the user\'s own, the bundled ones, each sorted by name; a renamed one counts as the user\'s own, one replaced under the same name still as bundled', () async {
      final builtin = (await shipped()).keys.toList()..sort();
      write('Zebra', _xmp('+0.50'));
      write('A Look', _xmp('+0.50'));
      final (notifier, container) = await launch('A');
      expect(container.read(presetNotifierProvider).requireValue.first.id, 'origin');
      expect(ordered(container), ['A Look', 'Zebra', ...builtin]);

      await notifier.saveCurrentAs('My Look');
      await notifier.rename('Clean Portrait', 'Portrait 2');
      await notifier.saveCurrentAs('Bright Food', replace: true);
      final expected = ['A Look', 'My Look', 'Portrait 2', 'Zebra', ...builtin.where((n) => n != 'Clean Portrait')];
      expect(ordered(container), expected);

      final (_, reopened) = await launch('A');
      expect(ordered(reopened), expected);
    });

    testWidgets('the grid and the strip have the same order', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(6000, 3000);
      addTearDown(tester.view.reset);
      write('Zebra', _xmp('+0.50'));
      final (_, container) = (await tester.runAsync(() => launch('A')))!;
      final expected = container.read(presetNotifierProvider).requireValue.map((preset) => preset.name).toList();

      for (final list in [const PresetBar(), const PresetGrid()]) {
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(home: Scaffold(body: list)),
          ),
        );
        await tester.pump();
        final shown = [
          for (final text in tester.widgetList<Text>(find.byType(Text)))
            if (expected.contains(text.data)) text.data,
        ];
        expect(shown, expected, reason: '${list.runtimeType}');
      }
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    });
  });

  test('lens library: a version change overwrites files of the same name, deletes extra ones and clears the version record of the download; with the same version nothing changes', () async {
    final lens = p.join(docs.path, 'lensfun');
    Future<ReleaseResult> release(String version) {
      PackageInfo.setMockInitialValues(
        appName: 'Lightkiln',
        packageName: 'lightkiln',
        version: version,
        buildNumber: '0',
        buildSignature: '',
      );
      return LensfunDatabase.releaseBundled(lens);
    }

    final prefs = await SharedPreferences.getInstance();
    expect(await release('A'), ReleaseResult.released);
    final bundled = {for (final e in Directory(lens).listSync()) p.basename(e.path)};
    expect(bundled, isNotEmpty);

    final one = File(p.join(lens, bundled.first));
    final original = one.readAsBytesSync();
    one.writeAsStringSync('downloaded');
    File(p.join(lens, 'extra.xml')).writeAsStringSync('downloaded');
    await prefs.setString('lensfun_db_sha', 'abc');

    expect(await release('A'), ReleaseResult.skipped);
    expect(prefs.getString('lensfun_db_sha'), 'abc');
    expect(one.readAsStringSync(), 'downloaded');

    expect(await release('B'), ReleaseResult.released);
    expect({for (final e in Directory(lens).listSync()) p.basename(e.path)}, bundled);
    expect(one.readAsBytesSync(), original);
    expect(prefs.getString('lensfun_db_sha'), isNull);
  });

  group('blacks', () {
    // As written by 2.10.1 and earlier.
    String old({String blacks = 'crs:Blacks2012="+30.00"', String tk = '', String body = '/>', String about = ''}) =>
        '<?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?>\n'
        '<x:xmpmeta xmlns:x="adobe:ns:meta/"$tk>\n'
        '  <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">\n'
        '    <rdf:Description$about xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"\n'
        '      crs:Exposure2012="+0.50"\n'
        '      $blacks\n'
        '    $body\n'
        '  </rdf:RDF>\n'
        '</x:xmpmeta>\n'
        '<?xpacket end="w"?>\n';
    double blacks(String xmp) => XmpImport.parse(xmp, AdjustmentParams.neutral).$1.blacks;

    test('files from version 2.x are read with the sign flipped, all others as written', () {
      expect(blacks(old()), -30);
      expect(blacks('\uFEFF\n${old()}'), -30);
      expect(blacks(old(blacks: 'crs:Blacks2012="-12.50"')), 12.5);
      expect(blacks(old(tk: ' x:xmptk="Lightkiln 2"')), 30);
      expect(blacks(old(tk: ' x:xmptk="e4pix 2"')), 30);
      expect(blacks(old(tk: ' x:xmptk="Adobe XMP Core 7.0"', about: ' rdf:about=""')), 30);
      expect(blacks(old(about: ' rdf:about=""')), 30);
      const curve =
          '>\n<crs:ToneCurvePV2012><rdf:Seq><rdf:li>0, 10</rdf:li><rdf:li>255, 255</rdf:li></rdf:Seq></crs:ToneCurvePV2012>'
          '\n</rdf:Description>';
      expect(blacks(old(body: curve)), 30);
      // Without the xpacket, as the bundled presets are written.
      expect(blacks(old().split('\n').where((l) => !l.startsWith('<?')).join('\n')), 30);
    });

    test('0 stays 0, and unset blacks stay unset', () {
      final zero = blacks(old(blacks: 'crs:Blacks2012="0"'));
      expect(zero, 0);
      expect(zero.isNegative, isFalse);
      expect(blacks(old(blacks: 'crs:Whites2012="+5.00"')), 0);
    });

    test('bundled presets are read as written', () async {
      for (final MapEntry(key: name, value: xmp) in (await shipped()).entries) {
        final written = RegExp(r'crs:Blacks2012="([^"]+)"').firstMatch(xmp)?.group(1);
        expect(blacks(xmp), written == null ? 0 : double.parse(written), reason: name);
      }
    });

    test('what is written now carries the tool name and reads back with the same sign', () {
      final xmp = XmpExport.serialize(AdjustmentParams.neutral.copyWith(blacks: 30));
      expect(xmp, contains('x:xmptk="Lightkiln 2"'));
      expect(blacks(xmp), 30);
    });
  });

  test('a .xmp with only curves is readable, one with nothing is not', () {
    const curve =
        '<crs:ToneCurvePV2012><rdf:Seq><rdf:li>0, 20</rdf:li><rdf:li>255, 235</rdf:li></rdf:Seq></crs:ToneCurvePV2012>';
    String xmp(String body) =>
        '<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">'
        '<rdf:Description xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/">$body</rdf:Description>'
        '</rdf:RDF></x:xmpmeta>';
    final (params, _, _) = XmpImport.parse(xmp(curve), AdjustmentParams.neutral);
    expect(params.curves.master.points.first.y, closeTo(20 / 255, 1e-9));
    expect(() => XmpImport.parse(xmp(''), AdjustmentParams.neutral), throwsFormatException);
  });

  test('with WhiteBalance present (saved by Lightroom), temperature and tint are not read', () {
    String xmp(String fields) =>
        '<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">'
        '<rdf:Description xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/" $fields/></rdf:RDF></x:xmpmeta>';
    const values = 'crs:Temperature="4500" crs:Tint="+20" crs:Contrast2012="+10"';
    final base = AdjustmentParams.neutral.copyWith(temperature: 7000, tint: 5);

    for (final (name, skipped) in [('Custom', true), ('Daylight', true), ('As Shot', false)]) {
      final content = xmp('crs:WhiteBalance="$name" $values');
      final (params, hit, whiteBalanceSkipped) = XmpImport.parse(content, base);
      expect((params.temperature, params.tint, params.contrast), (7000, 5, 10), reason: name);
      expect(hit, hasLength(1), reason: name);
      expect(whiteBalanceSkipped, skipped, reason: name);
      expect(XmpImport.parsePreset(content).$2, isEmpty, reason: name);
    }
    // Files we write do not have it.
    final (params, hit, whiteBalanceSkipped) = XmpImport.parse(xmp(values), base);
    expect((params.temperature, params.tint), (4500, 20));
    expect(hit, hasLength(3));
    expect(whiteBalanceSkipped, isFalse);
    expect(XmpImport.parsePreset(xmp(values)).$2, {PhotoCorrection.whiteBalance});
  });

  test('exporting a preset: a number is added when the folder already has one, and the existing file is unchanged', () async {
    final first = await saveExportedPreset(docs.path, _xmp('1'));
    final second = await saveExportedPreset(docs.path, _xmp('2'));
    expect(p.basename(first.path), 'lightkiln_preset.xmp');
    expect(p.basename(second.path), 'lightkiln_preset_1.xmp');
    expect(first.readAsStringSync(), _xmp('1'));
    expect(second.readAsStringSync(), _xmp('2'));
  });

  group('name in use', () {
    test('saving under an existing name: files and list are unchanged', () async {
      write('My Look', _xmp('+0.50'));
      final (notifier, container) = await launch('A');
      final before = listed(container);
      expect(await notifier.saveCurrentAs('My Look'), PresetNameResult.taken);
      expect(read('My Look'), _xmp('+0.50'));
      expect(listed(container), before);

      expect(await notifier.saveCurrentAs('My Look', replace: true), PresetNameResult.ok);
      expect(read('My Look'), isNot(_xmp('+0.50')));
      expect(listed(container), before);
    });

    test('a name that differs only in case is the same name, and replacing leaves one entry', () async {
      write('My Look', _xmp('+0.50'));
      final (notifier, container) = await launch('A');
      final count = listed(container).length;
      expect(await notifier.saveCurrentAs('my look'), PresetNameResult.taken);
      expect(read('My Look'), _xmp('+0.50'));
      expect(await notifier.saveCurrentAs('my look', replace: true), PresetNameResult.ok);
      expect(listed(container), hasLength(count));
      expect(listed(container), names());
    }, skip: Platform.isWindows ? false : 'only a case-insensitive file system has this collision');

    test('the name taken by "Original" is refused for saving and renaming; a name that is empty after cleaning counts as no input', () async {
      final (notifier, container) = await launch('A');
      final before = listed(container);
      expect(await notifier.saveCurrentAs('origin', replace: true), PresetNameResult.reserved);
      expect(await notifier.rename('Vintage Warm', 'origin'), PresetNameResult.reserved);
      expect(await notifier.saveCurrentAs(' . '), PresetNameResult.empty);
      expect(await notifier.rename('Vintage Warm', '..'), PresetNameResult.empty);
      expect(names(), before);
      expect(listed(container), before);
    });

    // The latest save has not finished.
    var saving = false;

    /// Opens the save preset dialog, enters [name], taps Save, and waits until it asks whether to
    /// replace or the save is done. [whileOpen] runs while the dialog is open.
    Future<void> saveInDialog(
      WidgetTester tester,
      PresetNotifier notifier,
      String name, {
      void Function()? whileOpen,
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => TextButton(
                onPressed: () {
                  saving = true;
                  showSavePresetDialog(ctx, notifier).whenComplete(() => saving = false);
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), name);
      whileOpen?.call();
      await tester.tap(find.text('save'));
      await _pumpUntil(tester, () => !saving || find.text('presetReplaceTitle').evaluate().isNotEmpty);
    }

    testWidgets('saving under an existing name asks first: cancel changes nothing, only replace writes', (tester) async {
      write('My Look', _xmp('+0.50'));
      final (notifier, container) = (await tester.runAsync(() => launch('A')))!;
      final before = listed(container);

      await saveInDialog(tester, notifier, 'My Look');
      expect(find.text('presetReplaceTitle'), findsOneWidget);
      await tester.tap(find.text('cancel'));
      await _pumpUntil(tester, () => !saving);
      expect(read('My Look'), _xmp('+0.50'));
      expect(listed(container), before);

      await saveInDialog(tester, notifier, 'My Look');
      await tester.tap(find.text('presetReplace'));
      await _pumpUntil(tester, () => !saving);
      expect(read('My Look'), isNot(_xmp('+0.50')));
      expect(listed(container), before);
    });

    testWidgets('the photo changes while the name is entered: the one saved is the photo shown when "save preset" was tapped', (tester) async {
      final shown = _ShownDocument();
      final (notifier, container) = (await tester.runAsync(() => launch('A', shown: shown)))!;
      container.read(documentProvider);
      double saved() => XmpImport.parse(read('My Look'), AdjustmentParams.neutral).$1.exposure;

      shown.show('a.jpg', 1.0);
      await saveInDialog(tester, notifier, 'My Look', whileOpen: () => shown.show('b.jpg', -2.0));
      expect(saved(), 1.0);

      shown.show('a.jpg', 0.5);
      await saveInDialog(tester, notifier, 'My Look', whileOpen: () => shown.show('b.jpg', -2.0));
      expect(find.text('presetReplaceTitle'), findsOneWidget);
      shown.show('c.jpg', 3.0);
      await tester.tap(find.text('presetReplace'));
      await _pumpUntil(tester, () => !saving);
      expect(saved(), 0.5);
    });

    testWidgets('delete asks first: after cancel it is still there, only confirming deletes it', (tester) async {
      write('My Look', _xmp('+0.50'));
      final (notifier, container) = (await tester.runAsync(() => launch('A')))!;
      final mine = container.read(presetNotifierProvider).value!.firstWhere((p) => p.id == 'My Look');
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            home: Scaffold(
              body: Consumer(
                builder: (ctx, ref, _) => TextButton(
                  onPressed: () => showPresetOptions(ctx, ref, mine),
                  child: const Text('options'),
                ),
              ),
            ),
          ),
        ),
      );
      Future<void> delete({required String then}) async {
        await tester.tap(find.text('options'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('delete'));
        await tester.pumpAndSettle();
        expect(find.text('deletePreset'), findsOneWidget);
        await tester.tap(find.text(then));
        await tester.pumpAndSettle();
      }

      await delete(then: 'cancel');
      expect(file('My Look').existsSync(), isTrue);
      expect(listed(container), contains('My Look'));

      await delete(then: 'delete');
      await _pumpUntil(tester, () => !listed(container).contains('My Look'));
      expect(file('My Look').existsSync(), isFalse);
      expect(notifier.state.value, isNotEmpty);
    });

    testWidgets('a long press or a right click opens the options of a preset, except "Original"', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(6000, 3000);
      addTearDown(tester.view.reset);
      write('My Look', _xmp('+0.50'));
      final (_, container) = (await tester.runAsync(() => launch('A')))!;
      final original = container.read(presetNotifierProvider).requireValue.singleWhere((preset) => preset.resetsAll).name;

      for (final list in [const PresetBar(), const PresetGrid()]) {
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(home: Scaffold(body: list)),
          ),
        );
        await tester.pump();
        for (final (name, options) in [('My Look', true), (original, false)]) {
          for (final open in [
            () => tester.longPress(find.text(name)),
            () => tester.tap(find.text(name), buttons: kSecondaryButton, kind: PointerDeviceKind.mouse),
          ]) {
            await open();
            await tester.pumpAndSettle();
            expect(find.text('rename'), options ? findsOneWidget : findsNothing, reason: '${list.runtimeType}, $name');
            if (!options) continue;
            await tester.tapAt(Offset.zero);
            await tester.pumpAndSettle();
            expect(find.text('rename'), findsNothing);
          }
        }
      }
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('saving under the name taken by "Original": says it exists and offers no replacement', (tester) async {
      final (notifier, _) = (await tester.runAsync(() => launch('A')))!;
      await saveInDialog(tester, notifier, 'origin');
      expect(find.text('presetReplaceTitle'), findsNothing);
      expect(find.text('presetNameTaken'), findsOneWidget);
      expect(file('origin').existsSync(), isFalse);
    });

    test('renaming to an existing name: both files are unchanged', () async {
      write('One', _xmp('1'));
      write('Two', _xmp('2'));
      final (notifier, container) = await launch('A');
      final before = listed(container);
      expect(await notifier.rename('One', 'Two'), PresetNameResult.taken);
      expect(read('One'), _xmp('1'));
      expect(read('Two'), _xmp('2'));
      expect(listed(container), before);
    });

    test('renaming only in case is allowed', () async {
      write('My Look', _xmp('+0.50'));
      final (notifier, container) = await launch('A');
      expect(await notifier.rename('My Look', 'my look'), PresetNameResult.ok);
      expect(names(), contains('my look'));
      expect(names(), isNot(contains('My Look')));
      expect(listed(container), contains('my look'));
    });

    test('characters not allowed in file names are replaced, and the stored name can be read again', () async {
      final (notifier, container) = await launch('A');
      await notifier.saveCurrentAs('a/b?');
      expect(listed(container), contains('a_b_'));
      await notifier.rename('a_b_', 'c:d');
      expect(listed(container), contains('c_d'));

      final (_, reopened) = await launch('A');
      expect(listed(reopened), contains('c_d'));
      expect(listed(reopened), isNot(contains('a_b_')));
    });
  });
}
