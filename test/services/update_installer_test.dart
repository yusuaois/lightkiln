import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:lightkiln/services/app/update_download.dart';
import 'package:lightkiln/services/app/update_installer.dart';
import 'package:lightkiln/services/app/update_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory dir;
  late File package;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('lightkiln_install_');
    package = File(p.join(dir.path, 'update', 'new'))..createSync(recursive: true);
  });
  tearDown(() => dir.deleteSync(recursive: true));

  UpdateAsset assetOf(String text) => UpdateAsset(
    name: 'new',
    url: 'https://example.com/new',
    size: text.length,
    sha256: sha256.convert(text.codeUnits).toString(),
  );

  group('Windows', () {
    test('no package record, or a folder that is not writable: cannot be installed from the app', () async {
      final installer = WindowsInstaller(dir.path);
      expect(await installer.canInstall(), isFalse);
      File(p.join(dir.path, 'lightkiln-files.txt')).createSync();
      expect(await installer.canInstall(), isTrue);
      expect(await WindowsInstaller(p.join(dir.path, 'gone')).canInstall(), isFalse);
      expect(dir.listSync().map((f) => p.basename(f.path)), unorderedEquals(['lightkiln-files.txt', 'update']));
    });

    test('arguments for the installer', () async {
      final runs = <(String, List<String>, String?, ProcessStartMode)>[];
      final installer = WindowsInstaller(
        r'D:\照片 工具\Lightkiln',
        start: (exe, args, {workingDirectory, mode = ProcessStartMode.normal}) async {
          runs.add((exe, args, workingDirectory, mode));
          return Process.start(Platform.resolvedExecutable, ['--version']);
        },
      );
      expect(await installer.install(package, assetOf(''), reopen: true, language: 'zh'), isTrue);
      expect(await installer.install(package, assetOf(''), reopen: false, language: 'de'), isTrue);
      final log = '/LOG=${p.join(dir.path, 'update_install.log')}';
      expect(runs.first.$1, package.path);
      expect(runs.first.$2, ['/SILENT', '/UPDATE=1', r'/DIR=D:\照片 工具\Lightkiln', '/LANG=zh', log]);
      expect(runs.last.$2, [
        '/VERYSILENT',
        '/SUPPRESSMSGBOXES',
        '/UPDATE=quiet',
        r'/DIR=D:\照片 工具\Lightkiln',
        '/LANG=en',
        log,
      ]);
      expect({for (final r in runs) (r.$3, r.$4)}, {(dir.path, ProcessStartMode.detached)});
    });
  });

  group('AppImage', () {
    late File image;
    setUp(() {
      image = File(p.join(dir.path, 'My lightkiln.AppImage'))..writeAsStringSync('old');
      package.writeAsStringSync('new!');
    });

    List<String> names() => [for (final f in dir.listSync()) p.basename(f.path)]..sort();

    test('replaces it, executable, with nothing left next to it', () async {
      final running = image.openSync();
      final installer = AppImageInstaller(image.path);
      expect(await installer.canInstall(), isTrue);
      expect(await installer.install(package, assetOf('new!'), reopen: false, language: 'zh'), isTrue);
      expect(image.readAsStringSync(), 'new!');
      expect(image.statSync().mode & 0x1FF, 0x1ED);
      expect(names(), ['My lightkiln.AppImage', 'update']);
      // The running one is still the old one.
      expect(String.fromCharCodes(running.readSync(9)), 'old');
      running.closeSync();
    });

    test('the copy does not match: the old one is untouched', () async {
      await expectLater(
        AppImageInstaller(image.path).install(package, assetOf('new?'), reopen: false, language: 'zh'),
        throwsA(isA<UpdateException>().having((e) => e.problem, 'problem', UpdateProblem.mismatch)),
      );
      expect(image.readAsStringSync(), 'old');
      expect(names(), ['My lightkiln.AppImage', 'update']);
    });

    test('a link: the file it points to is replaced', () async {
      final link = Link(p.join(dir.path, 'lightkiln'))..createSync(image.path);
      await AppImageInstaller(link.path).install(package, assetOf('new!'), reopen: false, language: 'zh');
      expect(FileSystemEntity.isLinkSync(link.path), isTrue);
      expect(image.readAsStringSync(), 'new!');
    });
  }, skip: Platform.isWindows ? 'chmod' : false);
}
