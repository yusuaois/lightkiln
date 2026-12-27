// Lays out every page in every window size, in Chinese and English, at three system font sizes.
// Nothing may extend outside its box (Flutter reports "overflowed"). On the develop, compare and
// crop pages, the photo must also keep a minimum size: a layout can fit and still leave it too
// small to use.
import 'dart:async';

import 'package:easy_localization/easy_localization.dart' hide TextDirection;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/models/adjustment_params.dart';
import 'package:e4pix/core/models/export_config.dart';
import 'package:e4pix/core/models/export_job.dart';
import 'package:e4pix/core/models/hsl_bands.dart';
import 'package:e4pix/core/models/lens_correction_params.dart';
import 'package:e4pix/core/models/perspective_params.dart';
import 'package:e4pix/core/models/tethered_shot.dart';
import 'package:e4pix/core/models/v1_document_interop.dart';
import 'package:e4pix/core/models/watermark_config.dart';
import 'package:e4pix/render/export/exporter.dart';
import 'package:e4pix/retouch/retouch_tool_state.dart';
import 'package:e4pix/screens/develop_screen.dart';
import 'package:e4pix/screens/keybinding_settings_screen.dart';
import 'package:e4pix/screens/settings_screen.dart';
import 'package:e4pix/services/ai/ai_color_service.dart';
import 'package:e4pix/services/lut/lut_library.dart';
import 'package:e4pix/services/tether/tether_watcher.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/ai/ai_settings_dialog.dart';
import 'package:e4pix/widgets/ai/ai_suggestion_dialog.dart';
import 'package:e4pix/widgets/develop/horizontal_adjustment_panel.dart';
import 'package:e4pix/widgets/develop/sections/history_panel_sheet.dart';
import 'package:e4pix/widgets/develop/sections/preset/preset_section.dart';
import 'package:e4pix/widgets/develop/vertical_adjustment_panel.dart';
import 'package:e4pix/widgets/export/export_dialog.dart';
import 'package:e4pix/widgets/export/export_queue_panel.dart';
import 'package:e4pix/widgets/preview/crop_overlay.dart';
import 'package:e4pix/widgets/preview/preview_area.dart';

import '../helpers/develop_harness.dart';
import '../helpers/doc_v2_samples.dart';
import '../helpers/fake_camera.dart';
import '../helpers/plain_text.dart';
import '../helpers/translations.dart';

const _phone = Size(360, 780), _phoneFlat = Size(780, 360), _desktop = Size(1280, 720), _smallWindow = Size(400, 520);
const _sizes = [
  _phone,
  _phoneFlat,
  Size(673, 841),
  Size(834, 1194),
  Size(1194, 834),
  _desktop,
  Size(1920, 1080),
  _smallWindow,
];
const _windows = [_desktop, Size(1920, 1080), _smallWindow];
const _scales = [1.0, 1.3, 2.0];

/// Smallest short side of the main picture.
const _leastSide = 120.0;

NodeId _id(String s) => NodeId(s);

typedef _Setup = void Function(ProviderContainer c);

/// Lays out one page inside the real develop screen, or inside the page [home].
class _Bench {
  _Bench(this.t, this.c);
  final WidgetTester t;
  final ProviderContainer c;
  GlobalKey<NavigatorState> nav = GlobalKey();
  final found = <String>{};
  String where = '';

  /// Lays out the develop screen, runs [body], and then checks whether anything overflowed.
  static Future<void> run(WidgetTester t, String lang, Future<void> Function(_Bench b) body) async {
    if (!await loadPlainFonts(t)) return;
    PackageInfo.setMockInitialValues(
      appName: 'e4pix',
      packageName: 'e4pix',
      version: '3.0.0',
      buildNumber: '1',
      buildSignature: '',
    );
    const storage = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(storage, (_) async => null);
    addTearDown(() => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(storage, null));
    loadTranslations(lang);
    final h = await DevelopHarness.pump(t);
    // Treat the super-resolution speed as measured.
    h.c.read(srPaceProvider.notifier).set(100);
    final b = _Bench(t, h.c).._fill();
    final report = FlutterError.onError;
    FlutterError.onError = (d) {
      final text = d.exceptionAsString();
      if (!text.contains('overflowed')) return report?.call(d);
      final at = RegExp(r'lib/\S+?\.dart:\d+').firstMatch('$d')?[0];
      b.found.add('${b.where}：$at ${text.split('\n').first}');
    };
    try {
      await body(b);
    } finally {
      FlutterError.onError = report;
      t.platformDispatcher.clearTextScaleFactorTestValue();
      t.view.resetViewInsets();
    }
    expect(b.found, isEmpty);
  }

  void _fill() {
    const n = AdjustmentParams.neutral;
    // ignore_for_file: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    c.read(presetNotifierProvider.notifier).state = const AsyncData([
      Preset(id: 'original', name: 'Original', params: n, isBuiltin: true, resetsAll: true),
      Preset(id: 'a.xmp', name: 'Cinematic Teal Orange', params: n, isBuiltin: true),
      Preset(id: 'b.xmp', name: '名字很长的一个自己存的预设', params: n),
    ]);
    c.read(lutLibraryNotifierProvider.notifier).state = const AsyncData([
      LutEntry(filePath: '/l/a.cube', name: 'Kodak 2383 D65 Print Film Emulation Very Long', ext: '.cube'),
    ]);
    final shots = c.read(shotsNotifierProvider);
    c.read(shotsNotifierProvider.notifier).state = [
      ...shots,
      for (var i = 0; i < 20; i++)
        TetheredShot(
          path: '/photos/$i.RW2',
          filename: i == 0 ? 'a very long file name from the wedding in November edited v2.RW2' : 'P1022$i.RW2',
          detectedAt: DateTime(2026),
          error: 'x',
          rating: i % 6,
        ),
    ];
  }

  /// Resets the document and all tools to their untouched state.
  void clear() {
    c.read(strokeSelectionProvider.notifier).close();
    c.read(selectedLocalIdProvider.notifier).set(null);
    c.read(brushSettingsProvider.notifier)
      ..setMode(BrushMode.paint)
      ..setAutoMask(false);
    c.read(historyPanelProvider.notifier).clearBrushSource();
    edit((d) => EditDocument(source: d.source, revision: d.revision + 1));
  }

  void edit(EditDocument Function(EditDocument d) f) =>
      c.read(documentProvider.notifier).apply(f, labelKeys: const ['local']);

  Future<void> settle() async {
    for (var i = 0; i < 4; i++) {
      await t.pump(const Duration(milliseconds: 120));
    }
  }

  void _window(Size size, double scale, {double keyboard = 0}) {
    t.view.physicalSize = size * t.view.devicePixelRatio;
    t.view.viewInsets = FakeViewPadding(bottom: keyboard * t.view.devicePixelRatio);
    t.platformDispatcher.textScaleFactorTestValue = scale;
  }

  Future<void> _mount(Widget home) => t.pumpWidget(
    UncontrolledProviderScope(
      container: c,
      child: MaterialApp(
        key: UniqueKey(),
        // A new one each time. With the old one, whatever was open last time would still be there.
        navigatorKey: nav = GlobalKey(),
        theme: plainFontTheme(),
        builder: (_, child) => plainFontText(child!),
        home: home,
      ),
    ),
  );

  /// One page in every size and at every font scale. [act] runs after the layout (opens a menu or a
  /// dialog), and each combination is then laid out from scratch. Without it, only the window and
  /// the font size change after the first layout. With [keyboard], phones are repeated with the
  /// keyboard open. [picture] is the main picture of the page and the smallest share of the window
  /// area it may take; its short side must be at least [_leastSide].
  Future<void> page(
    String name,
    Widget home, {
    _Setup? setup,
    Future<void> Function()? act,
    List<Size> sizes = _sizes,
    bool keyboard = false,
    (Finder, double)? picture,
  }) async {
    // Phones and tablets use the touch sizes, windows the mouse sizes.
    for (final (platform, group) in [
      (
        TargetPlatform.android,
        [
          for (final s in sizes)
            if (!_windows.contains(s)) s,
        ],
      ),
      (
        TargetPlatform.windows,
        [
          for (final s in sizes)
            if (_windows.contains(s)) s,
        ],
      ),
    ]) {
      debugDefaultTargetPlatformOverride = platform;
      try {
        var mounted = false;
        for (final size in group) {
          for (final scale in _scales) {
            for (final raised in [
              0.0,
              if (keyboard && size == _phone) 300.0,
              if (keyboard && size == _phoneFlat) 200.0,
            ]) {
              where = '$name ${size.width.toInt()}×${size.height.toInt()} 字号 $scale${raised > 0 ? ' 开着键盘' : ''}';
              _window(size, scale, keyboard: raised);
              if (act != null || !mounted) {
                clear();
                setup?.call(c);
                await _mount(home);
                mounted = true;
              }
              await settle();
              if (act != null) {
                await act();
                await settle();
              }
              if (picture case (final at, final share)?) {
                final r = t.getSize(at);
                if (r.shortestSide < _leastSide || r.width * r.height < share * size.width * size.height) {
                  found.add('$where：主画面只有 ${r.width.round()}×${r.height.round()}');
                }
              }
            }
          }
        }
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    }
  }
}

final _brush = BrushComponent(
  id: _id('brush'),
  refine: const EdgeRefine(),
  strokes: [
    strokeOf('stroke', const [Vec2(500, 500), Vec2(900, 700)], radius: 80),
  ],
);

/// Selects a local adjustment with the components [parts] and selects the last of them.
_Setup _local(List<MaskComponent> parts, {BrushMode mode = BrushMode.paint, bool autoMask = false}) => (c) {
  c
      .read(documentProvider.notifier)
      .apply(
        (d) => d.copyWith(
          locals: [
            localOf('a', parts, const {'exposure': 0.5, 'temperature': 20.0}),
          ],
        ),
        labelKeys: const ['local'],
      );
  c.read(selectedLocalIdProvider.notifier).set(_id('a'));
  if (parts.last is! UnknownComponent) c.read(selectedComponentIdProvider.notifier).set(parts.last.id);
  c.read(brushSettingsProvider.notifier)
    ..setMode(mode)
    ..setAutoMask(autoMask);
};

_Setup _global(AdjustmentParams p) =>
    (c) => c.read(documentProvider.notifier).apply((d) => d.withV1Global(p), labelKeys: const ['preset']);

_Setup _watermark(WatermarkConfig w) =>
    (c) => c.read(watermarkConfigProvider.notifier).set(w);

void _fromHistory(ProviderContainer c) => c.read(historyPanelProvider.notifier).selectBrushSource(0);

/// Every page of the edit panel, and some states that show additional controls.
final _panels = <(String, DevelopTool, _Setup)>[
  ('光照', DevelopTool.light, _global(const AdjustmentParams(exposure: -1.25, contrast: 100, highlights: -100))),
  ('色彩', DevelopTool.color, _global(const AdjustmentParams(temperature: 12000, tint: -100, vibrance: 100))),
  ('曲线', DevelopTool.curve, (_) {}),
  ('HSL', DevelopTool.hsl, _global(AdjustmentParams(hsl: HslBands.neutral.setHue(0, -100)))),
  ('LUT 不见了', DevelopTool.lut, _global(const AdjustmentParams(lutNameA: 'Missing Film Look With A Very Long Name'))),
  ('LUT', DevelopTool.lut, _global(const AdjustmentParams(lutNameA: 'Kodak 2383 D65 Print Film Emulation Very Long'))),
  ('细节', DevelopTool.detail, _global(const AdjustmentParams(sharpenAmount: 100, denoiseLuma: 30))),
  ('预设', DevelopTool.preset, (_) {}),
  (
    '镜头',
    DevelopTool.lens,
    _global(
      const AdjustmentParams(
        lensCorrection: LensCorrectionParams(enabled: true, distortionEnabled: true, vignettingEnabled: true),
        perspective: PerspectiveParams(topLeftX: 0.05),
      ),
    ),
  ),
  ('超分辨率', DevelopTool.sr, _global(const AdjustmentParams(srEnabled: true))),
  ('水印', DevelopTool.watermark, _watermark(const WatermarkConfig(enabled: true, showExif: true))),
  (
    '水印：自己写字',
    DevelopTool.watermark,
    _watermark(
      const WatermarkConfig(enabled: true, showExif: true, exifMode: ExifMode.custom, customExifText: 'Shot on S5'),
    ),
  ),
  ('局部：空的', DevelopTool.local, (_) {}),
  (
    '局部：渐变',
    DevelopTool.local,
    _local([
      LinearGradientComponent(id: _id('linear'), start: const Vec2(100, 100), end: const Vec2(3000, 3000)),
      RadialGradientComponent(id: _id('radial'), center: const Vec2(3000, 2000), rx: 900, ry: 600),
    ]),
  ),
  ('局部：画笔', DevelopTool.local, _local([_brush], autoMask: true)),
  ('局部：智能', DevelopTool.local, _local([_brush], mode: BrushMode.wand)),
  ('局部：主体', DevelopTool.local, _local([_brush], mode: BrushMode.subject)),
  (
    '局部：选中一笔',
    DevelopTool.local,
    (c) {
      _local([_brush])(c);
      c.read(strokeSelectionProvider.notifier).select(_brush.id, _id('stroke'));
    },
  ),
  (
    '局部：亮度',
    DevelopTool.local,
    _local([_brush, LuminanceRangeComponent(id: _id('lum'), curve: const LumCustomCurve(lo: 0.2, hi: 0.8))]),
  ),
  (
    '局部：颜色',
    DevelopTool.local,
    _local([
      ColorRangeComponent(
        id: _id('color'),
        samples: const [
          [.1, .2, .3],
          [.5, .6, .3],
          [.8, .2, .3],
          [.9, .9, .3],
        ],
      ),
    ]),
  ),
  ('仿制图章', DevelopTool.spotRemove, (_) {}),
  ('修复画笔', DevelopTool.healing, (c) => c.read(retouchToolProvider.notifier).setSource(const Vec2(500, 500))),
  ('污点修复', DevelopTool.spotHeal, (_) {}),
  ('历史记录画笔', DevelopTool.historyBrush, _fromHistory),
  ('加深减淡', DevelopTool.dodgeBurn, (_) {}),
  ('海绵', DevelopTool.sponge, (_) {}),
  ('恢复历史画面', DevelopTool.historyRestore, _fromHistory),
];

class _SidePanel extends ConsumerWidget {
  const _SidePanel();

  @override
  Widget build(BuildContext context, WidgetRef ref) => Scaffold(
    body: HorizontalAdjustmentPanel(
      params: ref.watch(documentProvider.select((s) => s.doc?.v1Global)) ?? AdjustmentParams.neutral,
      onChanged: (_) {},
      onCurveDone: () {},
    ),
  );
}

class _Empty extends ConsumerWidget {
  const _Empty();

  static late WidgetRef ref;

  @override
  Widget build(BuildContext context, WidgetRef r) {
    ref = r;
    return const Scaffold(body: SizedBox.expand());
  }
}

final _suggestion = AIColorSuggestion(
  mood: 'Warm golden hour portrait',
  reasoning: 'The image is slightly underexposed with a cool cast. ' * 3,
  raw: const {'exposure': 0.35, 'temperature': 6200, 'highlights': -35, 'vibrance': 15},
  hslRaw: const {
    'red': {'h': 5, 's': -10, 'l': 0},
  },
);

void main() {
  for (final lang in ['zh-CN', 'en-US']) {
    // The width of the panel does not depend on the window. The one at the bottom is tightest on
    // the narrowest phone, and the one at the side has a single width.
    testWidgets(
      '$lang：编辑面板',
      (t) => _Bench.run(t, lang, (b) async {
        await b.c.read(penSeenProvider.notifier).mark();
        b.c.read(pressureOptionsProvider.notifier)
          ..setSize(true)
          ..setFlow(true);
        for (final (side, width, home) in [
          ('下方', 336.0, Scaffold(body: VerticalAdjustmentPanel(onChanged: (_) {}))),
          ('侧边', 340.0, const _SidePanel()),
        ]) {
          for (final scale in _scales) {
            b.clear();
            b._window(Size(width, 1500), scale);
            await b._mount(home);
            for (final (name, tool, setup) in _panels) {
              b.where = '$side $name 字号 $scale';
              b.clear();
              b.c.read(developToolProvider.notifier).set(tool);
              setup(b.c);
              await b.settle();
            }
          }
        }
      }),
    );

    testWidgets(
      '$lang：开发页和设置页',
      (t) => _Bench.run(t, lang, (b) async {
        final c = b.c;
        const develop = DevelopScreen();
        Future<void> tap(IconData icon) async {
          final f = find.byIcon(icon);
          if (f.evaluate().isNotEmpty) await t.tap(f.first, warnIfMissed: false);
        }

        // The shares are a little below the smallest ones at present.
        await b.page('开发页', develop, picture: (find.byType(PreviewArea), 0.2));
        c.read(compareViewModeProvider.notifier).toggleSplit();
        await b.page('对比', develop, picture: (find.byType(PreviewArea), 0.2));
        c.read(compareViewModeProvider.notifier).turnOff();
        await b.page(
          '局部',
          develop,
          setup: (c) {
            c.read(developToolProvider.notifier).set(DevelopTool.local);
            _local([_brush])(c);
          },
        );
        c.read(developToolProvider.notifier).set(DevelopTool.light);
        await b.page('更多菜单', develop, act: () => tap(Icons.more_vert), sizes: const [_phone, _phoneFlat, _smallWindow]);
        await b.page('筛选菜单', develop, act: () => t.tap(find.byTooltip(tr('filter'))), sizes: const [_phone, _desktop]);
        await b.page(
          '历史',
          develop,
          sizes: const [_phone, _phoneFlat, _desktop],
          act: () async {
            final at = t.element(find.byType(DevelopScreen));
            unawaited(showHistoryPanelSheet(at, at as WidgetRef));
          },
        );

        c.read(exportSelectionNotifierProvider.notifier)
          ..toggleMode()
          ..selectAll(c.read(shotsNotifierProvider).map((s) => s.path));
        await b.page('多选', develop);
        c.read(exportSelectionNotifierProvider.notifier).toggleMode();

        c.read(cropEditModeProvider.notifier).set(true);
        // While cropping, the photo itself is measured, which is 3:2 landscape.
        await b.page('裁剪', develop, picture: (find.byType(CropOverlay), 0.1));
        c.read(cropEditModeProvider.notifier).set(false);

        final tether = c.read(tetherSessionNotifierProvider.notifier);
        tether.state = TetherSession(
          watcher: TetherWatcher('/x'),
          watchPath: r'C:\Pictures\Tether\2026-12-26 Studio',
          lastShotAt: DateTime.now().subtract(const Duration(minutes: 42)),
        );
        await b.page('联机', develop);
        final camera = c.read(cameraNotifierProvider.notifier);
        for (final isWaiting in [false, true]) {
          camera.state = CameraState(
            controller: FakeCamera(),
            modelName: 'Panasonic Lumix DC-S5M2X',
            isWaiting: isWaiting,
          );
          await b.page(isWaiting ? '等相机回来' : '联机拍摄', develop);
        }
        camera.state = const CameraState();
        tether.state = null;

        await b.page('设置', const SettingsScreen());
        await b.page(
          '快捷键',
          const KeybindingSettingsScreen(),
          sizes: const [_phone, _phoneFlat, _desktop, _smallWindow],
        );

        c.read(shotsNotifierProvider.notifier).state = const [];
        (c.read(imageNotifierProvider.notifier) as dynamic).state = const AsyncData<DecodedImageState?>(null);
        await b.page('没有照片', develop);
      }),
    );

    testWidgets(
      '$lang：对话框',
      (t) => _Bench.run(t, lang, (b) async {
        final c = b.c;
        const sizes = [_phone, _phoneFlat, _desktop];
        Future<void> dialog(String name, FutureOr<Object?> Function(BuildContext at) open, {bool keyboard = false}) =>
            b.page(
              name,
              const _Empty(),
              sizes: sizes,
              keyboard: keyboard,
              act: () async {
                unawaited(Future.sync(() => open(b.nav.currentContext!)));
              },
            );
        Future<void> show(BuildContext at, Widget w) => showDialog<void>(context: at, builder: (_) => w);

        final task = c.read(exportTasksProvider).first;
        final sr = ExportTask(
          path: task.path,
          filename: 'x.JPG',
          document: c.read(documentProvider).doc!.withV1Global(const AdjustmentParams(srEnabled: true)),
        );
        await dialog(
          '导出一张',
          keyboard: true,
          (at) => showExportDialog(
            at,
            tasks: [task],
            initialFormat: ExportFormat.jpeg,
            initialQuality: 92,
            initialTemplate: '{name}_edit',
          ),
        );
        await dialog(
          '批量导出',
          keyboard: true,
          (at) => showExportDialog(
            at,
            tasks: List.filled(12, sr),
            initialFormat: ExportFormat.png,
            initialQuality: 92,
            initialTemplate: 'x',
            withWatermark: true,
          ),
        );
        await dialog('AI 设置', keyboard: true, (at) => show(at, const AISettingsDialog()));
        for (final s in [null, _suggestion]) {
          await dialog(
            s == null ? '请求建议' : '建议',
            keyboard: s == null,
            (at) => show(
              at,
              AISuggestionDialog(
                currentParams: AdjustmentParams.neutral,
                renderPreviewToFile: () => Completer<String>().future,
                initialSuggestion: s,
              ),
            ),
          );
        }
        final presets = c.read(presetNotifierProvider);
        await dialog('存预设', keyboard: true, (at) => showSavePresetDialog(at, c.read(presetNotifierProvider.notifier)));
        await dialog('预设的菜单', (at) => showPresetOptions(at, _Empty.ref, presets.value!.last));

        ExportJob job(ExportJobStatus status, {String name = 'P1022345.RW2'}) => ExportJob(
          id: status.name,
          inputPath: '/x/$name',
          displayName: name,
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
          progress: 0.4,
          stage: tr('exportSuperRes'),
          error: status == ExportJobStatus.failed ? tr('exportEditsUnreadable') : null,
          outputPath: '/storage/emulated/0/Pictures/e4pix/P1022345_edit_1.jpg',
        );
        c.read(exportQueueProvider.notifier).state = [for (final s in ExportJobStatus.values) job(s)];
        await dialog('导出队列', (at) => showExportQueue(at));
      }),
    );
  }
}
