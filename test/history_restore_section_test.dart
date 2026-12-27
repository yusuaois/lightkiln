// The history restore page and its effect controls, which the Local Adjustments page shares.
//
// - Page: explanation, hint without a source, source row, list (tap to select, tap again to
//   deselect), effect controls only with a selection, "New".
// - Effect controls: the choices are the usable snapshots in use plus the current source, with a
//   time when names repeat. Choosing another is one edit, which writes a source into the document
//   together with the snapshots it references.
// - A missing or unreadable snapshot shows a warning and Delete. Without choices the dropdown is
//   disabled. A read-only document only displays.
// - Names: the snapshot's name by default, the tool's name when it is missing, a name given by the
//   user as is. A list row with a missing snapshot has a warning icon.
//
// Texts come from the real translation files.
import 'dart:convert';
import 'dart:io';

// ignore: implementation_imports
import 'package:easy_localization/src/localization.dart';
// ignore: implementation_imports
import 'package:easy_localization/src/translations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/core/theme/app_colors.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/sections/local/history_restore_section.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_controls.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_section.dart';

const _grid = SourceInfo(800, 600);
const _a = NodeId('h_a'), _b = NodeId('h_b'), _c = NodeId('h_c'), _u = NodeId('h_u'), _gone = NodeId('h_gone');

const _hint = '涂抹以恢复所选历史状态，包括调色和局部调整';
const _noSource = '请先在「历史记录」中设置画笔源';
const _missing = '找不到此历史状态';

HistorySnapshot _snap(DateTime at, String label, {List<LocalAdjustment> locals = const []}) =>
    HistorySnapshot(label: label, at: at, fromRevision: 1, develop: const DevelopParams(exposure: -0.4), locals: locals);

LocalAdjustment _restore(String id, NodeId snapshot, {String name = '', bool enabled = true}) => LocalAdjustment(
  id: NodeId(id),
  name: name,
  enabled: enabled,
  presetId: BrushToolPreset.historyRestoreId,
  components: [BrushComponent(id: NodeId('c_$id'))],
  effect: HistoryRestoreEffect(snapshot),
);

final _params = LocalAdjustment(
  id: const NodeId('l_params'),
  components: const [BrushComponent(id: NodeId('c_params'))],
  effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
);

void _load(String lang) => Localization.load(
  Locale(lang.split('-').first, lang.split('-').last),
  translations: Translations(jsonDecode(File('assets/translations/$lang.json').readAsStringSync()) as Map<String, dynamic>),
);

void main() {
  late ProviderContainer c;
  late Directory dir;

  setUp(() {
    _load('zh-CN');
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('lightkiln_history_section_');
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    c.read(developToolProvider.notifier).set(DevelopTool.historyRestore);
    addTearDown(() {
      SourceProbe.debugOverride = null;
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException catch (_) {}
    });
  });

  EditDocument doc() => c.read(documentProvider).doc!;
  NodeId? selected() => c.read(selectedLocalIdProvider);
  void select(NodeId? id) => c.read(selectedLocalIdProvider.notifier).set(id);
  int steps() => c.read(documentProvider).history.length;
  NodeId snapshotOf(String id) => (doc().localById(NodeId(id))!.effect as HistoryRestoreEffect).snapshotId;

  Future<void> open(
    WidgetTester tester, {
    List<LocalAdjustment> locals = const [],
    Map<NodeId, Snapshot> snapshots = const {},
    RetouchStack retouch = RetouchStack.empty,
    SourceInfo grid = _grid,
    Widget page = const HistoryRestoreSection(),
  }) async {
    await tester.runAsync(() async {
      final path = p.join(dir.path, 'a.jpg');
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([path]);
    });
    c.read(documentProvider.notifier).applyLoaded(
      EditDocument(source: grid, locals: locals, snapshots: snapshots, retouch: retouch),
    );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: MaterialApp(home: Scaffold(body: SizedBox(width: 400, child: page))),
      ),
    );
    await tester.pump();
  }

  /// Adds a history entry without references and makes it the source.
  Future<HistoryBrushSource> setSource(WidgetTester tester) async {
    c.read(documentProvider.notifier).apply(
      (d) => d.copyWith(develop: d.develop.copyWith(exposure: 0.5)),
      labelKeys: const ['exposure'],
    );
    c.read(historyPanelProvider.notifier).selectBrushSource(c.read(documentProvider).index);
    await tester.pump();
    return c.read(historyPanelProvider).brushSource!;
  }

  DropdownButton<NodeId> dropdown(WidgetTester tester) =>
      tester.widget<DropdownButton<NodeId>>(find.byType(DropdownButton<NodeId>));
  List<NodeId> choices(WidgetTester tester) => [for (final i in dropdown(tester).items!) i.value!];
  List<String> choiceNames(WidgetTester tester) => [
    for (final i in dropdown(tester).items!) (i.child as Text).data!,
  ];
  Icon rowIcon(WidgetTester tester, String id) => tester.widget<Icon>(
    find.descendant(of: find.byKey(ValueKey(NodeId(id))), matching: find.byType(Icon)).first,
  );

  group('tool page', () {
    testWidgets('no source and nothing usable selected: hint to pick one in the history panel; with a source: explanation and source row; with a selection the source row is hidden', (tester) async {
      await open(tester, locals: [_restore('l_a', _a), _params], snapshots: {_a: _snap(DateTime.utc(2026), 'exposure')});
      expect(find.text('RESTORE FROM HISTORY'), findsOneWidget);
      expect(find.text(_hint), findsNothing);
      expect(tester.widget<Text>(find.text(_noSource)).style!.color, AppColors.warning);
      expect(find.byType(LocalRow), findsOneWidget, reason: 'lists only history restores');
      expect(find.byType(HistoryRestoreControls), findsNothing);
      expect(find.byType(MaskOverlayToggle), findsOneWidget);
      expect(find.byType(BrushStrokeSettings), findsOneWidget);
      final fresh = find.widgetWithText(TextButton, '新建');
      expect(tester.widget<TextButton>(fresh).onPressed, isNull);

      // A usable selected item can be painted without a source.
      await tester.tap(find.byType(LocalRow));
      await tester.pump();
      expect(selected(), const NodeId('l_a'));
      expect(find.text(_noSource), findsNothing);
      expect(find.text(_hint), findsOneWidget);
      expect(find.byType(HistoryRestoreControls), findsOneWidget);

      // Tapping again deselects, and so does "New".
      await tester.tap(find.byType(LocalRow));
      await tester.pump();
      expect(selected(), isNull);
      await tester.tap(find.byType(LocalRow));
      await tester.pump();
      await tester.tap(fresh);
      await tester.pump();
      expect(selected(), isNull);

      await setSource(tester);
      expect(find.text(_hint), findsOneWidget);
      expect(find.text('源：曝光'), findsOneWidget);
      select(const NodeId('l_a'));
      await tester.pump();
      expect(find.text('源：曝光'), findsNothing);
    });

    testWidgets('the selected item has no snapshot and there is no source: still the hint to pick one in the history panel', (tester) async {
      await open(tester, locals: [_restore('l_a', _gone)]);
      select(const NodeId('l_a'));
      await tester.pump();
      expect(find.text(_hint), findsNothing);
      expect(find.text(_noSource), findsNWidgets(2), reason: 'the explanation row, and the row in the effect controls that says there are no choices');
    });
  });

  group('choosing another', () {
    final painted = const EditDocument(source: _grid)
        .appendRetouchStroke(
          RetouchStroke(
            stroke: Stroke(
              id: const NodeId('s_h'),
              radius: 10,
              points: StrokePoints.fromVecs(const [Vec2(10, 10), Vec2(60, 10)]),
            ),
            toolId: 'history',
            toolVersion: 1,
            data: const HistoryToolData(snapshotId: _b),
          ),
          newLayerId: const NodeId('r_h'),
        )
        .retouch;

    testWidgets('choices: usable snapshots used by either history brush plus the current source, not unused or unreadable ones; choosing one is a single edit', (tester) async {
      await open(
        tester,
        locals: [_restore('l_a', _a), _restore('l_u', _u, enabled: false)],
        retouch: painted,
        snapshots: {
          _a: _snap(DateTime.utc(2026, 1, 1), 'exposure'),
          _b: _snap(DateTime.utc(2026, 1, 2), ''),
          _c: _snap(DateTime.utc(2026, 1, 3), 'contrast'),
          _u: UnknownSnapshot(RawJson(const {'v': 9})),
        },
      );
      select(const NodeId('l_a'));
      await tester.pump();
      expect(find.text('历史状态'), findsOneWidget);
      expect(choices(tester), [_a, _b]);
      expect(choiceNames(tester), ['曝光', '打开时']);
      expect(dropdown(tester).value, _a);
      expect(find.text(_missing), findsNothing);

      final before = steps();
      await tester.tap(find.byType(DropdownButton<NodeId>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('打开时').last);
      await tester.pumpAndSettle();
      expect(snapshotOf('l_a'), _b);
      expect(steps(), before + 1);
      expect(c.read(documentProvider).history.last.labelKeys, ['historyRestoreTitle']);
      expect(doc().localById(const NodeId('l_a'))!.components, isNotEmpty);
      expect(selected(), const NodeId('l_a'));
      // Choosing the same one adds no step.
      dropdown(tester).onChanged!(_b);
      expect(steps(), before + 1);
      c.read(documentProvider.notifier).undo();
      await tester.pump();
      expect(snapshotOf('l_a'), _a);
    });

    testWidgets('choosing a source that is not in the document yet writes its snapshot and the ones it references in the same edit', (tester) async {
      await open(tester, locals: [_restore('l_a', _a)], snapshots: {_a: _snap(DateTime.utc(2026), 'contrast')});
      // The source references h_a, but the current document is on a branch without it.
      final src = await setSource(tester);
      expect(src.referenced.keys, [_a]);
      c.read(documentProvider.notifier).apply(
        (d) => d.copyWith(locals: [_restore('l_x', _gone)], snapshots: const {}),
      );
      select(const NodeId('l_x'));
      await tester.pump();
      expect(choices(tester), [src.snapshotId]);
      final before = steps();
      dropdown(tester).onChanged!(src.snapshotId);
      await tester.pump();
      expect(snapshotOf('l_x'), src.snapshotId);
      expect(doc().snapshots.keys, [src.snapshotId, _a]);
      expect(steps(), before + 1);
      expect(find.text(_missing), findsNothing);
      c.read(documentProvider.notifier).undo();
      expect(doc().snapshots, isEmpty);
    });

    testWidgets('repeated names get the local time, unique ones do not', (tester) async {
      final t1 = DateTime(2026, 1, 1, 9, 5), t2 = DateTime(2026, 1, 1, 14, 30);
      await open(
        tester,
        locals: [_restore('l_a', _a), _restore('l_b', _b), _restore('l_c', _c)],
        snapshots: {
          _a: _snap(t1.toUtc(), 'exposure'),
          _b: _snap(t2.toUtc(), 'exposure'),
          _c: _snap(t2.toUtc(), 'contrast'),
        },
      );
      select(const NodeId('l_a'));
      await tester.pump();
      expect(choiceNames(tester), ['曝光 09:05', '曝光 14:30', '对比度']);
    });
  });

  group('missing snapshot, read-only document', () {
    for (final (name, snapshots) in [
      ('missing', const <NodeId, Snapshot>{}),
      ('unreadable', <NodeId, Snapshot>{_gone: UnknownSnapshot(RawJson(const {'v': 9}))}),
    ]) {
      testWidgets('$name: warning and another choice; the dropdown is disabled without choices; Delete removes the item', (tester) async {
        await open(tester, locals: [_restore('l_a', _gone), _params], snapshots: snapshots);
        select(const NodeId('l_a'));
        await tester.pump();
        expect(tester.widget<Text>(find.text(_missing)).style!.color, AppColors.warning);
        expect(find.text('更换'), findsOneWidget);
        expect(dropdown(tester).value, isNull);
        expect(dropdown(tester).onChanged, isNull);
        expect(find.text(_noSource), findsNWidgets(2));

        final src = await setSource(tester);
        select(const NodeId('l_a'));
        await tester.pump();
        expect(find.text(_noSource), findsNothing);
        expect(dropdown(tester).onChanged, isNotNull);
        expect(choices(tester), [src.snapshotId]);
        expect(find.text('更换'), findsOneWidget);

        final before = steps();
        await tester.tap(find.text('删除'));
        await tester.pump();
        expect(doc().locals.map((l) => l.id), [_params.id]);
        expect(steps(), before + 1);
        expect(selected(), isNull);
        expect(find.byType(HistoryRestoreControls), findsNothing);
      });
    }

    testWidgets('read-only document: shows the current snapshot, cannot change or delete it', (tester) async {
      await open(
        tester,
        locals: [_restore('l_a', _a), _restore('l_x', _gone)],
        snapshots: {_a: _snap(DateTime.utc(2026), 'exposure')},
        grid: const SourceInfo(1600, 1200),
      );
      expect(c.read(documentProvider).readOnly, isTrue);
      select(const NodeId('l_a'));
      await tester.pump();
      expect(dropdown(tester).value, _a);
      expect(dropdown(tester).onChanged, isNull);
      select(const NodeId('l_x'));
      await tester.pump();
      expect(find.text(_missing), findsOneWidget);
      expect(dropdown(tester).onChanged, isNull);
      expect(find.text('删除'), findsNothing);
    });

    testWidgets('Local Adjustments page: the same effect controls without local parameters for a history restore, the usual ones for parameters', (tester) async {
      await open(
        tester,
        locals: [_restore('l_a', _a), _params],
        snapshots: {_a: _snap(DateTime.utc(2026), 'exposure')},
        page: const LocalPanel(),
      );
      select(const NodeId('l_a'));
      await tester.pump();
      expect(find.byType(HistoryRestoreControls), findsOneWidget);
      expect(find.byType(LocalParamsControls), findsNothing);
      expect(dropdown(tester).value, _a);
      select(_params.id);
      await tester.pump();
      expect(find.byType(HistoryRestoreControls), findsNothing);
      expect(find.byType(LocalParamsControls), findsOneWidget);
    });
  });

  testWidgets("list: the default name contains the snapshot's name, a missing one shows the tool's name with a warning icon, and a name given by the user is shown as is", (tester) async {
    await open(
      tester,
      locals: [
        _restore('l_a', _a),
        _restore('l_two', _b),
        _restore('l_x', _gone),
        _restore('l_u', _u),
        _restore('l_n', _a, name: '天空'),
      ],
      snapshots: {
        _a: _snap(DateTime.utc(2026, 1, 1), 'exposure'),
        _b: _snap(DateTime.utc(2026, 1, 2), 'exposure,contrast'),
        _u: UnknownSnapshot(RawJson(const {'v': 9})),
      },
    );
    String name(String id) => tester
        .widget<Text>(find.descendant(of: find.byKey(ValueKey(NodeId(id))), matching: find.byType(Text)))
        .data!;
    expect(name('l_a'), '历史：曝光');
    expect(name('l_two'), '历史：曝光, 对比度');
    expect(name('l_x'), '恢复历史画面');
    expect(name('l_u'), '恢复历史画面');
    expect(name('l_n'), '天空');
    for (final id in ['l_a', 'l_two', 'l_n']) {
      expect(rowIcon(tester, id).icon, Icons.settings_backup_restore_outlined);
    }
    for (final id in ['l_x', 'l_u']) {
      expect((rowIcon(tester, id).icon, rowIcon(tester, id).color), (Icons.warning_amber_rounded, AppColors.warning));
    }
  });

  testWidgets('a narrow panel (340 minus the toolbar) does not overflow in Chinese or English', (tester) async {
    for (final lang in ['zh-CN', 'en-US']) {
      _load(lang);
      await open(
        tester,
        locals: [_restore('l_a', _a), _restore('l_x', _gone)],
        snapshots: {_a: _snap(DateTime.utc(2026), 'exposure,contrast,highlights,shadows')},
        page: const SizedBox(width: 292, child: HistoryRestoreSection()),
      );
      for (final id in ['l_a', 'l_x']) {
        select(NodeId(id));
        await tester.pump();
        expect(tester.takeException(), isNull, reason: '$lang $id');
      }
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });
}
