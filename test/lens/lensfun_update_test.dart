// Updating the lens database: names in the archive and a damaged entry. Offline, with fake
// responses.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/services/lens/lensfun_update_service.dart';

import '../helpers/temp_dir.dart';

void main() {
  late Directory base;
  late Directory library;

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    base = await Directory.systemTemp.createTemp('lightkiln_lens_update_');
    addTearDown(() => deleteTempDir(base));
    library = Directory(p.join(base.path, 'lensfun'))..createSync();
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => base.path);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  });

  Uint8List zip(Map<String, String> files) {
    final archive = Archive();
    for (final MapEntry(:key, :value) in files.entries) {
      archive.add(ArchiveFile.bytes('lensfun-1/$key', utf8.encode(value)));
    }
    return Uint8List.fromList(ZipEncoder().encode(archive));
  }

  Future<bool> update(Uint8List body) => http.runWithClient(
    () => LensfunUpdateService.downloadAndExtract('1'),
    () => MockClient((_) async => http.Response.bytes(body, 200)),
  );

  Map<String, String> written() => {
    for (final f in library.listSync()) p.basename(f.path): File(f.path).readAsStringSync(),
  };

  test('takes only plainly named .xml files from data/db and records the version', () async {
    expect(
      await update(
        zip({
          'data/db/slr-canon.xml': '<a/>',
          'data/db/om-system.xml': '<b/>',
          'data/db/timestamp.txt': '1',
          'data/other.xml': 'x',
          r'data/db/..\..\up.xml': 'x',
          r'data/db/C:up.xml': 'x',
          'data/db/../../up.xml': 'x',
          'data/db/.. /up.xml': 'x',
        }),
      ),
      isTrue,
    );
    expect(written(), {'slr-canon.xml': '<a/>', 'om-system.xml': '<b/>', 'up.xml': 'x'});
    expect(base.listSync().map((f) => p.basename(f.path)), ['lensfun']);
    expect(await LensfunUpdateService.localSha(), '1');
  });

  test('one damaged entry: nothing is replaced, and it is downloaded again next time', () async {
    File(p.join(library.path, 'slr-canon.xml')).writeAsStringSync('old');
    final text = [for (var i = 0; i < 500; i++) 'lens $i'].join();
    final good = zip({'data/db/slr-canon.xml': text, 'data/db/slr-nikon.xml': text.toUpperCase()});
    final at = good.length ~/ 4;
    final cut = Uint8List.sublistView(good, 0, good.length ~/ 2);
    for (final bad in [Uint8List.fromList(good)..fillRange(at, at + 8, 0), cut, Uint8List(64), Uint8List(0)]) {
      expect(await update(bad), isFalse);
      expect(written(), {'slr-canon.xml': 'old'});
      expect(await LensfunUpdateService.localSha(), isNull);
    }
    expect(await update(good), isTrue);
    expect(written(), {'slr-canon.xml': text, 'slr-nikon.xml': text.toUpperCase()});
  });
}
