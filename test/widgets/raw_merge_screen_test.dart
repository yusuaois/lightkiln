// Merging selected RAW files to HDR: asks for the format, merges a DNG and adds it to the list.
// When it cannot be done, it gives the reason and leaves no file. A mixed selection, or one with
// only ordinary images, uses the exposure fusion.
import 'dart:async';
import 'dart:io';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/native/raw_bridge.dart';
import 'package:e4pix/native/raw_merge.dart';
import 'package:e4pix/persistence/codec_v2/sidecar_v2_io.dart';
import 'package:e4pix/render/source_pixels.dart';
import 'package:e4pix/services/hdr/raw_merge_auto.dart';
import 'package:e4pix/services/hdr/raw_merge_job.dart';
import 'package:e4pix/services/image/image_loader.dart';
import 'package:e4pix/services/image/raw_full_decode.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

import '../helpers/develop_harness.dart';
import '../helpers/fake_raw_merge.dart';
import '../helpers/hdr_scenes.dart';

const _w = 160, _h = 120;

/// A dark scene whose midtones need brightening, so that the auto settings have something to
/// compute.
final _dark = List.filled(194, 0)..[80] = 1000;

void main() {
  late DevelopHarness h;
  late FakeRawMergeNative native;
  late Directory temp;
  int? memory;
  var aligned = true;

  /// Lays out the develop screen and adds the files [names] to the folder of the photo. The RAW
  /// files are empty shells, and the PNG files are two exposures of the same scene.
  Future<List<String>> pump(
    WidgetTester tester,
    List<String> names, {
    Size size = const Size(1400, 900),
    Map<String, Object> prefs = const {},
  }) async {
    native = FakeRawMergeNative();
    final dir = temp = Directory.systemTemp.createTempSync('e4pix_raw_merge_');
    addTearDown(() => dir.deleteSync(recursive: true));
    memory = null;
    aligned = true;
    h = await DevelopHarness.pump(
      tester,
      size: size,
      prefs: prefs,
      overrides: [
        rawMergeJobProvider.overrideWithValue(
          (paths, {required deghost}) => RawMergeJob(
            paths,
            deghost: deghost,
            native: native,
            align: (levels, _, _, _) async => [
              for (final (i, _) in levels.indexed) i == 0 || aligned ? const [1, 0, 0, 0, 1, 0, 0, 0, 1] : null,
            ],
            availableMemory: () => memory,
            tempDir: () async => dir,
            threads: 2,
          ),
        ),
      ],
    );
    final paths = [for (final name in names) p.join(p.dirname(h.a), name)];
    await tester.runAsync(() async {
      for (final (i, path) in paths.indexed) {
        final image = img.Image.fromBytes(
          width: _w,
          height: _h,
          bytes: tinted(texture(_w, _h, gain: i == 0 ? 1 : 0.45)).buffer,
          numChannels: 4,
        );
        File(path).writeAsBytesSync(p.extension(path) == '.png' ? img.encodePng(image) : [0, 1, 2, 3]);
      }
      await h.c.read(shotsNotifierProvider.notifier).addFiles(paths);
    });
    return paths;
  }

  /// Selects [paths] and taps the merge button.
  Future<void> choose(WidgetTester tester, List<String> paths) async {
    final selection = h.c.read(exportSelectionNotifierProvider.notifier);
    if (!h.c.read(exportSelectionNotifierProvider).multiSelectMode) selection.toggleMode();
    selection.selectAll(paths);
    await h.settle();
    await tester.tap(find.byIcon(Icons.hdr_on));
    await h.settle();
  }

  Future<void> tap(WidgetTester tester, String text) async {
    await tester.tap(find.text(text));
    await tester.pump();
  }

  bool shown(String text) => find.textContaining(text).evaluate().isNotEmpty;

  /// Waits for the message [notice], one sentence per line, and then until it closes.
  Future<void> notice(WidgetTester tester, String notice) async {
    await h.until(() => find.widgetWithText(SnackBar, notice).evaluate().isNotEmpty);
    await h.settle();
    expect(find.byType(AlertDialog), findsNothing);
    await tester.pump(const Duration(seconds: 5));
    await h.settle();
  }

  Set<String> listed() => {for (final s in h.c.read(shotsNotifierProvider)) p.basename(s.path)};
  Set<String> files() => {for (final e in Directory(p.dirname(h.a)).listSync()) p.basename(e.path)};
  int tempFiles() => temp.listSync(recursive: true).whereType<File>().length;

  for (final size in [const Size(1400, 900), const Size(400, 860)]) {
    testWidgets('${size.width.round()} 宽：全是 RAW，问完合成，加进列表并打开', (tester) async {
      final paths = await pump(tester, ['x.NEF', 'y.NEF', 'z.NEF'], size: size);
      final before = files();
      await choose(tester, paths);
      expect(find.byType(BottomSheet), size.width < 600 ? findsOneWidget : findsNothing);
      expect(find.text('hdrMerge  ·  3'), findsOneWidget);
      expect(native.log, isEmpty);
      await tap(tester, 'qualityHigh');
      await tap(tester, 'rawMergeStart');
      await notice(tester, 'hdrMergeComplete');
      expect(native.log.last, 'free 3');
      expect(native.log, contains('run x_HDR.part.dng deghost ${RawMergeDeghost.high.index}'));
      await h.until(() => h.c.read(activeShotPathProvider) == p.join(p.dirname(h.a), 'x_HDR.dng'));
      expect(listed(), {'a.jpg', 'b.jpg', 'x.NEF', 'y.NEF', 'z.NEF', 'x_HDR.dng'});
      expect(files(), {...before, 'x_HDR.dng'});
      // A finished merge leaves multi-select: the new photo is shown, and export and sync must no
      // longer apply to the photos selected before.
      expect(h.c.read(exportSelectionNotifierProvider).multiSelectMode, isFalse);
      expect(h.c.read(exportSelectionNotifierProvider).selectedPaths, isEmpty);
      expect(tempFiles(), 0);
      await h.finish();
    });
  }

  testWidgets('在选项里取消：什么都没有开始', (tester) async {
    final paths = await pump(tester, ['x.NEF', 'y.NEF']);
    final before = files();
    await choose(tester, paths);
    await tap(tester, 'cancel');
    await h.settle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byType(SnackBar), findsNothing);
    expect(native.log, isEmpty);
    expect(files(), before);
    await h.finish();
  });

  testWidgets('合到一半取消：不留文件，也不出提示', (tester) async {
    final paths = await pump(tester, ['x.NEF', 'y.NEF']);
    final before = files();
    native.held['run x_HDR.part.dng deghost ${RawMergeDeghost.medium.index}'] = Completer();
    await choose(tester, paths);
    await tap(tester, 'rawMergeStart');
    await h.until(() => native.log.any((s) => s.startsWith('run')));
    await tester.pump();
    expect(find.text('hdrMergeFusing'), findsOneWidget);
    await tap(tester, 'cancel');
    await h.until(() => native.log.last == 'free 2' && tempFiles() == 0);
    await h.settle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byType(SnackBar), findsNothing);
    expect(files(), before);
    expect(listed(), {'a.jpg', 'b.jpg', 'x.NEF', 'y.NEF'});
    // Not merged: the same photos are still selected.
    final selection = h.c.read(exportSelectionNotifierProvider);
    expect(selection.multiSelectMode, isTrue);
    expect(selection.selectedPaths, paths.toSet());
    await h.finish();
  });

  testWidgets('曝光都一样、没能对齐：先问，不继续就什么都不留，继续就合', (tester) async {
    final paths = await pump(tester, ['x.NEF', 'y.NEF']);
    final before = files();
    for (final (question, answer) in [
      ('hdrMergeSameExposure', 'cancel'),
      ('hdrMergeUnaligned', 'cancel'),
      ('hdrMergeSameExposure', 'hdrMergeAnyway'),
      ('hdrMergeUnaligned', 'hdrMergeAnyway'),
    ]) {
      aligned = question != 'hdrMergeUnaligned';
      for (final (i, name) in ['x.NEF', 'y.NEF'].indexed) {
        native.infos[name] = FakeRawMergeNative.info(iso: 100, aperture: 8, shutter: aligned ? 0.01 : 0.01 * (i + 1));
      }
      await choose(tester, paths);
      await tap(tester, 'rawMergeStart');
      await h.until(() => shown(question));
      await h.settle();
      expect(files(), before);
      await tap(tester, answer);
      if (answer == 'cancel') {
        await h.settle();
        expect(find.byType(AlertDialog), findsNothing);
        expect(find.byType(SnackBar), findsNothing);
        expect(files(), before);
      } else {
        await notice(tester, 'hdrMergeComplete');
        final made = files().difference(before);
        expect(made, hasLength(1));
        await h.until(() => listed().containsAll(made));
        before.addAll(made);
      }
    }
    await h.finish();
  });

  testWidgets('做不了的：各说各的原因，列表和文件夹不变', (tester) async {
    final paths = await pump(tester, ['x.NEF', 'y.NEF']);
    final before = files();
    // On Windows the message names the drive.
    final diskFull = Platform.isWindows ? 'rawMergeDriveFull' : 'rawMergeDiskFull';
    for (final (notices, arrange) in <(String, void Function())>[
      ('rawMergeMismatch', () => native.infos['y.NEF'] = FakeRawMergeNative.info(model: 'Y')),
      ('rawMergeMismatch', () => native.infos['y.NEF'] = FakeRawMergeNative.info(width: 3000)),
      (
        'rawMergeUnsupported',
        () => native.fails['probe y.NEF'] = const RawMergeUnsupportedException(RawMergeKind.layered, ''),
      ),
      (
        'rawMergeAlreadyHdr',
        () => native.fails['probe y.NEF'] = const RawMergeUnsupportedException(RawMergeKind.float, ''),
      ),
      ('hdrNotEnoughMemory', () => memory = 1 << 20),
      (diskFull, () => native.freeTemp = 1 << 20),
      (diskFull, () => native.freeOutput = 1 << 20),
      ('hdrMergeDecodeFailed', () => native.fails['probe x.NEF'] = RawDecodeException(-1, 'missing')),
      ('hdrMergeDecodeFailed', () => native.fails['decode y.NEF'] = RawDecodeException(-2, 'broken')),
      (
        'hdrMergeFailed',
        () => native.fails['run x_HDR.part.dng deghost ${RawMergeDeghost.medium.index}'] = Exception('merge'),
      ),
    ]) {
      native.infos.clear();
      native.fails.clear();
      native.freeTemp = native.freeOutput = memory = null;
      arrange();
      await choose(tester, paths);
      await tap(tester, 'rawMergeStart');
      await notice(tester, notices);
      expect(files(), before, reason: notices);
      expect(listed(), {'a.jpg', 'b.jpg', 'x.NEF', 'y.NEF'}, reason: notices);
      expect(tempFiles(), 0, reason: notices);
    }
    await h.finish();
  });

  testWidgets('画面差得太多、没有去重影的，合好之后多说一句', (tester) async {
    final paths = await pump(tester, ['x.NEF', 'y.NEF']);
    native.deghostDropped = true;
    await choose(tester, paths);
    await tap(tester, 'rawMergeStart');
    await notice(tester, 'hdrMergeComplete\nrawMergeNotDeghosted');
    await h.finish();
  });

  testWidgets('自动设置：开着就写好编辑文件，关着没有；不自动存编辑时只在打开的照片上', (tester) async {
    for (final (auto, saves) in [(true, true), (true, false), (false, true)]) {
      final paths = await pump(tester, ['x.NEF', 'y.NEF'], prefs: {'sidecar_enabled': saves, 'raw_merge_auto': auto});
      await tester.runAsync(() => loadSettings(h.c));
      native.histogram = _dark;
      final wanted = rawMergeAuto(_dark, baselineExposure: native.baselineExposure);
      expect(wanted.exposure, isNot(0));
      final before = files();
      await choose(tester, paths);
      await tap(tester, 'rawMergeStart');
      await notice(tester, 'hdrMergeComplete');
      final output = p.join(p.dirname(h.a), 'x_HDR.dng'), sidecar = SidecarV2Io.sidecarPath(output);
      await h.until(() => h.c.read(activeShotPathProvider) == output);
      if (auto && saves) await h.until(File(sidecar).existsSync);
      await h.settle();
      final expected = auto ? EditDocument(source: h.source, develop: wanted) : null;
      expect(h.c.read(shotsNotifierProvider.notifier).shotByPath(output)!.document, expected);
      expect(files(), {...before, 'x_HDR.dng', if (auto && saves) p.basename(sidecar)});
      if (auto && saves) {
        final read = await tester.runAsync(() => SidecarV2Io.read(output, source: h.source));
        expect((read! as SidecarV2Loaded).file.document, expected);
      }
      await h.finish();
      await tester.pumpWidget(const SizedBox());
    }
  });

  group('走融合的', () {
    /// The RAW files decode to two exposures of the same scene.
    void fakeDecode() {
      RawFullDecoder.debugDecode = (path, {required ahd}) => (
        result: Future.value((
          pixels: SourcePixels.copyOf(tinted(texture(_w, _h, gain: p.basename(path) == 'x.NEF' ? 1 : 0.45)), _w, _h),
          metadata: ImageLoader.emptyMetadata,
        )),
        cancel: () {},
      );
      addTearDown(() => RawFullDecoder.debugDecode = null);
    }

    testWidgets('全是 RAW、要存成 PNG 的；下次打开还是 PNG', (tester) async {
      final paths = await pump(tester, ['x.NEF', 'y.NEF']);
      fakeDecode();
      await choose(tester, paths);
      await tap(tester, 'rawMergePng');
      await h.settle();
      SourceProbe.debugClear();
      SourceProbe.debugOverride = (_) async => null;
      await tap(tester, 'rawMergeStart');
      await notice(tester, 'hdrMergeComplete');
      await h.until(() => listed().contains('x_HDR.png'));
      expect(native.log, isEmpty);
      await choose(tester, paths);
      expect(tester.widget<SegmentedButton<bool>>(find.byType(SegmentedButton<bool>)).selected, {false});
      await tap(tester, 'cancel');
      await h.finish();
    });

    testWidgets('混着选的不问，合好多说一句；只选普通图片的不说', (tester) async {
      final paths = await pump(tester, ['x.NEF', 'y.png', 'z.png']);
      fakeDecode();
      SourceProbe.debugClear();
      SourceProbe.debugOverride = (_) async => null;
      for (final (chosen, said, made) in [
        (paths.sublist(0, 2), 'hdrMergeComplete\nhdrMergeRawOnlyHint', 'x_HDR.png'),
        (paths.sublist(1), 'hdrMergeComplete', 'y_HDR.png'),
      ]) {
        await choose(tester, chosen);
        expect(shown('rawMergeSaveAs'), isFalse);
        await notice(tester, said);
        await h.until(() => listed().contains(made));
      }
      expect(native.log, isEmpty);
      await h.finish();
    });
  });
}
