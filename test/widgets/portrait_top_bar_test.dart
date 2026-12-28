// The bar at the top of the vertical layout, and the filter and multi-select buttons at the right
// end of the filmstrip. Every cell is large enough, its position depends neither on the window nor
// on what is going on, and the preview area does not move. What cannot be used is grayed out. When
// the filmstrip is not shown, filter and multi-select are in the menu.
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:lightkiln/core/keybindings/app_action.dart';
import 'package:lightkiln/core/models/adjustment_params.dart';
import 'package:lightkiln/core/models/export_config.dart';
import 'package:lightkiln/core/models/export_job.dart';
import 'package:lightkiln/core/models/tethered_shot.dart';
import 'package:lightkiln/core/models/v1_document_interop.dart';
import 'package:lightkiln/core/theme/app_theme.dart';
import 'package:lightkiln/render/export/exporter.dart';
import 'package:lightkiln/services/app/update_service.dart';
import 'package:lightkiln/services/camera/camera_controller.dart';
import 'package:lightkiln/services/notifications/tether_notification_service.dart';
import 'package:lightkiln/services/tether/tether_watcher.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/portrait_top_bar.dart';
import 'package:lightkiln/widgets/export/export_queue_panel.dart';
import 'package:lightkiln/widgets/tether/camera_shutter_button.dart';
import 'package:lightkiln/widgets/tether/tether_widgets.dart';

import '../helpers/develop_harness.dart';
import '../helpers/fake_camera.dart';
import '../helpers/translations.dart';

const _phone = Size(360, 780);
const _editing = [Icons.undo, Icons.redo, Icons.compare, Icons.crop, Icons.ios_share_rounded, Icons.more_vert];

Finder _button(IconData icon) =>
    find.descendant(of: find.byType(PortraitTopBar), matching: find.widgetWithIcon(IconButton, icon));

Finder _onStrip(IconData icon) =>
    find.descendant(of: find.byType(ThumbStripActions), matching: find.widgetWithIcon(IconButton, icon));

/// The items of the open menu, including those with a check mark.
final _items = find.byWidgetPredicate((w) => w is PopupMenuItem);

/// The area where [button] can be tapped is exactly [area].
void _expectTapArea(WidgetTester tester, Finder button, Rect area) {
  final target = tester.renderObject(button);
  bool hits(Offset at) => tester.hitTestOnBinding(at).path.any((e) => e.target == target);
  final inside = area.deflate(0.5), outside = area.inflate(0.5);
  for (final at in [inside.topLeft, inside.topRight, inside.bottomLeft, inside.bottomRight]) {
    expect(hits(at), isTrue, reason: 'inside $area: $at');
  }
  for (final at in [outside.topCenter, outside.bottomCenter, outside.centerLeft, outside.centerRight]) {
    expect(hits(at), isFalse, reason: 'outside $area: $at');
  }
}

void main() {
  setUp(() {
    loadTranslations('zh-CN');
    TetherNotificationService.debugDisabled = true;
    addTearDown(() => TetherNotificationService.debugDisabled = false);
  });

  Future<DevelopHarness> portrait(WidgetTester tester, [Size size = _phone]) => DevelopHarness.pump(tester, size: size);

  bool enabled(WidgetTester tester, IconData icon) => tester.widget<IconButton>(_button(icon)).onPressed != null;

  Color? color(WidgetTester tester, Finder button) =>
      IconTheme.of(tester.element(find.descendant(of: button, matching: find.byType(Icon)))).color;

  Color accent(WidgetTester tester) => Theme.of(tester.element(find.byType(PortraitTopBar))).colorScheme.primary;

  testWidgets('iOS cannot connect to a camera, but can watch a folder', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    try {
      final h = await portrait(tester);
      await tester.tap(_button(Icons.more_vert));
      await h.settle();
      expect(find.text('联机拍摄'), findsNothing);
      expect(find.text('文件夹监控'), findsOneWidget);
      await h.finish();
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  Future<void> openMenu(WidgetTester tester, DevelopHarness h) async {
    await tester.tap(_button(Icons.more_vert));
    await h.settle();
  }

  /// The texts in the open menu.
  List<String> menu(WidgetTester tester) => [
    for (final t in tester.widgetList<Text>(find.descendant(of: _items, matching: find.byType(Text)))) t.data!,
  ];

  Future<void> choose(WidgetTester tester, DevelopHarness h, String label) async {
    await tester.tap(find.ancestor(of: find.text(label), matching: _items));
    await h.settle();
  }

  Future<void> closeMenu(WidgetTester tester, DevelopHarness h) async {
    await tester.tapAt(const Offset(20, 700));
    await h.settle();
    expect(_items, findsNothing);
  }

  /// Two edits and one undo, so that both undo and redo have something to do.
  void edit(DevelopHarness h) {
    final doc = h.c.read(documentProvider.notifier);
    for (final exposure in [0.2, 0.4]) {
      doc.apply((d) => d.withV1Global(AdjustmentParams(exposure: exposure)), labelKeys: const ['preset']);
    }
    doc.undo();
  }

  Future<FakeCamera> connect(WidgetTester tester, DevelopHarness h, String model) async {
    final camera = FakeCamera();
    await tester.runAsync(
      () => h.c
          .read(cameraNotifierProvider.notifier)
          .start(
            controller: camera,
            camera: DetectedCamera(model: model, port: 'usb:1'),
            saveFolder: p.dirname(h.a),
          ),
    );
    await h.settle();
    return camera;
  }

  for (final width in [280.0, 320.0, 360.0, 393.0, 412.0, 700.0]) {
    testWidgets('$width wide: three cells on the left and three on the right, 48 high, and 48 wide if there is room; the preview area starts at 60', (tester) async {
      final h = await portrait(tester, Size(width, 800));
      final cell = math.min(48.0, (width - 24) / 6);
      for (final (i, icon) in _editing.indexed) {
        final left = i < 3 ? 12 + i * cell : width - 12 - (6 - i) * cell;
        _expectTapArea(tester, _button(icon), Rect.fromLTWH(left, 6, cell, 48));
      }
      expect((h.rect.topLeft, h.rect.width), (const Offset(12, 60), width - 24));
      await h.finish();
    });
  }

  testWidgets('right end of the filmstrip: two cells, one above the other, each 48 wide and 46 high', (tester) async {
    final h = await portrait(tester);
    final strip = tester.getRect(find.byType(TetherThumbStrip));
    expect((strip.left, strip.right, strip.height), (12, 360 - 12 - 49, 92));
    for (final (i, icon) in [Icons.filter_alt_outlined, Icons.checklist_rounded].indexed) {
      _expectTapArea(tester, _onStrip(icon), Rect.fromLTWH(300, strip.top + 46 * i, 48, 46));
    }
    await h.finish();
  });

  for (final size in const [Size(360, 780), Size(1400, 900)]) {
    testWidgets(
      '${size.width.round()} wide, tooltips: only the name on a phone, with the shortcut on a computer, also after it has changed',
      (tester) async {
        final (undo, redo) = switch (defaultTargetPlatform) {
          TargetPlatform.android => ('撤销', '重做'),
          TargetPlatform.macOS => ('撤销（⌘Z）', '重做（⇧⌘Z）'),
          _ => ('撤销（Ctrl+Z）', '重做（Ctrl+Shift+Z）'),
        };
        String on(String phone, String computer) => defaultTargetPlatform == TargetPlatform.android ? phone : computer;
        final h = await DevelopHarness.pump(tester, size: size);
        void shows(String crop, String compare) {
          for (final tooltip in [undo, redo, crop, '$compare · 点击切换分屏']) {
            expect(find.byTooltip(tooltip), findsOneWidget, reason: tooltip);
          }
        }

        shows(on('裁剪', '裁剪（R）'), on('按住对比原片', r'按住对比原片（\）'));
        final keys = h.c.read(keybindingServiceProvider.notifier);
        await keys.setBinding(AppAction.enterCrop, LogicalKeyboardKey.arrowRight);
        await keys.clearBinding(AppAction.compareHold);
        await h.settle();
        shows(on('裁剪', '裁剪（→）'), '按住对比原片');
        await h.finish();
      },
      variant: const TargetPlatformVariant({TargetPlatform.android, TargetPlatform.windows, TargetPlatform.macOS}),
    );
  }

  testWidgets('tethered, disconnected, cropping, filtered: every button stays in place', (tester) async {
    final h = await portrait(tester);
    List<Rect> now() => [for (final icon in _editing) tester.getRect(_button(icon))];
    final before = now(), preview = h.rect;

    void unmoved() {
      expect(now(), before);
      expect(h.rect, preview);
    }

    h.c.read(shotFilterProvider.notifier).setMinRating(3);
    await h.settle();
    unmoved();
    await tester.tap(_button(Icons.crop));
    await h.settle();
    expect(now(), before);
    // While cropping, the panel below shrinks from 400 to 160 and the preview area grows by as
    // much.
    expect(h.rect, Rect.fromLTRB(preview.left, preview.top, preview.right, preview.bottom + 240));
    h.c.read(cropEditModeProvider.notifier).set(false);

    await connect(tester, h, 'NIKON Z 6_2');
    expect(now(), before);
    expect(h.rect, Rect.fromLTRB(preview.left, preview.top + 64, preview.right, preview.bottom));

    await tester.runAsync(() => stopTethering(h.c));
    await h.settle();
    unmoved();
    await h.finish();
  });

  testWidgets('row for tethering: camera model, shutter and stop; the model flashes on the shutter, and when disconnected there is only one sentence', (tester) async {
    final h = await portrait(tester);
    final camera = await connect(tester, h, 'Sony Alpha-A7r IV (PC Control)');
    final row = find.byType(TetherStatusBar);
    final text = find.descendant(of: row, matching: find.textContaining('Sony Alpha-A7r IV (PC Control)'));
    expect(text, findsOneWidget);
    Color? model() {
      Color? found;
      tester.widget<Text>(text).textSpan!.visitChildren((s) {
        if (s is TextSpan && s.text == 'Sony Alpha-A7r IV (PC Control)') found = s.style?.color;
        return found == null;
      });
      return found;
    }

    final still = model();
    camera.events.add(const CameraTakingShot());
    await tester.pump(const Duration(milliseconds: 50));
    expect(model(), isNot(still));
    await h.until(() => model() == still);

    final buttons = find.descendant(of: row, matching: find.byType(IconButton));
    expect(tester.getRect(buttons.last).right, 360 - 12 - 12);
    await tester.tap(find.byType(CameraShutterButton));
    expect(camera.shots, 1);
    camera.events.add(const CameraLost());
    await h.settle();
    expect(tester.widget<Text>(text).textSpan!.toPlainText(), 'Sony Alpha-A7r IV (PC Control) 已断开，等待重新连接');
    await tester.runAsync(() async {
      await tester.tap(find.byTooltip('停止联机'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await h.settle();
    expect((camera.stops, h.c.read(tetherSessionNotifierProvider)), (1, null));
    await h.finish();
  });

  testWidgets('foldable in portrait: the row for tethering is wide and has the shutter too', (tester) async {
    final h = await portrait(tester, const Size(673, 841));
    final camera = await connect(tester, h, 'NIKON Z 6_2');
    expect(find.textContaining('NIKON Z 6_2 → '), findsOneWidget);
    await tester.tap(find.byType(CameraShutterButton));
    expect(camera.shots, 1);
    await tester.runAsync(() => stopTethering(h.c));
    await h.finish();
  });

  testWidgets('while cropping: nothing else can be tapped, the crop button is lit, and tapping it again changes nothing; the color picker in the menu is disabled', (tester) async {
    final h = await portrait(tester);
    edit(h);
    await h.settle();
    const others = [Icons.undo, Icons.redo, Icons.compare, Icons.ios_share_rounded];
    expect([for (final icon in others) enabled(tester, icon)], everyElement(isTrue));
    expect(color(tester, _button(Icons.crop)), isNot(accent(tester)));

    await tester.tap(_button(Icons.crop));
    await h.settle();
    expect(h.c.read(cropEditModeProvider), isTrue);
    expect([for (final icon in others) enabled(tester, icon)], everyElement(isFalse));
    expect(color(tester, _button(Icons.crop)), accent(tester));
    final press = await tester.startGesture(tester.getCenter(_button(Icons.compare)));
    await tester.pump(const Duration(seconds: 1));
    expect(h.c.read(compareViewModeProvider), CompareViewMode.off);
    await press.up();

    final draft = h.c.read(cropDraftProvider);
    h.c.read(cropDraftProvider.notifier).update(draft.copyWith(straighten: 3));
    await tester.tap(_button(Icons.crop));
    await h.settle();
    expect((h.c.read(cropEditModeProvider), h.c.read(cropDraftProvider).straighten), (true, 3));

    await openMenu(tester, h);
    expect(menu(tester), ['全屏预览', 'AI 调色建议', '取色器', '联机拍摄', '文件夹监控', '设置']);
    await choose(tester, h, '取色器');
    expect(h.c.read(colorPickerModeProvider), isFalse);
    await closeMenu(tester, h);

    // Crop entered by shortcut during multi-select: multi-select is still on after the crop.
    h.c.read(exportSelectionNotifierProvider.notifier).toggleMode();
    await h.settle();
    expect(_button(Icons.close), findsNothing);
    h.c.read(cropEditModeProvider.notifier).set(false);
    await h.settle();
    expect(_button(Icons.close), findsOneWidget);
    await h.finish();
  });

  testWidgets('multi-select: actions that need more photos are disabled, and the buttons do not move; select all takes only what the filter shows; tapping multi-select on the strip again or the cross leaves it', (tester) async {
    final h = await portrait(tester);
    const icons = [Icons.close, Icons.hdr_on, Icons.sync, Icons.ios_share_rounded];
    List<Rect> now() => [for (final icon in icons) tester.getRect(_button(icon))];
    final preview = h.rect;

    await tester.tap(_onStrip(Icons.checklist_rounded));
    await h.settle();
    expect(color(tester, _onStrip(Icons.checklist_rounded)), accent(tester));
    expect(h.rect, preview);
    final before = now();
    for (final (picked, hdr, rest) in [
      (<String>[], false, false),
      ([h.a], false, true),
      ([h.a, h.b], true, true),
    ]) {
      h.c.read(exportSelectionNotifierProvider.notifier).selectAll(picked);
      await h.settle();
      expect(find.text('已选 ${picked.length} 张'), findsOneWidget);
      expect(
        [for (final icon in icons) enabled(tester, icon)],
        [true, hdr, rest, rest],
        reason: '${picked.length} selected',
      );
      expect(now(), before);
    }

    await tester.tap(_button(Icons.deselect));
    await h.settle();
    expect(find.text('已选 0 张'), findsOneWidget);
    await tester.tap(_button(Icons.select_all));
    await h.settle();
    expect(h.c.read(exportSelectionNotifierProvider).selectedPaths, {h.a, h.b});

    // With a filter on, select all takes only the visible photos.
    await tester.tap(_button(Icons.deselect));
    h.c.read(shotsNotifierProvider.notifier).updateRating(h.a, 4);
    h.c.read(shotFilterProvider.notifier).setMinRating(4);
    await h.settle();
    await tester.tap(_button(Icons.select_all));
    await h.settle();
    expect(h.c.read(exportSelectionNotifierProvider).selectedPaths, {h.a});
    expect(_button(Icons.deselect), findsOneWidget);

    bool selecting() => h.c.read(exportSelectionNotifierProvider).multiSelectMode;
    await tester.tap(_onStrip(Icons.checklist_rounded));
    await h.settle();
    expect(selecting(), isFalse);
    await tester.tap(_onStrip(Icons.checklist_rounded));
    await h.settle();
    await tester.tap(_button(Icons.close));
    await h.settle();
    expect(selecting(), isFalse);
    await h.finish();
  });

  testWidgets('filter: the button is lit while it is on; with no match the strip stays and shows a message, and the same button switches the filter back', (tester) async {
    final h = await portrait(tester);
    const text = '没有符合筛选条件的照片';
    final before = tester.getRect(_onStrip(Icons.filter_alt_outlined));
    expect(find.text(text), findsNothing);
    await tester.tap(_onStrip(Icons.filter_alt_outlined));
    await h.settle();
    await choose(tester, h, '★ ≥ 4');
    expect(h.c.read(shotFilterProvider).minRating, 4);
    expect(find.text(text), findsOneWidget);
    expect(tester.getRect(_onStrip(Icons.filter_alt)), before);
    expect(color(tester, _onStrip(Icons.filter_alt)), accent(tester));
    expect(tester.getRect(find.byType(TetherThumbStrip)).size, const Size(287, 92));

    await tester.tap(_onStrip(Icons.filter_alt));
    await h.settle();
    await choose(tester, h, '全部星级');
    expect(h.c.read(shotFilterProvider).isActive, isFalse);
    expect(find.text(text), findsNothing);
    expect(tester.getRect(_onStrip(Icons.filter_alt_outlined)), before);

    for (final (label, flag) in [('仅显示留用', FlagFilter.pickOnly), ('隐藏排除', FlagFilter.rejectHidden)]) {
      await tester.tap(find.byTooltip('筛选'));
      await h.settle();
      await choose(tester, h, label);
      expect(h.c.read(shotFilterProvider).flag, flag);
    }
    await h.finish();
  });

  group('filmstrip not shown', () {
    const inMenu = ['筛选', '多选', '全屏预览', 'AI 调色建议', '取色器', '联机拍摄', '文件夹监控', '设置'];

    Future<void> tapHandle(WidgetTester tester, DevelopHarness h) async {
      await tester.tapAt(Offset(180, tester.getRect(find.byType(TetherThumbStrip)).top - 7));
      await h.settle();
      expect(find.byType(ThumbStripActions), findsNothing);
    }

    testWidgets('collapsed: filter and multi-select are in the menu; multi-select brings the strip back', (tester) async {
      final h = await portrait(tester);
      await openMenu(tester, h);
      expect(menu(tester), inMenu.skip(2));
      await closeMenu(tester, h);

      await tapHandle(tester, h);
      await openMenu(tester, h);
      expect(menu(tester), inMenu);
      final more = tester.getRect(_button(Icons.more_vert));
      await choose(tester, h, '筛选');
      expect(menu(tester).first, '全部星级');
      expect(tester.getRect(_items.first).right, more.right);
      await choose(tester, h, '隐藏排除');
      expect(h.c.read(shotFilterProvider).flag, FlagFilter.rejectHidden);

      await openMenu(tester, h);
      final icon = tester.element(find.byIcon(Icons.filter_alt));
      expect((icon.widget as Icon).color, accent(tester));
      await choose(tester, h, '多选');
      expect(h.c.read(exportSelectionNotifierProvider).multiSelectMode, isTrue);
      expect(find.byType(ThumbStripActions), findsOneWidget);
      await h.finish();
    });

    testWidgets('curve overlay in place of the panel: multi-select closes the overlay first', (tester) async {
      final h = await portrait(tester);
      h.c.read(activeOverlayProvider.notifier).open(const CurveActiveOverlay());
      await h.settle();
      expect(find.byType(ThumbStripActions), findsNothing);
      await openMenu(tester, h);
      expect(menu(tester), inMenu);
      await choose(tester, h, '多选');
      expect(h.c.read(activeOverlayProvider), isA<NoActiveOverlay>());
      expect(find.byType(ThumbStripActions), findsOneWidget);
      await h.finish();
    });

    testWidgets('window too low', (tester) async {
      final h = await portrait(tester, const Size(400, 390));
      expect(find.byType(ThumbStripActions), findsNothing);
      await openMenu(tester, h);
      expect(menu(tester), inMenu);
      await h.finish();
    });
  });

  /// Lays out only this bar and records what is tapped in [calls].
  Future<DevelopHarness> alone(WidgetTester tester, List<String> calls, {bool withStrip = true}) async {
    final h = await portrait(tester);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: h.c,
        child: MaterialApp(
          theme: appTheme(customColorScheme(0xFF888888)),
          home: Scaffold(
            body: PortraitTopBar(
              onExport: () => calls.add('导出'),
              onSync: () => calls.add('同步'),
              onHdrMerge: () => calls.add('HDR'),
              onTetherFolder: () => calls.add('文件夹监控'),
              onTetherCamera: () => calls.add('联机拍摄'),
              onAI: () => calls.add('AI 调色建议'),
              onMultiSelect: withStrip ? null : () => calls.add('多选'),
            ),
          ),
        ),
      ),
    );
    await h.settle();
    return h;
  }

  testWidgets('every button and every menu item does its own thing', (tester) async {
    final calls = <String>[];
    final h = await alone(tester, calls, withStrip: false);
    edit(h);
    await h.settle();
    int step() => h.c.read(documentProvider).index;
    final at = step();
    await tester.tap(_button(Icons.redo));
    expect(step(), at + 1);
    await h.settle();
    await tester.tap(_button(Icons.undo));
    expect(step(), at);

    await tester.tap(_button(Icons.ios_share_rounded));
    for (final label in ['多选', 'AI 调色建议', '联机拍摄', '文件夹监控']) {
      await openMenu(tester, h);
      await choose(tester, h, label);
    }
    expect(calls, ['导出', '多选', 'AI 调色建议', '联机拍摄', '文件夹监控']);
    for (final on in [true, false]) {
      await openMenu(tester, h);
      final icon = tester.widget<Icon>(find.byIcon(Icons.colorize));
      expect(icon.color, on ? isNull : accent(tester));
      await choose(tester, h, '取色器');
      expect(h.c.read(colorPickerModeProvider), on);
    }
    await openMenu(tester, h);
    await choose(tester, h, '全屏预览');
    expect(h.c.read(fullscreenPreviewProvider), isTrue);

    calls.clear();
    h.c.read(exportSelectionNotifierProvider.notifier)
      ..toggleMode()
      ..selectAll([h.a, h.b]);
    await h.settle();
    for (final icon in [Icons.hdr_on, Icons.sync, Icons.ios_share_rounded]) {
      await tester.tap(_button(icon));
    }
    expect(calls, ['HDR', '同步', '导出']);
  });

  testWidgets('export: shows the number of unfinished photos, and a long press opens the queue; the menu has it too while the queue is not empty', (tester) async {
    final h = await alone(tester, []);
    ExportJob job(String id, ExportJobStatus status) => ExportJob(
      id: id,
      inputPath: '/x/$id.jpg',
      displayName: '$id.jpg',
      document: null,
      config: const ExportConfig(
        format: ExportFormat.jpeg,
        jpegQuality: 90,
        filenameTemplate: '{name}',
        outputDir: '/out',
        writeExif: true,
      ),
      seq: 1,
      status: status,
    );
    final badge = find.descendant(of: _button(Icons.ios_share_rounded), matching: find.byType(Badge));
    expect(tester.widget<Badge>(badge).isLabelVisible, isFalse);
    Future<void> queue(List<ExportJob> jobs) async {
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      h.c.read(exportQueueProvider.notifier).state = jobs;
      await h.settle();
    }

    await queue([
      job('a', ExportJobStatus.running),
      job('b', ExportJobStatus.queued),
      job('c', ExportJobStatus.failed),
    ]);
    expect(find.descendant(of: badge, matching: find.text('2')), findsOneWidget);
    await tester.longPress(_button(Icons.ios_share_rounded));
    await h.settle();
    expect(find.byType(ExportQueuePanel), findsOneWidget);
    Navigator.of(tester.element(find.byType(ExportQueuePanel))).pop();
    await h.settle();

    await openMenu(tester, h);
    expect(menu(tester), ['全屏预览', 'AI 调色建议', '取色器', '联机拍摄', '文件夹监控', '导出队列', '2', '设置']);
    await closeMenu(tester, h);
    await queue([job('c', ExportJobStatus.failed)]);
    expect(tester.widget<Badge>(badge).isLabelVisible, isFalse);
    await openMenu(tester, h);
    expect(menu(tester), containsAllInOrder(['文件夹监控', '导出队列', '设置']));
    await choose(tester, h, '导出队列');
    expect(find.byType(ExportQueuePanel), findsOneWidget);
  });

  testWidgets('update to look at: one dot on the menu and on the settings; without an open photo the home page shows it, and there is no mark', (tester) async {
    final h = await alone(tester, []);
    const info = UpdateInfo(
      latestVersion: '9.0.0',
      tagName: 'v9.0.0',
      releaseUrl: 'https://example.com',
      body: '',
      assets: [],
      hasUpdate: true,
    );
    bool dot(IconData icon) =>
        tester.widget<Badge>(find.ancestor(of: find.byIcon(icon), matching: find.byType(Badge)).first).isLabelVisible;
    for (final (state, on) in [(const UpdateNone(), false), (const UpdateFound(info, null, installs: false), true)]) {
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      h.c.read(updateProvider.notifier).state = state;
      await h.settle();
      expect(dot(Icons.more_vert), on);
      await openMenu(tester, h);
      expect(dot(Icons.settings_outlined), on);
      await closeMenu(tester, h);
    }
  });

  testWidgets('no photo open: tethering and folder watching on the left, settings on the right; the left is empty while tethered', (tester) async {
    final h = await portrait(tester);
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    h.c.read(shotsNotifierProvider.notifier).state = const <TetheredShot>[];
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    h.c.read(imageNotifierProvider.notifier).state = const AsyncData(null);
    await h.settle();
    final all = find.descendant(of: find.byType(PortraitTopBar), matching: find.byType(IconButton));
    expect(all, findsNWidgets(3));
    _expectTapArea(tester, _button(Icons.photo_camera_outlined), const Rect.fromLTWH(12, 6, 48, 48));
    _expectTapArea(tester, _button(Icons.cable_rounded), const Rect.fromLTWH(60, 6, 48, 48));
    _expectTapArea(tester, _button(Icons.settings_outlined), const Rect.fromLTWH(300, 6, 48, 48));
    expect(h.rect.topLeft, const Offset(12, 60));

    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    h.c.read(tetherSessionNotifierProvider.notifier).state = TetherSession(
      watcher: TetherWatcher('/x'),
      watchPath: '/x',
    );
    await h.settle();
    expect(all, findsOneWidget);
    expect(_button(Icons.settings_outlined), findsOneWidget);
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    h.c.read(tetherSessionNotifierProvider.notifier).state = null;
    await h.finish();
  });
}
