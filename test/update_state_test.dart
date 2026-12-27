// Every step of an update from the check to the installation: real downloads (from a local server),
// real files and a fake installer.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:lightkiln/services/app/update_download.dart';
import 'package:lightkiln/services/app/update_installer.dart';
import 'package:lightkiln/services/app/update_service.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'helpers/log_lines.dart';

class FakeInstaller implements UpdateInstaller {
  FakeInstaller({this.writable = true, this.quits = true, this.error});
  bool writable, quits;
  Object? error;
  final installed = <(String, bool)>[];

  @override
  InstallKind get kind => InstallKind.windows;
  @override
  Future<String?> abi() async => null;
  @override
  bool get installsOnExit => true;
  @override
  Future<bool> canInstall() async => writable;
  @override
  Future<bool> install(File package, UpdateAsset asset, {required bool reopen, required String language}) async {
    installed.add((p.basename(package.path), reopen));
    if (error != null) throw error!;
    return quits;
  }
}

void main() {
  const name = 'lightkiln_v3.0.1_Windows_Setup.exe';
  final bytes = Uint8List.fromList(List.generate(2500 * 1000, (i) => i % 251));
  late Directory dir;
  late FakeInstaller installer;
  late ProviderContainer c;
  late List<UpdateState> states;

  /// The answer of the release page; null means no connection.
  late Map<String, Object?>? release;

  void open({FakeInstaller? withInstaller, bool canInstall = true}) {
    installer = withInstaller ?? FakeInstaller();
    states = [];
    c = ProviderContainer(
      overrides: [
        updateInstallerProvider.overrideWithValue(canInstall ? installer : null),
        updateFolderProvider.overrideWith((ref) async => Directory(p.join(dir.path, 'update'))),
      ],
    );
    c.listen(updateProvider, (_, s) => states.add(s));
    addTearDown(c.dispose);
  }

  UpdateNotifier notifier() => c.read(updateProvider.notifier);
  UpdateState state() => c.read(updateProvider);

  Future<T> online<T>(Future<T> Function() body) => http.runWithClient(
    body,
    () => MockClient((_) async {
      if (release == null) throw const SocketException('offline');
      return http.Response.bytes(utf8.encode(jsonEncode(release)), 200);
    }),
  );

  Future<void> start({String version = '3.0.0'}) async {
    PackageInfo.setMockInitialValues(
      appName: 'Lightkiln',
      packageName: 'lightkiln',
      version: version,
      buildNumber: '1',
      buildSignature: '',
    );
    await online(notifier().start);
  }

  File package([String file = name]) => File(p.join(dir.path, 'update', file));

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    dir = Directory.systemTemp.createTempSync('lightkiln_update_state_');
    addTearDown(() => dir.deleteSync(recursive: true));
    release = {
      'tag_name': 'v3.0.1',
      'html_url': 'https://github.com/yusuaois/lightkiln/releases/tag/v3.0.1',
      'body': '* one fix',
      'assets': [
        {
          'name': name,
          'browser_download_url': 'https://127.0.0.1:1/$name',
          'size': bytes.length,
          'digest': 'sha256:${sha256.convert(bytes)}',
        },
      ],
    };
    open();
  });

  test('new version; "later": not mentioned again this time; "skip": never mentioned again, except when checking for updates by hand', () async {
    await start();
    expect(state(), isA<UpdateFound>().having((s) => s.installs, 'installs', isTrue));
    expect(package().existsSync(), isFalse, reason: 'nothing is downloaded before the user asks for the update');
    notifier().later();
    expect(state(), isA<UpdateNone>());

    open();
    await start();
    await notifier().skip();
    expect(state(), isA<UpdateNone>());
    open();
    await start();
    expect(state(), isA<UpdateNone>());
    expect(await online(notifier().check), UpdateCheck.found);
    expect(state(), isA<UpdateFound>());
  });

  test('checking at startup is off: no check', () async {
    SharedPreferences.setMockInitialValues({'update_check_on_start': false});
    await loadSettings(c);
    await start();
    expect(states, isEmpty);
  });

  test('no connection; already up to date', () async {
    await start(version: '3.0.1');
    expect(state(), isA<UpdateNone>());
    expect(await online(notifier().check), UpdateCheck.upToDate);
    release = null;
    expect(await online(notifier().check), UpdateCheck.failed);
    expect(states, everyElement(isA<UpdateNone>()));
  });

  test('no checksum, or a folder that is not writable: links to the release page; not installable from the app: links to the download', () async {
    final asset = (release!['assets']! as List).single as Map<String, Object?>;
    installer.writable = false;
    await start();
    expect(state(), isA<UpdateFound>().having((s) => (s.asset, s.installs), '', (null, false)));

    installer.writable = true;
    final digest = asset.remove('digest');
    await online(notifier().check);
    expect(state(), isA<UpdateFound>().having((s) => (s.asset, s.installs), '', (null, false)));

    asset['digest'] = digest;
    asset['name'] = 'lightkiln_v3.0.1_Linux_Portable.tar.gz';
    open(canInstall: false);
    await start();
    expect(state(), isA<UpdateFound>().having((s) => (s.asset?.name, s.installs), '', (asset['name'], false)));
  }, testOn: 'linux');

  test('failed download: says so, and tapping again retries; a finished one is still there after a restart', () async {
    await start();
    await notifier().download(); // nobody listens at this address
    expect(state(), isA<UpdateFailed>().having((s) => s.problem, 'problem', UpdateProblem.download));

    package().parent.createSync(recursive: true);
    package().writeAsBytesSync(bytes);
    await notifier().download();
    expect(state(), isA<UpdateReady>().having((s) => s.installsOnExit, 'installsOnExit', isTrue));

    open();
    await start();
    expect(state(), isA<UpdateReady>());
  });

  test('the log has what a check found', () async {
    Future<List<String>> checking() => logLines(() => online(notifier().check));
    expect(await logLines(start), ['[Update] 3.0.1 is available: $name, 2.5 MB']);
    installer.writable = false;
    expect(await checking(), ['[Update] 3.0.1 is available: $name, 2.5 MB, cannot be installed in the app']);
    await notifier().skip();
    expect(await logLines(start), ['[Update] 3.0.1 is available, but was skipped']);
    release!['assets'] = <Object?>[];
    expect(await checking(), ['[Update] 3.0.1 is available: no file for windows']);
    release!['tag_name'] = 'v3.0.0';
    expect(await checking(), ['[Update] up to date, the latest version is 3.0.0']);
    release!['tag_name'] = null;
    expect(await checking(), ['[Update] check failed: the answer has no version']);
    release = null;
    expect(await checking(), ['[Update] check failed: SocketException: offline']);
    expect(
      await logLines(
        () => http.runWithClient(
          notifier().check,
          () => MockClient((_) async => http.Response('', 403, headers: {'x-ratelimit-remaining': '0'})),
        ),
      ),
      ['[Update] check failed: HTTP 403, too many requests'],
    );
  });

  group('after the download', () {
    setUp(() async {
      package().parent.createSync(recursive: true);
      package().writeAsBytesSync(bytes);
      package('lightkiln_v3.0.0_Windows_Setup.exe').writeAsBytesSync([1]);
      await start();
      expect(state(), isA<UpdateReady>());
      expect(package('lightkiln_v3.0.0_Windows_Setup.exe').existsSync(), isFalse, reason: 'the old package is deleted');
    });

    Future<bool> install() => notifier().install(reopen: true, language: 'zh');

    test('installed: the next start says it was updated, and the package is deleted', () async {
      expect(await install(), isTrue);
      expect(installer.installed, [(name, true)]);
      open();
      await start(version: '3.0.1');
      expect(state(), isA<UpdateDone>().having((s) => s.version, 'version', '3.0.1'));
      expect(package().existsSync(), isFalse);
      open();
      await start(version: '3.0.1');
      expect(state(), isA<UpdateNone>(), reason: 'said only once');
    });

    test('the next start is still the old version: says it was not installed, and tapping again makes it ready to install', () async {
      expect(await install(), isTrue);
      open();
      await start();
      expect(state(), isA<UpdateFailed>().having((s) => s.problem, 'problem', UpdateProblem.install));
      await notifier().download();
      expect(state(), isA<UpdateReady>());
      open();
      await start();
      expect(state(), isA<UpdateReady>(), reason: 'not tried again, so not mentioned again');
    });

    test('the log says that it was tried and how it ended, with the log of the setup program', () async {
      final trying = await logLines(() => notifier().install(reopen: false, language: 'zh'));
      expect(trying, ['[Update] installing $name on exit', '[Update] closing the app for the update']);
      setupLog(package().parent).writeAsStringSync('*** Setup exit code: 5\r\n');
      open();
      expect(await logLines(start), [
        '[Update] failed to install 3.0.1, log of the setup program:\n*** Setup exit code: 5',
        '[Update] 3.0.1 is available: $name, 2.5 MB, downloaded already',
      ]);
      expect(await logLines(start), hasLength(1), reason: 'told only once');

      await notifier().download();
      await install();
      setupLog(package().parent).deleteSync();
      open();
      expect(await logLines(() => start(version: '3.0.1')), [
        '[Update] this is 3.0.1, the last run was 3.0.0',
        '[Update] installed 3.0.1',
        '[Update] up to date, the latest version is 3.0.1',
      ]);
    });

    test('verified again before the installation: a changed package is deleted, not installed', () async {
      package().writeAsBytesSync([...bytes.sublist(1), 1]);
      expect(await install(), isFalse);
      expect(installer.installed, isEmpty);
      expect(state(), isA<UpdateFailed>().having((s) => s.problem, 'problem', UpdateProblem.mismatch));
      expect(package().existsSync(), isFalse);
    });

    test('the installer did not start; the user canceled in the system dialog', () async {
      installer.error = const ProcessException('setup', []);
      expect(await install(), isFalse);
      expect(state(), isA<UpdateFailed>().having((s) => s.problem, 'problem', UpdateProblem.install));
      await notifier().download();
      installer
        ..error = null
        ..quits = false;
      expect(await install(), isFalse);
      expect(state(), isA<UpdateReady>());
      open();
      await start();
      expect(state(), isA<UpdateReady>(), reason: 'a cancel does not count as a failed installation');
    });

    test('an even newer version replaces it, and the old package is deleted', () async {
      release!['tag_name'] = 'v3.0.2';
      final asset = (release!['assets']! as List).single as Map<String, Object?>;
      asset['name'] = 'lightkiln_v3.0.2_Windows_Setup.exe';
      open();
      await start();
      expect(state(), isA<UpdateFound>().having((s) => s.info.latestVersion, 'version', '3.0.2'));
      expect(package().existsSync(), isFalse);
    });
  });
}
