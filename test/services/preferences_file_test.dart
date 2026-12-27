// The single JSON with the settings on Windows and Linux: the app opens even when it is damaged,
// and the damaged copy is kept.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:e4pix/services/app/preferences_file.dart';

import '../helpers/temp_dir.dart';

void main() {
  late Directory dir;
  late File file, backup;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('e4pix_preferences_');
    file = File(p.join(dir.path, 'shared_preferences.json'));
    backup = File('${file.path}.bak');
  });
  tearDown(() => deleteTempDir(dir));

  const good = '{"flutter.locale":"zh_CN","flutter.ai_key_x":"secret","flutter.keybindings_v1":"{}","flutter.n":1.5}';

  List<String> names() => [for (final e in dir.listSync()) p.basename(e.path)]..sort();

  /// Reads like the plugin (`SharedPreferences.getInstance`).
  Map<String, Object> asPlugin() =>
      file.existsSync() ? Map<String, Object>.from((jsonDecode(file.readAsStringSync()) as Map).cast<String, Object>()) : {};

  test('读得出：另存一份，设置变了才换', () async {
    expect(await PreferencesFile.repairIn(dir.path), isNull, reason: '第一次打开，还没有文件');
    expect(names(), isEmpty);

    file.writeAsStringSync(good);
    expect(await PreferencesFile.repairIn(dir.path), isNull);
    expect(file.readAsStringSync(), good);
    expect(backup.readAsStringSync(), good);

    final before = backup.statSync().modified;
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await PreferencesFile.repairIn(dir.path);
    expect(backup.statSync().modified, before);

    file.writeAsStringSync('{"flutter.n":2}');
    await PreferencesFile.repairIn(dir.path);
    expect(backup.readAsStringSync(), '{"flutter.n":2}');
    expect(names(), ['shared_preferences.json', 'shared_preferences.json.bak']);
  });

  for (final (name, bytes) in [
    ('写到一半', utf8.encode(good.substring(0, 40))),
    ('全是 0', List.filled(good.length, 0)),
    ('空的', const <int>[]),
    ('不是一个对象', utf8.encode('["flutter.n"]')),
    ('不是 UTF-8', [0x7B, 0x22, 0xFF, 0xFE, 0x22, 0x3A, 0x31, 0x7D]),
  ]) {
    test('$name：换上备份，坏的那份原样留着', () async {
      backup.writeAsStringSync(good);
      file.writeAsBytesSync(bytes);
      final r = await PreferencesFile.repairIn(dir.path);
      expect(r!.restored, isTrue);
      expect(asPlugin()['flutter.ai_key_x'], 'secret');
      expect(p.basename(r.damagedPath), startsWith('shared_preferences.json.corrupt-'));
      expect(File(r.damagedPath).readAsBytesSync(), bytes);
      expect(names(), hasLength(3));
    });

    test('$name、没有备份：从头来，坏的那份原样留着', () async {
      file.writeAsBytesSync(bytes);
      final r = await PreferencesFile.repairIn(dir.path);
      expect(r!.restored, isFalse);
      expect(asPlugin(), isEmpty);
      expect(File(r.damagedPath).readAsBytesSync(), bytes);
    });
  }

  test('备份也坏了：从头来', () async {
    backup.writeAsStringSync('{"flutter');
    file.writeAsStringSync('');
    expect((await PreferencesFile.repairIn(dir.path))!.restored, isFalse);
    expect(asPlugin(), isEmpty);
  });

  test('坏的只留最近一份', () async {
    final old = File('${file.path}.corrupt-20200101-000000')..writeAsStringSync('old');
    backup.writeAsStringSync(good);
    file.writeAsStringSync('new');
    final r = await PreferencesFile.repairIn(dir.path);
    expect(old.existsSync(), isFalse);
    expect(File(r!.damagedPath).readAsStringSync(), 'new');
  });

  test('只坏了一项：丢掉那一项，别的照读', () async {
    file.writeAsStringSync(
      '{"flutter.locale":5,"flutter.a":null,"flutter.b":{"x":1},"flutter.c":[1],"flutter.d":["x"],"flutter.n":2.5,'
      '"flutter.on":true,"flutter.s":"文字"}',
    );
    expect(await PreferencesFile.repairIn(dir.path), isNull);
    expect(asPlugin(), {
      'flutter.d': ['x'],
      'flutter.n': 2.5,
      'flutter.on': true,
      'flutter.s': '文字',
    });
  });
}
