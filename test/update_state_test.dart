// Every step of an update from the check to the installation: real downloads (from a local server),
// real files and a fake installer.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:e4pix/services/app/update_download.dart';
import 'package:e4pix/services/app/update_installer.dart';
import 'package:e4pix/services/app/update_service.dart';
import 'package:e4pix/state/providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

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
  const name = 'e4pix_v3.0.1_Windows_Setup.exe';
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
      appName: 'e4pix',
      packageName: 'e4pix',
      version: version,
      buildNumber: '1',
      buildSignature: '',
    );
    await online(notifier().start);
  }

  File package([String file = name]) => File(p.join(dir.path, 'update', file));

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    dir = Directory.systemTemp.createTempSync('e4pix_update_state_');
    addTearDown(() => dir.deleteSync(recursive: true));
    release = {
      'tag_name': 'v3.0.1',
      'html_url': 'https://github.com/yusuaois/e4pix/releases/tag/v3.0.1',
      'body': '* 一处',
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

  test('有新版本；稍后：这次不再说；跳过：以后也不说，点检查更新照样说', () async {
    await start();
    expect(state(), isA<UpdateFound>().having((s) => s.installs, 'installs', isTrue));
    expect(package().existsSync(), isFalse, reason: '没有点更新就不下载');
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

  test('启动时检查更新关着：不查', () async {
    SharedPreferences.setMockInitialValues({'update_check_on_start': false});
    await loadSettings(c);
    await start();
    expect(states, isEmpty);
  });

  test('连不上、已是最新', () async {
    await start(version: '3.0.1');
    expect(state(), isA<UpdateNone>());
    expect(await online(notifier().check), UpdateCheck.upToDate);
    release = null;
    expect(await online(notifier().check), UpdateCheck.failed);
    expect(states, everyElement(isA<UpdateNone>()));
  });

  test('没有校验和、文件夹写不了：给发布页；不能在应用里装的：给下载地址', () async {
    final asset = (release!['assets']! as List).single as Map<String, Object?>;
    installer.writable = false;
    await start();
    expect(state(), isA<UpdateFound>().having((s) => (s.asset, s.installs), '', (null, false)));

    installer.writable = true;
    final digest = asset.remove('digest');
    await online(notifier().check);
    expect(state(), isA<UpdateFound>().having((s) => (s.asset, s.installs), '', (null, false)));

    asset['digest'] = digest;
    asset['name'] = 'e4pix_v3.0.1_Linux_Portable.tar.gz';
    open(canInstall: false);
    await start();
    expect(state(), isA<UpdateFound>().having((s) => (s.asset?.name, s.installs), '', (asset['name'], false)));
  }, testOn: 'linux');

  test('下载没成：说出来，再点一次；下好以后关掉再开还在', () async {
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

  group('下好以后', () {
    setUp(() async {
      package().parent.createSync(recursive: true);
      package().writeAsBytesSync(bytes);
      package('e4pix_v3.0.0_Windows_Setup.exe').writeAsBytesSync([1]);
      await start();
      expect(state(), isA<UpdateReady>());
      expect(package('e4pix_v3.0.0_Windows_Setup.exe').existsSync(), isFalse, reason: '旧的安装包删掉');
    });

    Future<bool> install() => notifier().install(reopen: true, language: 'zh');

    test('装上：下次打开说已更新，安装包删掉', () async {
      expect(await install(), isTrue);
      expect(installer.installed, [(name, true)]);
      open();
      await start(version: '3.0.1');
      expect(state(), isA<UpdateDone>().having((s) => s.version, 'version', '3.0.1'));
      expect(package().existsSync(), isFalse);
      open();
      await start(version: '3.0.1');
      expect(state(), isA<UpdateNone>(), reason: '只说一次');
    });

    test('下次打开还是旧版：说没有装上，再点回到能装的样子', () async {
      expect(await install(), isTrue);
      open();
      await start();
      expect(state(), isA<UpdateFailed>().having((s) => s.problem, 'problem', UpdateProblem.install));
      await notifier().download();
      expect(state(), isA<UpdateReady>());
      open();
      await start();
      expect(state(), isA<UpdateReady>(), reason: '没有再试，就不再说');
    });

    test('装之前再核对：被改过的不装，删掉', () async {
      package().writeAsBytesSync([...bytes.sublist(1), 1]);
      expect(await install(), isFalse);
      expect(installer.installed, isEmpty);
      expect(state(), isA<UpdateFailed>().having((s) => s.problem, 'problem', UpdateProblem.mismatch));
      expect(package().existsSync(), isFalse);
    });

    test('安装程序没开起来；用户在系统的窗口里点了取消', () async {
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
      expect(state(), isA<UpdateReady>(), reason: '取消的不算没装上');
    });

    test('有了更新的版本：换成它，旧的安装包删掉', () async {
      release!['tag_name'] = 'v3.0.2';
      final asset = (release!['assets']! as List).single as Map<String, Object?>;
      asset['name'] = 'e4pix_v3.0.2_Windows_Setup.exe';
      open();
      await start();
      expect(state(), isA<UpdateFound>().having((s) => s.info.latestVersion, 'version', '3.0.2'));
      expect(package().existsSync(), isFalse);
    });
  });
}
