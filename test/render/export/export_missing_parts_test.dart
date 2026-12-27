// Exports with missing parts: when saved edits cannot be read or a LUT is missing, the job fails
// with an explanation instead of writing a photo without those edits. Missing selection data does
// not stop the export and is reported afterwards.

import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/models/export_config.dart';
import 'package:lightkiln/core/models/export_errors.dart';
import 'package:lightkiln/core/models/export_job.dart';
import 'package:lightkiln/core/models/watermark_config.dart';
import 'package:lightkiln/persistence/codec_v2/sidecar_v2_io.dart';
import 'package:lightkiln/render/export/exporter.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_graph.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/services/app/user_error.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/services/lut/lut_library.dart';
import 'package:lightkiln/services/notifications/export_notification_service.dart';
import 'package:lightkiln/state/providers.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/fake_permissions.dart';
import '../../helpers/render_helpers.dart';
import '../../helpers/test_lut.dart';
import '../../helpers/translations.dart';

const _grid = SourceInfo(24, 16);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ShaderRegistry shaders;
  late Directory dir, out;
  late FakePermissions permissions;

  setUpAll(() async {
    loadTranslations('zh-CN');
    shaders = await loadShaderRegistry();
  });

  setUp(() {
    permissions = FakePermissions()..status[Permission.notification] = PermissionStatus.granted;
    dir = Directory.systemTemp.createTempSync('lightkiln_export_missing_');
    out = Directory(p.join(dir.path, 'out'))..createSync();
    addTearDown(() => dir.deleteSync(recursive: true));
  });

  String photo(String name) => (File(p.join(dir.path, name))
        ..writeAsBytesSync(img.encodeJpg(img.Image(width: 24, height: 16)..clear(img.ColorRgb8(90, 120, 60)))))
      .path;
  List<String> written() => [for (final e in out.listSync()) p.basename(e.path)]..sort();

  group('unreadable edits', () {
    late ProviderContainer c;
    late String good, broken;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      SourceProbe.debugClear();
      SourceProbe.debugOverride = (_) async => _grid;
      ExportNotificationService.debugShow = (_, _) {};
      c = ProviderContainer(
        overrides: [
          shaderRegistryProvider.overrideWith((ref) async => shaders),
          activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
        ],
      );
      c.listen(documentProvider, (_, _) {});
      await c.read(shaderRegistryProvider.future);
      addTearDown(() async {
        await c.read(sidecarSyncProvider.notifier).settle();
        c.dispose();
        SourceProbe.debugOverride = null;
        ExportNotificationService.debugShow = null;
      });
      good = photo('good.jpg');
      broken = photo('broken.jpg');
      File(SidecarV2Io.sidecarPath(broken)).writeAsStringSync('{"version": 1, "params": {"expo');
      await c.read(shotsNotifierProvider.notifier).addFiles([good, broken]);
    });

    void select(Iterable<String> paths) {
      final selection = c.read(exportSelectionNotifierProvider.notifier);
      // Leave multi-select first when it is on, which clears the previous selection.
      if (c.read(exportSelectionNotifierProvider).multiSelectMode) selection.toggleMode();
      selection.toggleMode();
      selection.selectAll(paths);
    }

    var batch = 0;
    Future<Map<String, ExportJob>> run({WatermarkConfig? watermark, bool writeExif = false}) async {
      final config = ExportConfig(
        format: ExportFormat.jpeg,
        jpegQuality: 90,
        filenameTemplate: '{name}',
        outputDir: out.path,
        writeExif: writeExif,
        watermark: watermark,
      );
      c.read(exportQueueProvider.notifier).enqueue(ExportTask.toJobs(c.read(exportTasksProvider), config, batchId: ++batch));
      while (c.read(exportQueueProvider).any((j) => !j.isFinished)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      return {for (final j in c.read(exportQueueProvider)) j.displayName: j};
    }

    test('multi-select: this job fails with an explanation and no output file, the others succeed', () async {
      select([good, broken]);
      final jobs = await run();
      expect(jobs['good.jpg']!.status, ExportJobStatus.done);
      expect(jobs['broken.jpg']!.status, ExportJobStatus.failed);
      expect(jobs['broken.jpg']!.error, '无法读取此照片已保存的编辑，未导出');
      expect(jobs['broken.jpg']!.editsUnread, isTrue, reason: 'the mark survives several state changes');
      expect(written(), ['good.jpg']);
    });

    test('multi-select, with edits changed in memory: exports the ones in memory', () async {
      c.read(selectShotProvider)(c.read(shotsNotifierProvider.notifier).shotByPath(broken)!);
      c.read(documentProvider.notifier).apply((d) => d.copyWith(develop: d.develop.copyWith(exposure: 0.5)));
      select([good, broken]);
      final jobs = await run();
      expect(jobs['broken.jpg']!.status, ExportJobStatus.done);
      expect(jobs['broken.jpg']!.document!.develop.exposure, 0.5);
      expect(written(), ['broken.jpg', 'good.jpg']);
    });

    test('reports once per batch: one notice for the successes, one for the failures, counting only this batch', () async {
      final shown = <(String, String)>[];
      ExportNotificationService.debugShow = (title, body) => shown.add((title, body));
      final failures = <int>[];
      final heard = EditNotices.stream.listen((n) => failures.add(n.kind == EditNoticeKind.exportFailed ? n.count : -1));
      addTearDown(heard.cancel);

      select([good]);
      await run();
      expect(shown, [('导出完成', 'good.jpg')]);
      expect(failures, isEmpty);

      shown.clear();
      select([broken]);
      await run();
      expect(shown, [('导出失败', 'broken.jpg')]);
      expect(failures, [1]);

      shown.clear();
      final more = [photo('a.jpg'), photo('b.jpg'), photo('c.jpg'), photo('d.jpg')];
      for (final path in more.take(2)) {
        File(SidecarV2Io.sidecarPath(path)).writeAsStringSync('{"version": 1, "params": {"expo');
      }
      await c.read(shotsNotifierProvider.notifier).addFiles(more);
      for (final workers in [1, 3]) {
        SharedPreferences.setMockInitialValues({'export_concurrency': workers});
        shown.clear();
        failures.clear();
        select(more);
        await run();
        expect(shown, [('批量导出完成', '已导出 2 张'), ('导出失败', '2 张照片未能导出')], reason: '$workers at a time');
        expect(failures, [2]);
      }
    });

    test('while the user is in the app: no notification, the message comes in the app', () async {
      final binding = TestWidgetsFlutterBinding.instance;
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      addTearDown(binding.resetInternalState);
      final shown = <String>[], notices = <(EditNoticeKind, int, String?)>[];
      ExportNotificationService.debugShow = (title, _) => shown.add(title);
      final heard = EditNotices.stream.listen((n) => notices.add((n.kind, n.count, n.name)));
      addTearDown(heard.cancel);
      final more = [photo('a.jpg'), photo('b.jpg')];
      await c.read(shotsNotifierProvider.notifier).addFiles(more);

      for (final (photos, notice) in [
        ([good], (EditNoticeKind.exportDone, 1, 'good.jpg')),
        (more, (EditNoticeKind.exportDone, 2, null)),
        ([good, broken], (EditNoticeKind.exportFailed, 1, 'broken.jpg')),
      ]) {
        notices.clear();
        select(photos);
        await run();
        expect(notices, [notice]);
      }
      expect(shown, isEmpty);

      // The window is visible but another one has the focus.
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      notices.clear();
      select([good]);
      await run();
      expect(shown, ['导出完成']);
      expect(notices, isEmpty);
    });

    test('without notifications: the message in the app waits until the app is in front again', () async {
      final binding = TestWidgetsFlutterBinding.instance;
      addTearDown(binding.resetInternalState);
      permissions.status.clear();
      final shown = <String>[], notices = <(EditNoticeKind, int, String?)>[];
      ExportNotificationService.debugShow = (title, _) => shown.add(title);
      final heard = EditNotices.stream.listen((n) => notices.add((n.kind, n.count, n.name)));
      addTearDown(heard.cancel);

      for (final (photos, notice) in [
        ([good], (EditNoticeKind.exportDone, 1, 'good.jpg')),
        ([broken], (EditNoticeKind.exportFailed, 1, 'broken.jpg')),
      ]) {
        // As while Android asks for the permission.
        binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        select(photos);
        await run();
        await pumpEventQueue();
        expect(notices, isEmpty);
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await pumpEventQueue();
        expect(notices, [notice]);
        notices.clear();
      }
      expect(shown, isEmpty);
    });

    test('two batches queued together report separately', () async {
      final shown = <(String, String)>[];
      ExportNotificationService.debugShow = (title, body) => shown.add((title, body));
      select([good]);
      final first = run();
      select([broken]);
      await Future.wait([first, run()]);
      expect(shown, [('导出完成', 'good.jpg'), ('导出失败', 'broken.jpg')]);
    });

    test('jobs cleared from the list while the batch is running still count in the final report', () async {
      final shown = <(String, String)>[];
      ExportNotificationService.debugShow = (title, body) => shown.add((title, body));
      final failures = <int>[];
      final heard = EditNotices.stream.listen((n) => failures.add(n.count));
      addTearDown(heard.cancel);
      final more = [photo('a.jpg'), photo('b.jpg')];
      await c.read(shotsNotifierProvider.notifier).addFiles(more);
      final queue = c.read(exportQueueProvider.notifier);
      final sub = c.listen(exportQueueProvider, (_, jobs) {
        if (jobs.length > 1 && jobs.first.isFinished) scheduleMicrotask(queue.clearFinished);
      });
      addTearDown(sub.close);
      select([broken, ...more]);
      expect((await run()).keys, ['b.jpg']);
      expect(shown, [('批量导出完成', '已导出 2 张'), ('导出失败', 'broken.jpg')]);
      expect(failures, [1]);
    });

    for (final (at, state) in [(ExportJobStatus.queued, 'queued'), (ExportJobStatus.running, 'running')]) {
      test('cancelling the last job while it is $state still reports the earlier successes', () async {
        final shown = <(String, String)>[];
        ExportNotificationService.debugShow = (title, body) => shown.add((title, body));
        final more = [photo('a.jpg'), photo('b.jpg')];
        await c.read(shotsNotifierProvider.notifier).addFiles(more);
        final queue = c.read(exportQueueProvider.notifier);
        final sub = c.listen(exportQueueProvider, (_, jobs) {
          if (jobs.first.isFinished && jobs.last.status == at) queue.cancel(jobs.last.id);
        });
        addTearDown(sub.close);
        select(more);
        final jobs = await run();
        expect(jobs['b.jpg']!.status, ExportJobStatus.cancelled);
        expect(shown, [('导出完成', 'a.jpg')]);
      });
    }

    group('watermark border', () {
      const on = WatermarkConfig(enabled: true, backgroundType: BackgroundType.solidColor, showExif: false, imageScale: 1);
      img.Image output(String name) => img.decodeJpg(File(p.join(out.path, name)).readAsBytesSync())!;

      test('uses the setting at the time of queueing, whatever is switched on or off later', () async {
        c.read(watermarkConfigProvider.notifier).set(on);
        select([good]);
        await run();
        expect((output('good.jpg').width, output('good.jpg').height), (24, 16));
        c.read(watermarkConfigProvider.notifier).set(const WatermarkConfig());
        select([good]);
        await run(watermark: on);
        expect(written(), ['good.jpg', 'good_1.jpg']);
        expect(output('good_1.jpg').width, greaterThan(24));
      });

      test('writes the shooting data with a frame too', () async {
        final path = p.join(dir.path, 'shot.jpg');
        final image = img.Image(width: 24, height: 16)..exif.imageIfd['Model'] = 'Z 6';
        File(path).writeAsBytesSync(img.encodeJpg(image));
        await c.read(shotsNotifierProvider.notifier).addFiles([path]);
        select([path]);
        await run(watermark: on, writeExif: true);
        expect(output('shot.jpg').width, greaterThan(24));
        expect(output('shot.jpg').exif.imageIfd.model, 'Z 6');
      });
    });

    /// A photo in a folder of its own whose sidecar raises the exposure by two stops.
    (String, Directory) brighter(String name) {
      final folder = Directory(p.join(dir.path, 'card'))..createSync();
      final path = p.join(folder.path, name);
      File(photo(name)).renameSync(path);
      File(SidecarV2Io.sidecarPath(path)).writeAsStringSync('{"version": 1, "params": {"exposure": 2.0}}');
      return (path, folder);
    }

    int red(String name) => img.decodeJpg(File(p.join(out.path, name)).readAsBytesSync())!.getPixel(4, 4).r.toInt();

    test('a drive that was missing at read time and is connected again: reads again, so photos with edits keep them and the others export normally', () async {
      final (edited, folder) = brighter('edited.jpg');
      final plain = p.join(folder.path, 'plain.jpg');
      File(photo('plain.jpg')).renameSync(plain);
      final autosave = c.read(sidecarEnabledProvider.notifier);
      await autosave.set(false);
      await c.read(shotsNotifierProvider.notifier).addFiles([edited, plain]);
      final away = folder.renameSync(p.join(dir.path, 'away'));
      await autosave.set(true);
      await c.read(sidecarSyncProvider.notifier).settle();
      expect(c.read(sidecarSyncProvider)[plain], isA<SidecarLoadFailed>());

      select([edited, plain]);
      expect((await run()).values.map((j) => j.status), everyElement(ExportJobStatus.failed), reason: 'the drive is not connected yet');
      away.renameSync(folder.path);
      await run();
      expect(written(), ['edited.jpg', 'plain.jpg']);
      expect(red('plain.jpg'), closeTo(90, 4));
      expect(red('edited.jpg'), greaterThan(140));
    });

    test('with auto-save on and this photo not read yet, the export reads the edits itself', () async {
      final (edited, _) = brighter('edited.jpg');
      final slow = photo('slow.jpg');
      File(SidecarV2Io.sidecarPath(slow)).writeAsStringSync('{"version": 1, "params": {}}');
      final autosave = c.read(sidecarEnabledProvider.notifier);
      await autosave.set(false);
      await c.read(shotsNotifierProvider.notifier).addFiles([slow, edited]);
      // The size of the selected photo is already known, and then nothing would wait for it.
      SourceProbe.debugClear();
      final hold = Completer<void>();
      SourceProbe.debugOverride = (path) async {
        if (path == slow) await hold.future;
        return _grid;
      };
      await autosave.set(true);
      await pumpEventQueue();
      expect(c.read(sidecarSyncProvider)[edited], isA<SidecarNotLoaded>());

      select([edited]);
      await run();
      expect(red('edited.jpg'), greaterThan(140));
      hold.complete();
    });

    test('exporting only the current photo writes what is on screen', () async {
      c.read(selectShotProvider)(c.read(shotsNotifierProvider.notifier).shotByPath(broken)!);
      await pumpEventQueue();
      expect((await run())['broken.jpg']!.status, ExportJobStatus.done);
    });
  });

  group('missing selection data', () {
    const snapId = NodeId('h_s');

    /// A local adjustment with a gradient and a component whose selection data is missing.
    LocalAdjustment local({
      bool on = true,
      double amount = 1,
      bool part = true,
      double opacity = 1,
      bool neutral = false,
      bool missing = true,
    }) => LocalAdjustment(
      id: const NodeId('l_s'),
      enabled: on,
      amount: amount,
      components: [
        const LinearGradientComponent(id: NodeId('c_g'), start: Vec2(0, 0), end: Vec2(24, 0)),
        UnknownComponent(
          RawJson({
            'id': 'c_s',
            'type': 'subject',
            'op': 'add',
            'enabled': part,
            'opacity': opacity,
          }, reason: missing ? UnknownComponent.missingAssetReason : 'unknown'),
        ),
      ],
      effect: ParamsEffect(LocalParamValues(neutral ? const {} : const {'exposure': 1})),
    );
    EditDocument doc(LocalAdjustment l) => EditDocument(source: _grid, locals: [l]);

    /// A document with that local adjustment in its snapshot. [used]: whether a history restore
    /// refers to it.
    EditDocument inSnapshot({required bool used}) => EditDocument(
      source: _grid,
      locals: [
        if (used)
          const LocalAdjustment(
            id: NodeId('l_h'),
            components: [LinearGradientComponent(id: NodeId('c_h'), start: Vec2(0, 0), end: Vec2(24, 0))],
            effect: HistoryRestoreEffect(snapId),
          ),
      ],
      snapshots: {snapId: HistorySnapshot(label: 's', at: DateTime.utc(2026), fromRevision: 1, locals: [local()])},
    );

    test('counts only what has an effect: the local adjustment is on, its amount is not 0 and it changes something, the component is on and its opacity is not 0; includes snapshots in use', () {
      expect(DocGraphBuilder.selectionDataMissing(const EditDocument(source: _grid)), isFalse);
      expect(DocGraphBuilder.selectionDataMissing(doc(local())), isTrue);
      expect(DocGraphBuilder.selectionDataMissing(doc(local(on: false))), isFalse);
      expect(DocGraphBuilder.selectionDataMissing(doc(local(amount: 0))), isFalse);
      expect(DocGraphBuilder.selectionDataMissing(doc(local(neutral: true))), isFalse);
      expect(DocGraphBuilder.selectionDataMissing(doc(local(part: false))), isFalse);
      expect(DocGraphBuilder.selectionDataMissing(doc(local(opacity: 0))), isFalse);
      expect(DocGraphBuilder.selectionDataMissing(doc(local(missing: false))), isFalse, reason: 'other unreadable components are a different kind');
      expect(DocGraphBuilder.selectionDataMissing(inSnapshot(used: true)), isTrue);
      expect(DocGraphBuilder.selectionDataMissing(inSnapshot(used: false)), isFalse);
    });

    group('export', () {
      late ProviderContainer c;
      late List<(String, String)> shown;
      late List<(EditNoticeKind, int, String?)> notices;

      setUp(() async {
        SharedPreferences.setMockInitialValues({});
        shown = [];
        notices = [];
        ExportNotificationService.debugShow = (title, body) => shown.add((title, body));
        final heard = EditNotices.stream.listen((n) => notices.add((n.kind, n.count, n.name)));
        c = ProviderContainer(overrides: [shaderRegistryProvider.overrideWith((ref) async => shaders)]);
        await c.read(shaderRegistryProvider.future);
        addTearDown(() async {
          await heard.cancel();
          c.dispose();
          ExportNotificationService.debugShow = null;
        });
      });

      var batch = 0;
      Future<Map<String, ExportJob>> run(Map<String, EditDocument?> docs) async {
        final config = ExportConfig(
          format: ExportFormat.jpeg,
          jpegQuality: 90,
          filenameTemplate: '{name}',
          outputDir: out.path,
          writeExif: false,
        );
        batch++;
        c.read(exportQueueProvider.notifier).enqueue([
          for (final (i, e) in docs.entries.indexed)
            ExportJob(
              id: '$batch-$i',
              inputPath: photo(e.key),
              displayName: e.key,
              document: e.value,
              config: config,
              seq: i,
            ),
        ]);
        while (c.read(exportQueueProvider).any((j) => !j.isFinished)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        return {for (final j in c.read(exportQueueProvider)) j.displayName: j};
      }

      test('one photo: exported as usual, then a second message with the file name', () async {
        final jobs = await run({'a.jpg': doc(local())});
        expect(jobs['a.jpg']!.status, ExportJobStatus.done);
        expect(jobs['a.jpg']!.selectionMissing, isTrue);
        expect(written(), ['a.jpg']);
        expect(shown, [('导出完成', 'a.jpg'), ('部分选区未导出', 'a.jpg：选区数据缺失')]);
        expect(notices, [(EditNoticeKind.exportSelectionMissing, 1, 'a.jpg')]);
      });

      test('a batch: gives the number, and the queue marks which ones; photos where it has no effect or nothing is missing do not count', () async {
        final jobs = await run({
          'a.jpg': doc(local()),
          'b.jpg': null,
          'c.jpg': inSnapshot(used: true),
          'd.jpg': doc(local(on: false)),
        });
        expect(jobs.values.map((j) => j.status), everyElement(ExportJobStatus.done));
        expect({for (final j in jobs.values) if (j.selectionMissing) j.displayName}, {'a.jpg', 'c.jpg'});
        expect(written(), ['a.jpg', 'b.jpg', 'c.jpg', 'd.jpg']);
        expect(shown, [('批量导出完成', '已导出 4 张'), ('部分选区未导出', '2 张照片的选区数据缺失')]);
        expect(notices, [(EditNoticeKind.exportSelectionMissing, 2, null)]);
      });

      test('nothing missing: no extra message', () async {
        await run({'a.jpg': doc(local(missing: false)), 'b.jpg': null});
        expect(shown, [('批量导出完成', '已导出 2 张')]);
        expect(notices, isEmpty);
      });
    });
  });

  group('LUT', () {
    const gone = 'lightkiln_test_gone';
    const snapId = NodeId('h_l');
    const missing = DevelopParams(lutNameA: gone);
    late TestLut lut;
    setUp(() async => lut = await TestLut.create());

    EditDocument inSnapshot() => EditDocument(
      source: _grid,
      locals: const [
        LocalAdjustment(
          id: NodeId('l_h'),
          components: [LinearGradientComponent(id: NodeId('c_h'), start: Vec2(0, 0), end: Vec2(24, 0))],
          effect: HistoryRestoreEffect(snapId),
        ),
      ],
      snapshots: {snapId: HistorySnapshot(label: 'l', at: DateTime.utc(2026), fromRevision: 1, develop: missing)},
    );

    Future<File> export(EditDocument doc) => Exporter.exportDocument(
      inputPath: photo('a.jpg'),
      outputDir: out.path,
      filenameTemplate: '{name}',
      seq: 0,
      format: ExportFormat.jpeg,
      shaders: shaders,
      document: doc,
    );

    for (final (where, doc) in [
      ('A', const EditDocument(source: _grid, develop: missing)),
      ('B', const EditDocument(source: _grid, develop: DevelopParams(lutNameB: gone))),
      ('in a snapshot', inSnapshot()),
    ]) {
      test('missing ($where): fails with the name of the LUT, writes nothing and releases all renders', () async {
        final live = DocRenderExecutor.debugLiveRuns;
        final error = await export(doc).then<Object?>((_) => null, onError: (Object e) => e);
        expect(error, isA<LutMissingException>().having((e) => e.name, 'name', gone));
        expect(userErrorText(error!), '找不到 LUT「$gone」，未导出。请重新导入该 LUT，或从此照片移除 LUT。');
        expect(written(), isEmpty);
        expect(DocRenderExecutor.debugLiveRuns, live);
      });
    }

    test('a missing LUT with strength 0 and a LUT that is found export normally', () async {
      await export(const EditDocument(source: _grid, develop: DevelopParams(lutNameA: gone, lutIntensityA: 0)));
      await export(EditDocument(source: _grid, develop: DevelopParams(lutNameA: lut.name)));
      expect(written(), ['a.jpg', 'a_1.jpg']);
    });

    test('preview and thumbnail ignore a missing LUT', () async {
      final image = await photoLikeSource(24, 16);
      addTearDown(image.dispose);
      final source = CanonicalSource(image, sourceOf(24, 16));
      for (final purpose in [DocPurpose.viewport, DocPurpose.thumbnail]) {
        final doc = EditDocument(source: sourceOf(24, 16), develop: missing);
        final result = await DocRenderExecutor(shaders).render(
          DocRenderRequest(
            document: doc,
            purpose: purpose,
            source: source,
            outputLod: purpose == DocPurpose.viewport ? 0 : null,
          ),
        );
        result.dispose();
      }
    });

    test('importing an unreadable .cube keeps it out of the library, good ones are imported', () async {
      final c = ProviderContainer();
      addTearDown(c.dispose);
      String cube(String name, List<String> lines) =>
          (File(p.join(dir.path, name))..writeAsStringSync(lines.join('\n'))).path;
      final before = await LutLibrary.listAll();
      final row = ['0 0 0'];
      final result = await c.read(lutLibraryNotifierProvider.notifier).importAll([
        cube('one_d.cube', ['LUT_1D_SIZE 2', '0 0 0', '1 1 1']),
        cube('cut.cube', ['LUT_3D_SIZE 2', '0 0 0', '1 1 1']),
        cube('good.cube', ['LUT_3D_SIZE 2', for (var i = 0; i < 8; i++) ...row]),
      ]);
      expect(([for (final e in result.imported) e.name].join(','), result.failed), ('good', 2));
      final after = await LutLibrary.listAll();
      expect({for (final e in after) e.name}.difference({for (final e in before) e.name}), {'good'});
      await LutLibrary.delete(result.imported.single);
    });
  });
}
