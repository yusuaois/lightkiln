// License page: the licenses of the native libraries, models, lens library and film presets are all
// there, and nothing in assets/licenses/ is left unregistered.
import 'dart:convert';
import 'dart:io';

import 'package:lightkiln/services/app/third_party_licenses.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  /// Component → its licenses joined together.
  Future<Map<String, String>> registered() async {
    LicenseRegistry.reset();
    addTearDown(LicenseRegistry.reset);
    registerThirdPartyLicenses();
    final texts = <String, String>{};
    await for (final entry in LicenseRegistry.licenses) {
      final text = entry.paragraphs.map((e) => e.text).join('\n');
      for (final name in entry.packages) {
        texts[name] = '${texts[name] ?? ''}$text\n';
      }
    }
    return texts;
  }

  test('every file in the folder is registered, and every registered one has a file', () {
    final files = Directory(thirdPartyLicensesDir).listSync().map((e) => p.basename(e.path));
    expect(files.toSet(), thirdPartyLicenses.keys.toSet());
  });

  test('every component gets its own license', () async {
    final texts = await registered();
    expect(texts.keys.toSet(), thirdPartyLicenses.values.expand((names) => names).toSet());

    const lgpl21 = 'GNU LESSER GENERAL PUBLIC LICENSE\nVersion 2.1';
    for (final name in ['LibRaw', 'libgphoto2', 'libusb', 'libltdl']) {
      expect(texts[name], contains(lgpl21), reason: name);
    }
    expect(texts['libgphoto2'], contains('GNU LESSER GENERAL PUBLIC LICENSE\nVersion 3'));
    expect(texts['GCC runtime libraries'], contains('GCC RUNTIME LIBRARY EXCEPTION'));
    expect(texts['libjxl'], contains('Additional IP Rights Grant (Patents)'));
    expect(texts['EdgeSAM'], allOf(contains('S-Lab License 1.0'), contains('non-commercial')));
  });

  test('texts with CRLF line breaks read the same as with LF', () async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMessageHandler('flutter/assets', null));
    Future<Map<String, String>> readWith(String lineBreak) {
      messenger.setMockMessageHandler('flutter/assets', (message) async {
        final file = File(Uri.decodeFull(utf8.decode(Uint8List.sublistView(message!))));
        final text = file.readAsStringSync().replaceAll('\r\n', '\n').replaceAll('\n', lineBreak);
        return ByteData.sublistView(utf8.encode(text));
      });
      return registered();
    }

    expect(await readWith('\r\n'), await readWith('\n'));
  });

  test('the list of film presets is the ones whose files say they follow RawTherapee', () async {
    final fromRawTherapee = {
      for (final f in Directory('assets/presets').listSync().whereType<File>())
        if (f.readAsStringSync().contains('RawTherapee')) p.basenameWithoutExtension(f.path),
    };
    final text = File('${thirdPartyLicensesDir}film-presets.txt').readAsStringSync();
    final listed = text.split('same license:').last.split('\n').map((l) => l.trim()).where((l) => l.isNotEmpty);
    expect(listed.toSet(), fromRawTherapee);
  });
}
