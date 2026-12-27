// "Restart and update" and installing at exit: edits are saved first, and nothing is installed
// while something is unfinished or edits are not saved.
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/models/export_config.dart';
import 'package:lightkiln/core/models/export_job.dart';
import 'package:lightkiln/render/export/exporter.dart';
import 'package:lightkiln/services/app/update_service.dart';
import 'package:lightkiln/services/export/sidecar_service.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/services/tether/tether_watcher.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/app/app_exit_guard.dart';
import 'package:lightkiln/widgets/app/update_notice.dart';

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

  /// Takes a look during the installation and returns whether to exit.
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

  /// Whether the edit file was on disk at the moment of the installation.
  late bool? savedBefore;

  setUp(() {
    SharedPreferences.setMockInitialValues({'skip_exit_confirm': true});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('lightkiln_update_flow_');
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

  /// Opens a photo, changes the exposure without writing it yet, and adds the panel.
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

  testWidgets('restart and update: writes the edits first, then installs, then exits', (tester) async {
    await open(tester);
    await tester.tap(find.text('updateRestart'));
    expect(await until(tester, () => exits > 0), isTrue);
    expect(installs, [true]);
    expect(savedBefore, isTrue);
    expect(exits, 1);
    await close(tester);
  });

  testWidgets('edits cannot be written: neither installs nor exits, and says so', (tester) async {
    await open(tester);
    Directory(SidecarService.sidecarPath(photo)).createSync();
    await tester.tap(find.text('updateRestart'));
    expect(await until(tester, () => find.text('updateUnsaved').evaluate().isNotEmpty), isTrue);
    // With a slow write the notice that covers the app is already shown, and takes a few frames to
    // go away.
    expect(await until(tester, () => find.text('updateInstalling').evaluate().isEmpty), isTrue);
    expect(installs, isEmpty);
    expect(exits, 0);

    // "Exit anyway" at a normal exit: it does not install then either.
    AppExitResponse? response;
    tester.binding.handleRequestAppExit().then((r) => response = r);
    expect(await until(tester, () => find.text('exitAnyway').evaluate().isNotEmpty), isTrue);
    await tester.tap(find.text('exitAnyway'));
    expect(await until(tester, () => response != null), isTrue);
    expect(response, AppExitResponse.exit);
    expect(installs, isEmpty);
    await close(tester);
  });

  testWidgets('exporting or tethering: does not install, and says which', (tester) async {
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
    // The next notice appears only after the previous one is gone.
    for (var i = 0; i < 7; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(find.text('updateBusyTether'), findsOneWidget);
    expect(installs, isEmpty);
    expect(exits, 0);
    await close(tester);
  });

  testWidgets('normal exit: installs after writing to disk, without opening again', (tester) async {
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
