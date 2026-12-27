// 「重启并更新」和趁退出安装：先存编辑；有事没做完、编辑没存上时不装
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/models/export_config.dart';
import 'package:e4pix/core/models/export_job.dart';
import 'package:e4pix/render/export/exporter.dart';
import 'package:e4pix/services/app/update_service.dart';
import 'package:e4pix/services/export/sidecar_service.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/services/tether/tether_watcher.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/app/app_exit_guard.dart';
import 'package:e4pix/widgets/app/update_notice.dart';

const _grid = SourceInfo(800, 600);
const _asset = UpdateAsset(name: 'setup.exe', url: 'https://example.com/setup.exe', size: 1, sha256: '');
const _info = UpdateInfo(
  latestVersion: '3.0.1',
  tagName: 'v3.0.1',
  releaseUrl: '',
  body: '',
  assets: [_asset],
  hasUpdate: true,
);

class _Update extends UpdateNotifier {
  _Update(this.onInstall);

  /// 装的时候看一眼，返回要不要退出
  final bool Function(bool reopen) onInstall;

  @override
  UpdateState build() => const UpdateReady(_info, _asset, installsOnExit: true);

  @override
  Future<bool> install({required bool reopen, required String language}) async => onInstall(reopen);
}

class _Exports extends ExportQueueNotifier {
  @override
  List<ExportJob> build() => [];
  void fill(List<ExportJob> jobs) => state = jobs;
}

class _Tether extends TetherSessionNotifier {
  void begin(String path) => state = TetherSession(watcher: TetherWatcher(path), watchPath: path);
}

void main() {
  late ProviderContainer c;
  late Directory dir;
  late List<bool> installs;
  late int exits;
  late String photo;

  /// 装的那一刻磁盘上有没有编辑文件
  late bool? savedBefore;

  setUp(() {
    SharedPreferences.setMockInitialValues({'skip_exit_confirm': true});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('e4pix_update_flow_');
    photo = p.join(dir.path, 'a.jpg');
    installs = [];
    exits = 0;
    final quit = AppExitGuard.quit;
    AppExitGuard.quit = () async => exits++;
    addTearDown(() => AppExitGuard.quit = quit);
    savedBefore = null;
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
        exportQueueProvider.overrideWith(_Exports.new),
        tetherSessionNotifierProvider.overrideWith(_Tether.new),
        updateProvider.overrideWith(
          () => _Update((reopen) {
            savedBefore = File(SidecarService.sidecarPath(photo)).existsSync();
            installs.add(reopen);
            return true;
          }),
        ),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    addTearDown(() {
      SourceProbe.debugOverride = null;
      dir.deleteSync(recursive: true);
    });
  });

  Future<bool> until(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 300 && !done(); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 10));
    }
    return done();
  }

  /// 打开一张照片，改一下曝光（还没有写盘），放上那一块
  Future<void> open(WidgetTester tester) async {
    await tester.runAsync(() async {
      File(photo).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([photo]);
      await loadSettings(c);
    });
    c.read(selectShotProvider)(c.read(shotsNotifierProvider.notifier).shotByPath(photo)!);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(
          home: AppExitGuard(child: Scaffold(body: UpdateNotice())),
        ),
      ),
    );
    c.read(documentProvider.notifier).apply((d) => d.copyWith(develop: d.develop.copyWith(exposure: 0.6)));
    await tester.pump();
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    c.dispose();
  }

  testWidgets('重启并更新：编辑先写盘，再装，然后退出', (tester) async {
    await open(tester);
    await tester.tap(find.text('updateRestart'));
    expect(await until(tester, () => exits > 0), isTrue);
    expect(installs, [true]);
    expect(savedBefore, isTrue);
    expect(exits, 1);
    await close(tester);
  });

  testWidgets('编辑写不进去：不装、不退出，说出来', (tester) async {
    await open(tester);
    Directory(SidecarService.sidecarPath(photo)).createSync();
    await tester.tap(find.text('updateRestart'));
    expect(await until(tester, () => find.text('updateUnsaved').evaluate().isNotEmpty), isTrue);
    // 写得慢时盖住界面的提示已经出来了：收起要几帧
    expect(await until(tester, () => find.text('updateInstalling').evaluate().isEmpty), isTrue);
    expect(installs, isEmpty);
    expect(exits, 0);

    // 平时退出时选了「仍然退出」：也不趁这时装
    AppExitResponse? response;
    tester.binding.handleRequestAppExit().then((r) => response = r);
    expect(await until(tester, () => find.text('exitAnyway').evaluate().isNotEmpty), isTrue);
    await tester.tap(find.text('exitAnyway'));
    expect(await until(tester, () => response != null), isTrue);
    expect(response, AppExitResponse.exit);
    expect(installs, isEmpty);
    await close(tester);
  });

  testWidgets('正在导出、正在联机：不装，说是哪一样', (tester) async {
    await open(tester);
    (c.read(exportQueueProvider.notifier) as _Exports).fill([
      ExportJob(
        id: '1',
        inputPath: photo,
        displayName: 'a',
        document: null,
        config: ExportConfig(
          format: ExportFormat.png,
          jpegQuality: 90,
          filenameTemplate: '{name}',
          outputDir: dir.path,
          writeExif: false,
        ),
        seq: 1,
      ),
    ]);
    await tester.tap(find.text('updateRestart'));
    await tester.pump();
    expect(find.text('updateBusyExport'), findsOneWidget);
    (c.read(exportQueueProvider.notifier) as _Exports).fill([]);

    (c.read(tetherSessionNotifierProvider.notifier) as _Tether).begin(dir.path);
    await tester.tap(find.text('updateRestart'));
    // 前一条提示收起来以后才出下一条
    for (var i = 0; i < 7; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(find.text('updateBusyTether'), findsOneWidget);
    expect(installs, isEmpty);
    expect(exits, 0);
    await close(tester);
  });

  testWidgets('正常退出：写完盘趁这时装上，不重新打开', (tester) async {
    await open(tester);
    AppExitResponse? response;
    tester.binding.handleRequestAppExit().then((r) => response = r);
    expect(await until(tester, () => response != null), isTrue);
    expect(response, AppExitResponse.exit);
    expect(installs, [false]);
    expect(savedBefore, isTrue);
    expect(exits, 0);
    await close(tester);
  });
}
