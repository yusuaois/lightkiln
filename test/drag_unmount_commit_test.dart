// A control is unmounted in the middle of a drag, as when one finger holds a slider and another
// switches the tab. Slider then never calls onChangeEnd, so the control itself has to clear the
// dragging flag and commit its transaction. The same goes for gradient handles, the crop frame and
// curves.
//
// Uses the real controls, gesture recognition, DocumentNotifier and sidecar writes. After the
// control is gone, the flag is false, the transaction has ended, and the edit is in the history, in
// the photo and on disk.
//
// Also covered: an open transaction is committed when the app goes to the background, and into the
// original photo when the photo changes.

import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/persistence/codec_v2/sidecar_v2_io.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/app/app_exit_guard.dart';
import 'package:lightkiln/widgets/develop/sections/light/curve_section.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_mask_overlay.dart';
import 'package:lightkiln/widgets/develop/tracked_slider.dart';
import 'package:lightkiln/widgets/preview/crop_overlay.dart';

import 'helpers/temp_dir.dart';

/// Display size of the overlay, in the proportions of the source: display coordinates × 2 = C
/// without geometry.
const _size = Size(400, 300);
const _grid = SourceInfo(800, 600);

void main() {
  late ProviderContainer c;
  late Directory dir;

  /// Deletes the temp folder at the end of the test, still inside the fake clock zone (see
  /// [deleteTempDirIn]).
  void testWithDir(String description, WidgetTesterCallback body) => testWidgets(description, (tester) async {
    await body(tester);
    await deleteTempDirIn(tester, dir);
  });

  setUp(() async {
    // Auto-save is on, to see the edit on disk.
    SharedPreferences.setMockInitialValues({});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('lightkiln_drag_unmount_');
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith(
          (ref) => ref.watch(activeShotPathProvider) == null ? null : _grid,
        ),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    addTearDown(() {
      SourceProbe.debugOverride = null;
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException catch (_) {}
    });
  });

  /// Imports and selects a photo with fake content.
  Future<String> open(WidgetTester tester, String name, {EditDocument? doc}) async {
    final path = p.join(dir.path, name);
    await tester.runAsync(() async {
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([path]);
    });
    c.read(selectShotProvider)(c.read(shotsNotifierProvider.notifier).shotByPath(path)!);
    if (doc != null) c.read(documentProvider.notifier).applyLoaded(doc);
    return path;
  }

  DocumentNotifier docs() => c.read(documentProvider.notifier);
  DocumentState st() => c.read(documentProvider);
  bool dragging() => c.read(isUserDraggingSliderProvider);
  EditDocument Function(EditDocument) setExposure(double v) =>
      (d) => d.copyWith(develop: d.develop.copyWith(exposure: v));

  /// Waits until all sidecar writes are done. A write may start in the fake clock zone
  /// (AppExitGuard writes at once when the app goes to the background). Its later steps are
  /// microtasks of that zone, which need a pump, while the file access is real and needs runAsync,
  /// so the two take turns. The pump has no duration and does not move the fake clock. Waiting in
  /// runAsync alone would never end.
  Future<void> settled(WidgetTester tester) async {
    var done = false;
    c.read(sidecarSyncProvider.notifier).settle().then((_) => done = true);
    while (!done) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
    }
  }

  /// The sidecar on disk, once the writes are done.
  Future<Map<String, dynamic>?> onDisk(WidgetTester tester, String path) async {
    await settled(tester);
    final f = File(SidecarV2Io.sidecarPath(path));
    return f.existsSync() ? jsonDecode(f.readAsStringSync()) as Map<String, dynamic> : null;
  }

  /// Removes [child] from the tree when [show] is false.
  Widget host(ValueNotifier<bool> show, Widget child) => UncontrolledProviderScope(
    container: c,
    child: MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox.fromSize(
            size: _size,
            child: ValueListenableBuilder<bool>(
              valueListenable: show,
              builder: (_, v, _) => v ? child : const SizedBox.shrink(),
            ),
          ),
        ),
      ),
    ),
  );

  /// Checks the state after the control is gone: flag cleared, transaction ended, one more history
  /// entry, photo updated.
  void expectCommitted(String path, {required int historyBefore}) {
    expect(dragging(), isFalse, reason: 'the dragging flag must be cleared when the control is unmounted');
    expect(st().inTransaction, isFalse, reason: 'the transaction must be committed');
    expect(st().history, hasLength(historyBefore + 1), reason: 'the edit must be in the history');
    expect(
      identical(c.read(shotsNotifierProvider.notifier).shotByPath(path)!.document, st().doc),
      isTrue,
      reason: 'the committed document must be written back to the photo',
    );
  }

  testWithDir('slider: unmounted during a drag, it clears the flag and the edit is in the history and saved', (tester) async {
    final path = await open(tester, 'a.jpg');
    final show = ValueNotifier(true);
    await tester.pumpWidget(
      host(
        show,
        Consumer(
          builder: (context, ref, _) => TrackedSlider(
            value: ref.watch(documentProvider.select((s) => s.doc?.develop.exposure ?? 0)),
            min: -5,
            max: 5,
            onChanged: (v) => ref.read(documentProvider.notifier).edit(setExposure(v)),
          ),
        ),
      ),
    );
    final g = await tester.startGesture(tester.getCenter(find.byType(Slider)));
    await tester.pump();
    await g.moveBy(const Offset(60, 0));
    await tester.pump();
    expect(dragging(), isTrue);
    expect(st().inTransaction, isTrue);
    final dragged = st().doc!.develop.exposure;
    expect(dragged, greaterThan(0.5));
    expect(st().history, hasLength(1), reason: 'only a preview during the drag');

    // Another finger switches the tab: the slider is gone while the finger is still down.
    show.value = false;
    await tester.pump();
    await tester.pump();

    expectCommitted(path, historyBefore: 1);
    expect(st().doc!.develop.exposure, dragged);
    final disk = await onDisk(tester, path);
    expect(disk, isNotNull, reason: 'a save is scheduled after the commit');
    expect(((disk!['document'] as Map)['develop'] as Map)['exposure'], dragged);

    await g.up();
    await tester.pump();
    expect(dragging(), isFalse);
    expect(st().history, hasLength(2));
  });

  testWithDir('slider: a normal release still commits once', (tester) async {
    await open(tester, 'a.jpg');
    final show = ValueNotifier(true);
    await tester.pumpWidget(
      host(
        show,
        Consumer(
          builder: (context, ref, _) => TrackedSlider(
            value: ref.watch(documentProvider.select((s) => s.doc?.develop.exposure ?? 0)),
            min: -5,
            max: 5,
            onChanged: (v) => ref.read(documentProvider.notifier).edit(setExposure(v)),
          ),
        ),
      ),
    );
    final g = await tester.startGesture(tester.getCenter(find.byType(Slider)));
    await tester.pump();
    await g.moveBy(const Offset(60, 0));
    await tester.pump();
    await g.up();
    await tester.pump();
    expect(dragging(), isFalse);
    expect(st().history, hasLength(2));
    // Unmounting after the release must not touch the flag, since another control may be dragging.
    c.read(isUserDraggingSliderProvider.notifier).set(true);
    show.value = false;
    await tester.pump();
    await tester.pump();
    expect(dragging(), isTrue, reason: 'a slider that is not being dragged leaves a flag set by others alone when unmounted');
    c.read(isUserDraggingSliderProvider.notifier).set(false);
    await tester.runAsync(() => c.read(sidecarSyncProvider.notifier).settle());
  });

  testWithDir('range slider: unmounted during a drag, it clears the flag and the edit is in the history and saved', (tester) async {
    const localId = NodeId('l_lum'), compId = NodeId('c_lum');
    final base = EditDocument(
      source: _grid,
      locals: [
        LocalAdjustment(
          id: localId,
          components: const [
            LuminanceRangeComponent(id: compId, curve: LumCustomCurve(lo: 0.3, hi: 0.5)),
          ],
          effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
        ),
      ],
    );
    final path = await open(tester, 'a.jpg', doc: base);
    final before = st().history.length;
    LumCustomCurve curve() =>
        (st().doc!.localById(localId)!.componentById(compId)! as LuminanceRangeComponent).curve as LumCustomCurve;
    final show = ValueNotifier(true);
    await tester.pumpWidget(
      host(
        show,
        Consumer(
          builder: (context, ref, _) {
            ref.watch(documentProvider);
            final now = curve();
            return TrackedRangeSlider(
              values: RangeValues(now.lo, now.hi),
              feather: now.feather,
              onChanged: (v) => ref.read(documentProvider.notifier).edit(
                (d) => d.updateLocal(
                  localId,
                  (l) => l.updateComponent(
                    compId,
                    (x) => (x as LuminanceRangeComponent).copyWith(
                      curve: LumCustomCurve(lo: v.start, hi: v.end, feather: now.feather),
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
    // Drag the right thumb to the right.
    final box = tester.getRect(find.byType(RangeSlider));
    final g = await tester.startGesture(Offset(box.left + 16 + 0.5 * (box.width - 32), box.center.dy));
    await tester.pump();
    await g.moveBy(const Offset(30, 0));
    await tester.pump();
    await g.moveBy(const Offset(30, 0));
    await tester.pump();
    expect(dragging(), isTrue);
    expect(st().inTransaction, isTrue);
    final dragged = curve();
    expect(dragged.lo, 0.3);
    expect(dragged.hi, greaterThan(0.6));
    expect(st().history, hasLength(before), reason: 'only a preview during the drag');

    show.value = false;
    await tester.pump();
    await tester.pump();

    expectCommitted(path, historyBefore: before);
    expect(curve(), dragged);
    expect(await onDisk(tester, path), isNotNull, reason: 'a save is scheduled after the commit');

    await g.up();
    await tester.pump();
    expect(dragging(), isFalse);
    expect(st().history, hasLength(before + 1));
  });

  testWithDir('gradient handle: unmounting the overlay during a drag clears the flag, and the edit is in the history and saved', (tester) async {
    const localId = NodeId('l_grad');
    const compId = NodeId('c_grad');
    final base = EditDocument(
      source: _grid,
      locals: [
        LocalAdjustment(
          id: localId,
          components: const [
            LinearGradientComponent(id: compId, start: Vec2(200, 300), end: Vec2(600, 300)),
          ],
          effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
        ),
      ],
    );
    final path = await open(tester, 'a.jpg', doc: base);
    c.read(selectedLocalIdProvider.notifier).set(localId);
    final before = st().history.length;
    final show = ValueNotifier(true);
    await tester.pumpWidget(host(show, const LocalMaskOverlay(imageDisplaySize: _size)));

    // The start handle is at (100, 150) in display coordinates.
    final g = await tester.startGesture(const Offset(100, 150));
    await tester.pump(const Duration(milliseconds: 20));
    for (var i = 0; i < 6; i++) {
      await g.moveBy(const Offset(0, 10));
      await tester.pump(const Duration(milliseconds: 8));
    }
    expect(dragging(), isTrue);
    expect(st().inTransaction, isTrue);
    LinearGradientComponent grad() =>
        st().doc!.localById(localId)!.componentById(compId)! as LinearGradientComponent;
    final moved = grad().start;
    expect(moved.y, greaterThan(350));

    show.value = false;
    await tester.pump();
    await tester.pump();

    expectCommitted(path, historyBefore: before);
    expect(grad().start, moved);
    expect(await onDisk(tester, path), isNotNull, reason: 'a save is scheduled after the commit');

    await g.up();
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('crop frame: unmounting the overlay during a drag clears the flag, and later edits are committed as usual', (tester) async {
    final path = await open(tester, 'a.jpg');
    final show = ValueNotifier(true);
    await tester.pumpWidget(host(show, const CropOverlay(imageDisplaySize: _size)));

    final g = await tester.startGesture(const Offset(200, 150));
    await tester.pump(const Duration(milliseconds: 20));
    for (var i = 0; i < 6; i++) {
      await g.moveBy(const Offset(10, 0));
      await tester.pump(const Duration(milliseconds: 8));
    }
    expect(dragging(), isTrue);

    show.value = false;
    await tester.pump();
    await tester.pump();
    expect(dragging(), isFalse, reason: 'the dragging flag must be cleared when the control is unmounted');

    // If the flag stayed true, the next slider edit would open a transaction that nobody commits.
    docs().edit(setExposure(0.7));
    expect(st().inTransaction, isFalse);
    expect(st().history, hasLength(2));
    expect((await onDisk(tester, path)), isNotNull);

    await g.up();
    await tester.pump();
  });

  testWithDir('curve: unmounting the panel during a drag commits the transaction, and the edit is in the history and saved', (tester) async {
    final path = await open(tester, 'a.jpg');
    final show = ValueNotifier(true);
    await tester.pumpWidget(host(show, const CurveSection()));

    // Drag the top right point down.
    final canvas = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is CurvePainter);
    final g = await tester.startGesture(
      tester.getTopRight(canvas) + const Offset(-4, 4),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pump(const Duration(milliseconds: 20));
    for (var i = 0; i < 6; i++) {
      await g.moveBy(const Offset(0, 8));
      await tester.pump(const Duration(milliseconds: 40));
    }
    expect(st().inTransaction, isTrue);

    show.value = false;
    await tester.pump();
    await tester.pump();

    expect(st().inTransaction, isFalse, reason: 'the transaction must be committed');
    expect(st().history, hasLength(2));
    expect(identical(c.read(shotsNotifierProvider.notifier).shotByPath(path)!.document, st().doc), isTrue);
    expect(await onDisk(tester, path), isNotNull);

    await g.up();
    await tester.pump(const Duration(seconds: 1));
  });

  group('safeguards', () {
    for (final state in [AppLifecycleState.paused, AppLifecycleState.detached]) {
      testWithDir('app in the background (${state.name}): an open transaction is committed first and the flag cleared', (tester) async {
        final path = await open(tester, 'a.jpg');
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: c,
            child: const MaterialApp(home: AppExitGuard(child: SizedBox.shrink())),
          ),
        );
        c.read(isUserDraggingSliderProvider.notifier).set(true);
        docs().edit(setExposure(0.4));
        expect(st().inTransaction, isTrue);

        tester.binding.handleAppLifecycleStateChanged(state);
        await tester.pump();

        expect(dragging(), isFalse);
        expect(st().inTransaction, isFalse);
        expect(st().history, hasLength(2));
        expect(st().doc!.develop.exposure, 0.4);
        final disk = await onDisk(tester, path);
        expect(((disk!['document'] as Map)['develop'] as Map)['exposure'], 0.4);

        // The same for a transaction started with begin without the flag, as curves do.
        docs().begin();
        docs().preview(setExposure(0.9));
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        tester.binding.handleAppLifecycleStateChanged(state);
        await tester.pump();
        expect(st().inTransaction, isFalse);
        expect(st().history, hasLength(3));
        await settled(tester);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      });
    }

    testWithDir('changing the photo with an open transaction commits the edit to the original photo and saves it, and the new photo has no transaction', (tester) async {
      // Imported together, which selects the first new photo (a).
      final a = p.join(dir.path, 'a.jpg'), bPath = p.join(dir.path, 'b.jpg');
      await tester.runAsync(() async {
        File(a).writeAsBytesSync([0, 1, 2, 3]);
        File(bPath).writeAsBytesSync([0, 1, 2, 3]);
        await c.read(shotsNotifierProvider.notifier).addFiles([a, bPath]);
      });
      expect(st().path, a);
      c.read(isUserDraggingSliderProvider.notifier).set(true);
      docs().edit(setExposure(0.6));
      expect(st().inTransaction, isTrue);

      c.read(selectShotProvider)(c.read(shotsNotifierProvider.notifier).shotByPath(bPath)!);

      expect(st().path, bPath);
      expect(st().inTransaction, isFalse);
      expect(st().doc!.develop.exposure, 0, reason: "the new photo does not get the previous one's edit");
      final shotA = c.read(shotsNotifierProvider.notifier).shotByPath(a)!;
      expect(shotA.document!.develop.exposure, 0.6, reason: 'the edit is committed to the original photo');
      expect(shotA.document!.revision, 1);
      final disk = await onDisk(tester, a);
      expect(((disk!['document'] as Map)['develop'] as Map)['exposure'], 0.6);

      // The finger is still on the slider and the flag still true: the rest of the drag must not
      // reach the new photo.
      expect(dragging(), isTrue);
      docs().edit(setExposure(0.2));
      expect(st().inTransaction, isFalse);
      c.read(isUserDraggingSliderProvider.notifier).set(false);
      expect(st().history, hasLength(1));
      expect(st().doc!.develop.exposure, 0);
      await tester.runAsync(() => c.read(sidecarSyncProvider.notifier).settle());
      // The zero-delay refresh that Riverpod schedules on a photo change.
      await tester.pump(const Duration(milliseconds: 1));
    });
  });
}
