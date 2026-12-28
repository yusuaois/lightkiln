import 'dart:io';

import 'package:lightkiln/services/app/update_http.dart';
import 'package:lightkiln/services/app/update_service.dart';
import 'package:flutter_test/flutter_test.dart';

UpdateAsset asset(String name) => UpdateAsset(name: name, url: 'https://example.com/$name', size: 1);

void main() {
  group('which kind is installed', () {
    const image = {'APPIMAGE': '/home/a/lightkiln.AppImage', 'APPDIR': '/tmp/.mount_lightkilnAb'};
    InstallKind? kind(String os, String executable, [Map<String, String> environment = const {}]) =>
        installKindOf(os: os, executable: executable, environment: environment);

    test('each platform', () {
      expect(kind('windows', r'C:\Lightkiln\lightkiln.exe'), InstallKind.windows);
      expect(kind('macos', '/Applications/Lightkiln.app/Contents/MacOS/Lightkiln'), InstallKind.macos);
      expect(kind('android', '/system/bin/app_process64'), InstallKind.android);
      expect(kind('ios', '/var/containers/Bundle/Application/A/Runner.app/Runner'), InstallKind.ios);
      expect(kind('fuchsia', '/pkg/bin/lightkiln'), isNull);
    });

    test('three Linux packages', () {
      expect(kind('linux', '/tmp/.mount_lightkilnAb/usr/bin/lightkiln', image), InstallKind.appImage);
      expect(kind('linux', '/opt/lightkiln/lightkiln'), InstallKind.deb);
      expect(kind('linux', '/home/a/lightkiln/lightkiln'), InstallKind.tarGz);
    });

    test('opened from another AppImage: does not count as an AppImage', () {
      expect(kind('linux', '/home/a/lightkiln/lightkiln', image), InstallKind.tarGz);
      expect(kind('linux', '/opt/lightkiln/lightkiln', image), InstallKind.deb);
      expect(kind('linux', '/tmp/.mount_lightkilnAbc/lightkiln', image), InstallKind.tarGz);
      expect(kind('linux', '/home/a/lightkiln', {'APPIMAGE': '', 'APPDIR': ''}), InstallKind.tarGz);
    });
  });

  group('choosing the file', () {
    final release = [
      asset('lightkiln_3.0.0_Linux_amd64.deb'),
      asset('lightkiln_v3.0.0_Android_arm64-v8a.apk'),
      asset('lightkiln_v3.0.0_Android_armeabi-v7a.apk'),
      asset('lightkiln_v3.0.0_Android_universal.apk'),
      asset('lightkiln_v3.0.0_Linux_AppImage.AppImage'),
      asset('lightkiln_v3.0.0_Linux_Portable.tar.gz'),
      asset('lightkiln_v3.0.0_Windows_Portable.zip'),
      asset('lightkiln_v3.0.0_Windows_Setup.exe'),
      asset('lightkiln_v3.0.0_iOS.ipa'),
      asset('lightkiln_v3.0.0_macOS.dmg'),
    ];
    String? pick(InstallKind kind, {String? abi, List<UpdateAsset>? from}) =>
        pickAsset(from ?? release, kind, abi: abi)?.name;

    test('each kind takes its own', () {
      expect(pick(InstallKind.windows), 'lightkiln_v3.0.0_Windows_Setup.exe');
      expect(pick(InstallKind.macos), 'lightkiln_v3.0.0_macOS.dmg');
      expect(pick(InstallKind.ios), 'lightkiln_v3.0.0_iOS.ipa');
      expect(pick(InstallKind.appImage), 'lightkiln_v3.0.0_Linux_AppImage.AppImage');
      expect(pick(InstallKind.deb), 'lightkiln_3.0.0_Linux_amd64.deb');
      expect(pick(InstallKind.tarGz), 'lightkiln_v3.0.0_Linux_Portable.tar.gz');
    });

    test('Android goes by the architecture of the device, and uses the universal package when there is none for it', () {
      expect(pick(InstallKind.android, abi: 'arm64-v8a'), 'lightkiln_v3.0.0_Android_arm64-v8a.apk');
      expect(pick(InstallKind.android, abi: 'armeabi-v7a'), 'lightkiln_v3.0.0_Android_armeabi-v7a.apk');
      expect(pick(InstallKind.android, abi: 'x86_64'), 'lightkiln_v3.0.0_Android_universal.apk');
      expect(pick(InstallKind.android), 'lightkiln_v3.0.0_Android_universal.apk');
    });

    test('packages for other architectures added later are not picked, even when listed first', () {
      final later = [
        asset('lightkiln_3.2.0_Linux_aarch64.deb'),
        asset('lightkiln_3.2.0_Linux_amd64.deb'),
        asset('lightkiln_v3.2.0_Linux_AppImage-aarch64.AppImage'),
        asset('lightkiln_v3.2.0_Linux_AppImage.AppImage'),
        asset('lightkiln_v3.2.0_Linux_Arm64_Portable.tar.gz'),
        asset('lightkiln_v3.2.0_Linux_Portable.tar.gz'),
        asset('lightkiln_v3.2.0_Windows_Arm64_Setup.exe'),
        asset('lightkiln_v3.2.0_Windows_Setup.exe'),
        asset('lightkiln_v3.2.0_Windows_Setup.exe.sig'),
        asset('lightkiln_v3.2.0_iOS_Simulator.dmg'),
        asset('lightkiln_v3.2.0_iOS_Signed.ipa'),
        asset('lightkiln_v3.2.0_iOS.ipa'),
        asset('lightkiln_v3.2.0_macOS.dmg'),
      ];
      expect(pick(InstallKind.appImage, from: later), 'lightkiln_v3.2.0_Linux_AppImage.AppImage');
      expect(pick(InstallKind.deb, from: later), 'lightkiln_3.2.0_Linux_amd64.deb');
      expect(pick(InstallKind.tarGz, from: later), 'lightkiln_v3.2.0_Linux_Portable.tar.gz');
      expect(pick(InstallKind.windows, from: later), 'lightkiln_v3.2.0_Windows_Setup.exe');
      expect(pick(InstallKind.macos, from: later), 'lightkiln_v3.2.0_macOS.dmg');
      expect(pick(InstallKind.ios, from: later), 'lightkiln_v3.2.0_iOS.ipa');
    });

    test('only packages for other architectures: counts as none', () {
      expect(pick(InstallKind.appImage, from: [asset('lightkiln_v3.2.0_Linux_AppImage-aarch64.AppImage')]), isNull);
      expect(pick(InstallKind.deb, from: [asset('lightkiln_3.2.0_Linux_arm64.deb')]), isNull);
      expect(pick(InstallKind.tarGz, from: [asset('lensfun-db.tar.gz')]), isNull);
    });

    test('nothing but iOS takes the file for iOS', () {
      for (final kind in InstallKind.values) {
        expect(pick(kind, from: [asset('lightkiln_v3.0.0_iOS.ipa')]), kind == InstallKind.ios ? isNotNull : isNull);
      }
      expect(pick(InstallKind.ios, from: [for (final a in release) if (!a.name.endsWith('.ipa')) a]), isNull);
    });

    test('what the release does not have is not replaced by another', () {
      expect(pick(InstallKind.windows, from: [release[6]]), isNull);
      expect(pick(InstallKind.appImage, from: [release[0], release[5]]), isNull);
      expect(pick(InstallKind.android, abi: 'x86_64', from: [release[1]]), isNull);
    });
  });

  test('every kind of installation finds its file among the names that the release workflow checks', () {
    final workflow = File('.github/workflows/build_release.yml').readAsStringSync().replaceAll('\r\n', '\n');
    final steps = RegExp(r'- name: [^\n]*Check the Files\n(.*?)\n\s*- name:', dotAll: true);
    final step = steps.firstMatch(workflow)?.group(1);
    expect(step, isNotNull, reason: 'the step of draft-release that checks the file names');
    final names = [
      for (final m in RegExp(r'"(lightkiln_\$\{TAG[^"]+)"').allMatches(step!))
        m[1]!.replaceAll(r'${TAG#v}', '3.0.1').replaceAll(r'${TAG}', 'v3.0.1'),
    ];
    expect(names, hasLength(10));
    String? pick(InstallKind kind, [String? abi]) => pickAsset([for (final n in names) asset(n)], kind, abi: abi)?.name;
    expect(pick(InstallKind.windows), 'lightkiln_v3.0.1_Windows_Setup.exe');
    expect(pick(InstallKind.macos), 'lightkiln_v3.0.1_macOS.dmg');
    expect(pick(InstallKind.ios), 'lightkiln_v3.0.1_iOS.ipa');
    expect(pick(InstallKind.appImage), 'lightkiln_v3.0.1_Linux_AppImage.AppImage');
    expect(pick(InstallKind.deb), 'lightkiln_3.0.1_Linux_amd64.deb');
    expect(pick(InstallKind.tarGz), 'lightkiln_v3.0.1_Linux_Portable.tar.gz');
    expect(pick(InstallKind.android, 'arm64-v8a'), 'lightkiln_v3.0.1_Android_arm64-v8a.apk');
    expect(pick(InstallKind.android, 'armeabi-v7a'), 'lightkiln_v3.0.1_Android_armeabi-v7a.apk');
    expect(pick(InstallKind.android, 'x86_64'), 'lightkiln_v3.0.1_Android_universal.apk');
  });

  group('reading a release', () {
    final digest = 'ab' * 32;
    Map<String, dynamic> json({List<Object?>? assets, String tag = 'v3.0.1'}) => {
      'tag_name': tag,
      'html_url': 'https://github.com/yusuaois/lightkiln/releases/tag/$tag',
      'body': '## 修复\n* 一处\n\n---\n下载说明',
      'assets': assets,
    };
    Map<String, Object?> file(String name, {String? digest, String scheme = 'https'}) => {
      'name': name,
      'browser_download_url': '$scheme://github.com/$name',
      'size': 7,
      'digest': digest,
    };

    test('version, notes, files', () {
      final info = UpdateService.parseRelease(
        json(assets: [file('a_Windows_Setup.exe', digest: 'sha256:$digest')]),
        current: '3.0.0',
      )!;
      expect(info.latestVersion, '3.0.1');
      expect(info.hasUpdate, isTrue);
      expect(info.body, '## 修复\n* 一处');
      expect(info.assets.single.size, 7);
      expect(info.assets.single.sha256, digest);
    });

    test('no checksum, another algorithm, or a malformed one: all count as none', () {
      final info = UpdateService.parseRelease(
        json(
          assets: [
            file('a'),
            file('b', digest: 'sha512:$digest'),
            file('c', digest: 'sha256:${digest.substring(1)}'),
            file('d', digest: 'sha256:${digest.toUpperCase()}'),
          ],
        ),
        current: '3.0.0',
      )!;
      expect([for (final a in info.assets) a.sha256], everyElement(isNull));
      expect(info.assets, hasLength(4));
    });

    test('files that are not https or have a path in their name are refused', () {
      final info = UpdateService.parseRelease(
        json(
          assets: [
            file('a', scheme: 'http'),
            file('../a'),
            file(r'..\a'),
            file('.a'),
            file(''),
          ],
        ),
        current: '3.0.0',
      )!;
      expect(info.assets, isEmpty);
    });

    test('some fields have another form: the new version is still reported, and readable files are still read', () {
      final info = UpdateService.parseRelease({
        'tag_name': 'v3.0.1',
        'html_url': 7,
        'body': ['x'],
        'assets': [
          'x',
          {'name': 3, 'browser_download_url': null},
          {...file('a_Windows_Setup.exe', digest: 'sha256:$digest'), 'size': '7'},
          file('b_Windows_Setup.exe', digest: 'sha256:$digest'),
        ],
      }, current: '3.0.0')!;
      expect(info.hasUpdate, isTrue);
      expect(info.body, '');
      expect([for (final a in info.assets) (a.name, a.size)], [('a_Windows_Setup.exe', 0), ('b_Windows_Setup.exe', 7)]);

      expect(UpdateService.parseRelease({'tag_name': 'v3.0.1', 'assets': 'x'}, current: '3.0.0')!.assets, isEmpty);
      expect(UpdateService.parseRelease({'tag_name': 301}, current: '3.0.0'), isNull);
    });

    test('a release page address that looks wrong is replaced by the page of all releases', () {
      const all = 'https://github.com/yusuaois/lightkiln/releases';
      const pages = [null, 7, '', 'x', 'http://github.com/yusuaois/lightkiln/releases/tag/v3.0.1', 'file:///C:/a.exe'];
      for (final page in pages) {
        final info = UpdateService.parseRelease({...json(), 'html_url': page}, current: '3.0.0')!;
        expect(info.releaseUrl, all, reason: '$page');
      }
      expect(UpdateService.parseRelease(json(), current: '3.0.0')!.releaseUrl, '$all/tag/v3.0.1');
    });

    test('version number', () {
      expect(UpdateService.parseRelease(json(tag: ''), current: '3.0.0'), isNull);
      expect(UpdateService.parseRelease(json(tag: '3.0.0'), current: '3.0.0')!.hasUpdate, isFalse);
      expect(UpdateService.isNewer('3.0.0', '2.10.1'), isTrue);
      expect(UpdateService.isNewer('3.0.10', '3.0.9'), isTrue);
      expect(UpdateService.isNewer('3.0.0', '3.0.0+97'), isFalse);
      expect(UpdateService.isNewer('2.10.1', '3.0.0'), isFalse);
      expect(UpdateService.isNewer('3.1.0', '3.1.0-beta.1+98'), isTrue);
      expect(UpdateService.isNewer('3.1.0-beta.1', '3.1.0'), isFalse);
      expect(UpdateService.isNewer('3.1.0', '3.1.0'), isFalse);
      expect(UpdateService.isNewer('3.0.9', '3.1.0-beta.1'), isFalse);
    });
  });

  test('Windows proxy settings', () {
    final api = Uri.parse('https://api.github.com/x');
    expect(proxyFor(api, '127.0.0.1:7890', ''), 'PROXY 127.0.0.1:7890');
    expect(proxyFor(api, 'http://127.0.0.1:7890', ''), 'PROXY 127.0.0.1:7890');
    expect(proxyFor(api, 'http=a:1;https=b:2', ''), 'PROXY b:2');
    expect(proxyFor(api, 'http=a:1;socks=c:3', ''), 'DIRECT');
    expect(proxyFor(api, 'a:1', '*.github.com;<local>'), 'DIRECT');
    expect(proxyFor(api, 'a:1', 'github.com;192.168.*'), 'PROXY a:1');
    expect(proxyFor(Uri.parse('http://nas/x'), 'a:1', '<local>'), 'DIRECT');
    expect(proxyFor(Uri.parse('http://192.168.1.2/x'), 'a:1', '192.168.*'), 'DIRECT');
  });
}
