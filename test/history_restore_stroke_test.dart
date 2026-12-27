// The brush of history restore, one of the preset brushes: where a stroke lands, setting a source
// and the selection, and what the preview area receives while painting.
//
// - New: the adjustment, the source snapshot and the ones it references are written in one edit.
//   One undo removes them all, and painting again writes them again. Further strokes go into the
//   same item.
// - Selected item: with a usable snapshot it takes the stroke, whatever the source is. With a
//   missing or unreadable one, a source gives a new item, and without a source the stroke is
//   refused.
// - No source and no usable item: the stroke is refused, with no trace, no commit and nothing
//   prepared.
// - Setting a source in the history panel deselects an item that uses another snapshot, also when
//   that entry is already the source. On the Local Adjustments page the selection stays.
// - While painting: the mask hint follows its switch when the first stroke creates the item. A new
//   source, or one rewritten by a spot heal write-back with the same snapshot id, is prepared
//   again. The commit places the stroke as it was shown.
//
// Uses real controls, gestures and DocumentNotifier. The preview scheduler is a stand-in that
// records calls (helpers/fake_viewport.dart).
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_graph.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/develop/sections/local/local_mask_overlay.dart';
import 'package:e4pix/widgets/develop/sections/local/preset_brush_section.dart';

import 'helpers/fake_viewport.dart';
import 'helpers/temp_dir.dart';

const _size = Size(400, 300);
const _grid = SourceInfo(800, 600);
const _down = Offset(100, 150);
const _old = NodeId('h_old'), _inner = NodeId('h_inner');
const _item = NodeId('l_item');

HistorySnapshot _snap(int day, {List<LocalAdjustment> locals = const []}) => HistorySnapshot(
  label: 'exposure',
  at: DateTime.utc(2026, 1, day),
  fromRevision: day,
  develop: DevelopParams(exposure: -day / 10),
  locals: locals,
);

LocalAdjustment _restore(NodeId id, NodeId snapshot) => LocalAdjustment(
  id: id,
  presetId: BrushToolPreset.historyRestoreId,
  components: [BrushComponent(id: NodeId('c_${id.value}'))],
  effect: HistoryRestoreEffect(snapshot),
);

Widget _host(ProviderContainer c) => UncontrolledProviderScope(
  container: c,
  child: MaterialApp(
    home: Scaffold(
      body: Align(
        alignment: Alignment.topLeft,
        child: SizedBox(
          width: 400,
          height: 300,
          child: InteractiveViewer(
            maxScale: 8,
            panEnabled: false,
            child: LocalMaskOverlay(
              imageDisplaySize: _size,
              presetPlacement: (read) => presetStrokePlacement(read, PresetBrush.restore),
              isPresetItem: (l) => isPresetLocal(l, PresetBrush.restore),
            ),
          ),
        ),
      ),
    ),
  ),
);

void main() {
  late ProviderContainer c;
  late Directory dir;
  late FakeViewport vp;

  /// Deletes the temp folder at the end of the test, still inside the fake clock zone (see
  /// [deleteTempDirIn]).
  void testWithDir(String description, WidgetTesterCallback body) => testWidgets(description, (tester) async {
    await body(tester);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
    await deleteTempDirIn(tester, dir);
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('e4pix_history_restore_');
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
        viewportRenderProvider.overrideWith(FakeViewport.new),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    vp = FakeViewport.of(c)..docNow = () => c.read(documentProvider).doc;
    addTearDown(() {
      SourceProbe.debugOverride = null;
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException catch (_) {}
    });
  });

  EditDocument doc() => c.read(documentProvider).doc!;
  HistoryBrushSource? source() => c.read(historyPanelProvider).brushSource;
  NodeId? selected() => c.read(selectedLocalIdProvider);
  void select(NodeId? id) => c.read(selectedLocalIdProvider.notifier).set(id);
  void setSource(int index) => c.read(historyPanelProvider.notifier).selectBrushSource(index);
  NodeId snapshotOf(NodeId local) => (doc().localById(local)!.effect as HistoryRestoreEffect).snapshotId;
  List<Stroke> strokes(NodeId id) => (doc().localById(id)!.components.single as BrushComponent).strokes;

  /// Opens a photo on the history restore page.
  Future<void> open(
    WidgetTester tester, {
    List<LocalAdjustment> locals = const [],
    Map<NodeId, Snapshot> snapshots = const {},
    bool pump = true,
  }) async {
    await tester.runAsync(() async {
      final path = p.join(dir.path, 'a.jpg');
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([path]);
    });
    c.read(documentProvider.notifier).applyLoaded(EditDocument(source: _grid, locals: locals, snapshots: snapshots));
    c.read(developToolProvider.notifier).set(DevelopTool.historyRestore);
    if (!pump) return;
    await tester.pumpWidget(_host(c));
    await tester.pump();
  }

  void expose(double v) => c.read(documentProvider.notifier).apply(
    (d) => d.copyWith(develop: d.develop.copyWith(exposure: v)),
  );

  Future<TestGesture> begin(WidgetTester tester, {int pointer = 1, Offset at = _down}) async {
    final g = await tester.startGesture(at, kind: PointerDeviceKind.touch, pointer: pointer);
    await tester.pump();
    for (var i = 0; i < 8; i++) {
      await g.moveBy(const Offset(12, 0));
      await tester.pump(const Duration(milliseconds: 8));
    }
    return g;
  }

  Future<void> paint(WidgetTester tester, {int pointer = 1, Offset at = _down}) async {
    final g = await begin(tester, pointer: pointer, at: at);
    await g.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }

  test('在工具栏上：排在海绵后面，页面有蒙版提示', () {
    expect(kMaskOverlayTools, contains(DevelopTool.historyRestore));
    expect(c.read(activePresetBrushProvider), isNull);
    c.read(developToolProvider.notifier).set(DevelopTool.historyRestore);
    expect(c.read(activePresetBrushProvider), PresetBrush.restore);
  });

  test('哪些是它的项：按效果类型，不看是哪支画笔建的；减淡 / 加深、海绵不认它', () {
    final l = _restore(_item, _old);
    final noPreset = LocalAdjustment(id: _item, components: l.components, effect: l.effect);
    final params = LocalAdjustment(
      id: _item,
      presetId: BrushToolPreset.historyRestoreId,
      components: l.components,
      effect: ParamsEffect(LocalParamValues(const {})),
    );
    expect(isPresetLocal(l, PresetBrush.restore), isTrue);
    expect(isPresetLocal(noPreset, PresetBrush.restore), isTrue);
    expect(isPresetLocal(params, PresetBrush.restore), isFalse);
    for (final b in PresetBrush.values.where((b) => b != PresetBrush.restore)) {
      expect(isPresetLocal(l, b), isFalse, reason: b.name);
    }
  });

  group('① 新建', () {
    testWithDir('局部调整、快照、它引用的快照在同一次编辑里；撤销一步全没有，再画又写进来；接着画进同一项', (tester) async {
      await open(tester, locals: [_restore(_item, _inner)], snapshots: {_inner: _snap(2)});
      final withItem = c.read(documentProvider).index;
      // Keep the entry with references in the history, without the snapshot it references in the
      // current document.
      c.read(documentProvider.notifier).apply((d) => d.removeLocal(_item).copyWith(snapshots: const {}));
      expose(0.3);
      await tester.pump(const Duration(milliseconds: 100));
      setSource(withItem);
      final src = source()!;
      expect(src.referenced.keys, [_inner]);
      expect(doc().snapshots, isEmpty, reason: '设源不改文档');
      final steps = c.read(documentProvider).history.length;

      await paint(tester);
      final d = doc();
      final created = d.locals.single;
      expect(created.presetId, BrushToolPreset.historyRestoreId);
      expect(created.effect, HistoryRestoreEffect(src.snapshotId));
      expect(created.name, isEmpty, reason: '不把某种语言的名字写进文件');
      expect(strokes(created.id), hasLength(1));
      expect(d.snapshots.keys, [src.snapshotId, _inner]);
      expect(selected(), created.id);
      expect(c.read(documentProvider).history.length, steps + 1);
      expect(c.read(documentProvider).history.last.labelKeys, ['local']);
      expect(DocGraphBuilder.build(d).nodes.whereType<HistoryApplyNode>(), hasLength(1));

      // The next stroke goes into the same item and the snapshot is not written again.
      await paint(tester, pointer: 2, at: const Offset(100, 220));
      expect(doc().locals.single.id, created.id);
      expect(strokes(created.id), hasLength(2));
      expect(identical(doc().snapshots, d.snapshots), isTrue);

      c.read(documentProvider.notifier).undo();
      c.read(documentProvider.notifier).undo();
      await tester.pump(const Duration(milliseconds: 100));
      expect(doc().locals, isEmpty);
      expect(doc().snapshots, isEmpty);

      await paint(tester, pointer: 3);
      expect(doc().locals.single.effect, HistoryRestoreEffect(src.snapshotId));
      expect(doc().snapshots.keys, [src.snapshotId, _inner]);
      expect(selected(), doc().locals.single.id);
    });

    testWithDir('选中的是别的局部调整：新建一个，不画进它', (tester) async {
      final other = LocalAdjustment(
        id: const NodeId('l_other'),
        components: const [BrushComponent(id: NodeId('c_other'))],
        effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
      );
      await open(tester, locals: [other]);
      select(other.id);
      setSource(0);
      expect(selected(), other.id, reason: '选中的不是恢复历史画面：设源不动它');
      await paint(tester);
      expect(doc().locals, hasLength(2));
      expect(strokes(other.id), isEmpty);
      expect(selected(), doc().locals.last.id);
    });
  });

  group('② 选中的那一项', () {
    testWithDir('快照能用：没有源也画进它；源是另一个时仍画进它', (tester) async {
      await open(tester, locals: [_restore(_item, _old)], snapshots: {_old: _snap(3)});
      select(_item);
      await tester.pump();
      await paint(tester);
      expect(strokes(_item), hasLength(1));

      setSource(0);
      select(_item); // Selected again after setting the source: the last action decides.
      await tester.pump();
      await paint(tester, pointer: 2, at: const Offset(100, 220));
      expect(strokes(_item), hasLength(2));
      expect(doc().locals, hasLength(1));
      expect(doc().snapshots.keys, [_old], reason: '没有用源：它的快照不写');
    });

    for (final (name, snapshots) in [
      ('缺失', const <NodeId, Snapshot>{}),
      ('读不懂', <NodeId, Snapshot>{_old: UnknownSnapshot(RawJson(const {'v': 9}))}),
    ]) {
      testWithDir('快照$name：没有源时不收；有源时新建一个，原来那一项不动', (tester) async {
        await open(tester, locals: [_restore(_item, _old)], snapshots: snapshots);
        select(_item);
        await tester.pump();
        expect(vp.armed, isNull);
        await paint(tester);
        expect(vp.strokes, isEmpty);
        expect(strokes(_item), isEmpty);

        setSource(0);
        select(_item);
        await tester.pump();
        await paint(tester, pointer: 2);
        expect(doc().locals, hasLength(2));
        expect(strokes(_item), isEmpty);
        expect(snapshotOf(_item), _old);
        expect(snapshotOf(doc().locals.last.id), source()!.snapshotId);
        expect(selected(), doc().locals.last.id);
      });
    }
  });

  testWithDir('③ 没有源、没有选中：落笔不收——不开始、不出笔迹、不提交；没有备好的东西；设了源就能画', (tester) async {
    await open(tester);
    expect(vp.armed, isNull);
    final before = doc();
    final steps = c.read(documentProvider).history.length;
    final g = await begin(tester);
    expect(c.read(renderSchedulerProvider).interacting, isFalse);
    await g.up();
    await tester.pump();
    expect(vp.log.where((e) => e == 'start' || e == 'update' || e == 'commit'), isEmpty);
    expect(vp.strokes, isEmpty);
    expect(identical(doc(), before), isTrue);
    expect(c.read(documentProvider).history.length, steps);

    setSource(0);
    await tester.pump();
    await tester.pump();
    expect(vp.armed, isNotNull);
    await paint(tester, pointer: 2);
    expect(doc().locals, hasLength(1));
  });

  group('④ 历史面板里设源', () {
    testWithDir('选中的用的是别的快照：取消选中，下一笔用这个源新建；点已经设着的那一条也一样', (tester) async {
      await open(tester, locals: [_restore(_item, _old)], snapshots: {_old: _snap(3)});
      expose(0.3);
      select(_item);
      setSource(0);
      expect(selected(), isNull);
      final first = source()!;
      await tester.pump(const Duration(milliseconds: 100));
      await paint(tester);
      final a = selected()!;
      expect(snapshotOf(a), first.snapshotId);

      // This entry is already the source, which stays the same. An item that uses it stays
      // selected, any other is deselected.
      setSource(0);
      expect(identical(source(), first), isTrue);
      expect(selected(), a);
      select(_item);
      setSource(0);
      expect(identical(source(), first), isTrue);
      expect(selected(), isNull);

      // Another entry.
      select(a);
      setSource(1);
      expect(source()!.snapshotId, isNot(first.snapshotId));
      expect(selected(), isNull);
      await tester.pump();
      await paint(tester, pointer: 2);
      expect(doc().locals, hasLength(3));
      expect(snapshotOf(selected()!), source()!.snapshotId);
    });

    testWithDir('局部调整页上不取消选中；别的页（光照）上取消', (tester) async {
      await open(tester, locals: [_restore(_item, _old)], snapshots: {_old: _snap(3)}, pump: false);
      expose(0.3);
      c.read(developToolProvider.notifier).set(DevelopTool.local);
      select(_item);
      setSource(0);
      setSource(0);
      setSource(1);
      expect(selected(), _item);
      c.read(developToolProvider.notifier).set(DevelopTool.light);
      setSource(0);
      expect(selected(), isNull);
    });
  });

  group('⑤ 涂抹', () {
    for (final visible in [false, true]) {
      testWithDir('第一笔新建，蒙版提示${visible ? '开着：显示新建的那一个的' : '关着：不临时显示'}；提交的就是涂抹中用的放法', (tester) async {
        await open(tester);
        c.read(maskOverlayVisibleProvider.notifier).set(visible);
        setSource(0);
        await tester.pump();
        await tester.pump();
        final before = doc();
        expect(DocRenderExecutor.liveUnsupported(before, vp.armed!.placement.apply), isNull);
        final g = await begin(tester);
        final live = vp.strokes.single;
        final created = live.intent.placement.local!;
        expect(live.intent.mask?.local, visible ? created : null);
        expect(live.intent.traceOnly, isFalse);
        expect(live.updates, hasLength(9));
        await g.up();
        await tester.pump();
        expect(doc().locals.single.id, created);
        expect(identical(strokes(created).single, live.committed), isTrue);
        expect(identical(live.docAtCommit, before), isTrue);
        final placed = live.intent.placement.apply(before, live.committed!);
        expect(placed.locals, doc().locals, reason: '涂抹中的文档就是提交后的文档');
        expect(placed.snapshots, doc().snapshots);

        // Second stroke: the same item.
        await tester.pump(const Duration(milliseconds: 100));
        await paint(tester, pointer: 2, at: const Offset(100, 220));
        expect(vp.strokes.last.intent.placement.local, created);
        expect(vp.strokes.last.intent.mask?.local, visible ? created : null);
        expect(strokes(created), hasLength(2));
      });
    }

    testWithDir('换源之后重新备好；清掉源就收回', (tester) async {
      await open(tester);
      expose(0.3);
      await tester.pump(const Duration(milliseconds: 100));
      setSource(0);
      await tester.pump();
      await tester.pump();
      final a = vp.armed!.placement.key;
      setSource(1);
      await tester.pump();
      await tester.pump();
      final b = vp.armed!.placement.key;
      expect(b, isNot(a));
      expect(b, ('preset', BrushToolPreset.historyRestoreId, source()!));
      c.read(historyPanelProvider.notifier).clearBrushSource();
      await tester.pump();
      await tester.pump();
      expect(vp.armed, isNull);
    });

    testWithDir('备好之后源被改写了：重新报，这一笔写进文档的是改写后的快照', (tester) async {
      await open(tester);
      final spot = RetouchStroke(
        stroke: Stroke(id: const NodeId('s_spot'), radius: 10, points: StrokePoints.fromVecs(const [Vec2(10, 10), Vec2(20, 10)])),
        toolId: 'spotHeal',
        toolVersion: 1,
        data: SpotHealData.pending,
      );
      final start = c.read(documentProvider).index;
      c.read(documentProvider.notifier).apply((d) => d.appendRetouchStroke(spot));
      setSource(c.read(documentProvider).index);
      c.read(historyPanelProvider.notifier).revertTo(start);
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump();
      final old = source()!, arms = vp.arms;
      c.read(historyPanelProvider.notifier).followRewrite((d) => d.withSpotHealOffset(spot.id, const Vec2(30, 0)), const {});
      await tester.pump();
      await tester.pump();
      final now = source()!;
      expect(now.snapshotId, old.snapshotId);
      expect(now.snapshot, isNot(old.snapshot));
      expect(vp.arms, arms + 1);
      await paint(tester);
      expect(snapshotOf(doc().locals.single.id), now.snapshotId);
      expect(doc().snapshots[now.snapshotId], now.snapshot);
    });
  });
}
