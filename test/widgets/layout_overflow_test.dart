// Lays out every page in every window size, in Chinese and English, at three system font sizes.
// Nothing may extend outside its box (Flutter reports "overflowed"). On the develop, compare and
// crop pages, the photo must also keep a minimum size: a layout can fit and still leave it too
// small to use.
import 'dart:async';
import 'dart:io';

import 'package:easy_localization/easy_localization.dart' hide TextDirection;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:permission_handler/permission_handler.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/models/adjustment_params.dart';
import 'package:lightkiln/core/models/export_config.dart';
import 'package:lightkiln/core/models/export_job.dart';
import 'package:lightkiln/core/models/hsl_bands.dart';
import 'package:lightkiln/core/models/lens_correction_params.dart';
import 'package:lightkiln/core/models/perspective_params.dart';
import 'package:lightkiln/core/models/tethered_shot.dart';
import 'package:lightkiln/core/models/v1_document_interop.dart';
import 'package:lightkiln/core/models/watermark_config.dart';
import 'package:lightkiln/render/export/exporter.dart';
import 'package:lightkiln/retouch/retouch_tool_state.dart';
import 'package:lightkiln/screens/debug_log_screen.dart';
import 'package:lightkiln/screens/develop_screen.dart';
import 'package:lightkiln/screens/feedback_screen.dart';
import 'package:lightkiln/screens/keybinding_settings_screen.dart';
import 'package:lightkiln/screens/photo_picker_screen.dart';
import 'package:lightkiln/screens/settings_screen.dart';
import 'package:lightkiln/services/ai/ai_color_service.dart';
import 'package:lightkiln/services/ai/ai_providers.dart';
import 'package:lightkiln/services/ai/ai_settings.dart';
import 'package:lightkiln/services/debug/debug_log_service.dart';
import 'package:lightkiln/services/lut/lut_library.dart';
import 'package:lightkiln/services/tether/tether_watcher.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/ai/ai_model_dialog.dart';
import 'package:lightkiln/widgets/ai/ai_settings_dialog.dart';
import 'package:lightkiln/widgets/ai/ai_suggestion_dialog.dart';
import 'package:lightkiln/widgets/app/window_frame.dart';
import 'package:lightkiln/widgets/develop/horizontal_adjustment_panel.dart';
import 'package:lightkiln/widgets/develop/sections/history_panel_sheet.dart';
import 'package:lightkiln/widgets/develop/sections/preset/preset_section.dart';
import 'package:lightkiln/widgets/develop/vertical_adjustment_panel.dart';
import 'package:lightkiln/widgets/export/export_dialog.dart';
import 'package:lightkiln/widgets/export/export_queue_panel.dart';
import 'package:lightkiln/widgets/preview/preview_area.dart';
import 'package:lightkiln/widgets/settings/icon_style_tile.dart';
import 'package:lightkiln/widgets/tour/tour.dart';
import 'package:lightkiln/widgets/tour/tour_steps.dart';

import '../helpers/develop_harness.dart';
import '../helpers/doc_v2_samples.dart';
import '../helpers/fake_camera.dart';
import '../helpers/fake_permissions.dart';
import '../helpers/fake_photo_index.dart';
import '../helpers/fake_window.dart';
import '../helpers/plain_text.dart';
import '../helpers/temp_dir.dart';
import '../helpers/translations.dart';

const _phone = Size(360, 780), _phoneFlat = Size(780, 360), _desktop = Size(1280, 720), _smallWindow = Size(400, 550);

/// A window snapped into a quarter of a Full HD screen, lower than the user can drag it.
const _quarter = Size(960, 516);
const _sizes = [
  _phone,
  _phoneFlat,
  Size(673, 841),
  Size(834, 1194),
  Size(1194, 834),
  _desktop,
  Size(1920, 1080),
  _smallWindow,
  _quarter,
];
const _windows = [_desktop, Size(1920, 1080), _smallWindow, _quarter];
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
      appName: 'Lightkiln',
      packageName: 'lightkiln',
      version: '3.0.0',
      buildNumber: '1',
      buildSignature: '',
    );
    const storage = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(storage, (_) async => null);
    addTearDown(() => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(storage, null));
    loadTranslations(lang);
    final h = await DevelopHarness.pump(t);
    // For the title bar, which [page] turns on in windows.
    FakeWindow(t);
    // Treat the super-resolution speed as measured.
    h.c.read(srPaceProvider.notifier).set(100);
    final b = _Bench(t, h.c).._fill();
    final report = FlutterError.onError;
    FlutterError.onError = (d) {
      final text = d.exceptionAsString();
      if (!text.contains('overflowed')) return report?.call(d);
      final at = RegExp(r'lib/\S+?\.dart:\d+').firstMatch('$d')?[0];
      b.found.add('${b.where}: $at ${text.split('\n').first}');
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

  /// Puts the cursor into each text field. The keyboard starts at [bottom].
  Future<void> _type(double bottom) async {
    final fields = find.byType(EditableText);
    for (var i = 0; i < fields.evaluate().length; i++) {
      final field = t.state<EditableTextState>(fields.at(i));
      field.widget.focusNode.requestFocus();
      await settle();
      final editable = field.renderEditable;
      final line = editable.getLocalRectForCaret(field.textEditingValue.selection.extent);
      final list = Scrollable.maybeOf(field.context);
      final shown = list == null ? Offset.zero & Size.infinite : t.getRect(find.byWidget(list.widget));
      final (top, end) = (editable.localToGlobal(line.topLeft).dy, editable.localToGlobal(line.bottomLeft).dy);
      if (top < shown.top || end > shown.bottom || end > bottom) found.add('$where: text field ${i + 1} is not visible');
    }
  }

  Future<void> _mount(Widget home) => t.pumpWidget(
    UncontrolledProviderScope(
      container: c,
      child: MaterialApp(
        key: UniqueKey(),
        // A new one each time. With the old one, whatever was open last time would still be there.
        navigatorKey: nav = GlobalKey(),
        theme: plainFontTheme(),
        navigatorObservers: [WindowFrame.observer],
        builder: (_, child) => plainFontText(WindowFrame(child: child!)),
        home: home,
      ),
    ),
  );

  /// One page in every size and at every font scale. [act] runs after the layout (opens a menu or a
  /// dialog), and each combination is then laid out from scratch. Without it, only the window and
  /// the font size change after the first layout. With [keyboard], phones are repeated with the
  /// keyboard open, and the line being typed must be visible in every text field. [picture] is the
  /// main picture of the page and the smallest share of the window area it may take; its short side
  /// must be at least [_leastSide].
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
      c.read(windowFrameProvider.notifier).state = WindowFrameState(isCustom: platform == TargetPlatform.windows);
      try {
        var mounted = false;
        for (final size in group) {
          for (final scale in _scales) {
            for (final raised in [
              0.0,
              if (keyboard && size == _phone) 300.0,
              if (keyboard && size == _phoneFlat) 265.0,
            ]) {
              where = '$name ${size.width.toInt()}×${size.height.toInt()} font scale $scale${raised > 0 ? ' with keyboard' : ''}';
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
              if (raised > 0) await _type(size.height - raised);
              if (picture case (final at, final share)?) {
                final r = t.getSize(at);
                if (r.shortestSide < _leastSide || r.width * r.height < share * size.width * size.height) {
                  found.add('$where: the main picture is only ${r.width.round()}×${r.height.round()}');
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

const _model = AIModelOption('some-vendor/a-model-9.5-vision-235b-instruct-2026-12-27:free', 'Some Vendor: A Model 9.5 Vision');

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
  ('light', DevelopTool.light, _global(const AdjustmentParams(exposure: -1.25, contrast: 100, highlights: -100))),
  ('color', DevelopTool.color, _global(const AdjustmentParams(temperature: 12000, tint: -100, vibrance: 100))),
  ('curve', DevelopTool.curve, (_) {}),
  ('HSL', DevelopTool.hsl, _global(AdjustmentParams(hsl: HslBands.neutral.setHue(0, -100)))),
  ('LUT missing', DevelopTool.lut, _global(const AdjustmentParams(lutNameA: 'Missing Film Look With A Very Long Name'))),
  ('LUT', DevelopTool.lut, _global(const AdjustmentParams(lutNameA: 'Kodak 2383 D65 Print Film Emulation Very Long'))),
  ('detail', DevelopTool.detail, _global(const AdjustmentParams(sharpenAmount: 100, denoiseLuma: 30))),
  ('presets', DevelopTool.preset, (_) {}),
  (
    'lens',
    DevelopTool.lens,
    _global(
      const AdjustmentParams(
        lensCorrection: LensCorrectionParams(enabled: true, distortionEnabled: true, vignettingEnabled: true),
        perspective: PerspectiveParams(topLeftX: 0.05),
      ),
    ),
  ),
  ('super resolution', DevelopTool.sr, _global(const AdjustmentParams(srEnabled: true))),
  ('watermark', DevelopTool.watermark, _watermark(const WatermarkConfig(enabled: true, showExif: true))),
  (
    'watermark: custom text',
    DevelopTool.watermark,
    _watermark(
      const WatermarkConfig(enabled: true, showExif: true, exifMode: ExifMode.custom, customExifText: 'Shot on S5'),
    ),
  ),
  ('local: empty', DevelopTool.local, (_) {}),
  (
    'local: gradient',
    DevelopTool.local,
    _local([
      LinearGradientComponent(id: _id('linear'), start: const Vec2(100, 100), end: const Vec2(3000, 3000)),
      RadialGradientComponent(id: _id('radial'), center: const Vec2(3000, 2000), rx: 900, ry: 600),
    ]),
  ),
  ('local: brush', DevelopTool.local, _local([_brush], autoMask: true)),
  ('local: smart', DevelopTool.local, _local([_brush], mode: BrushMode.wand)),
  ('local: subject', DevelopTool.local, _local([_brush], mode: BrushMode.subject)),
  (
    'local: stroke selected',
    DevelopTool.local,
    (c) {
      _local([_brush])(c);
      c.read(strokeSelectionProvider.notifier).select(_brush.id, _id('stroke'));
    },
  ),
  (
    'local: luminance',
    DevelopTool.local,
    _local([_brush, LuminanceRangeComponent(id: _id('lum'), curve: const LumCustomCurve(lo: 0.2, hi: 0.8))]),
  ),
  (
    'local: color',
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
  ('clone stamp', DevelopTool.spotRemove, (_) {}),
  ('healing brush', DevelopTool.healing, (c) => c.read(retouchToolProvider.notifier).setSource(const Vec2(500, 500))),
  ('spot heal', DevelopTool.spotHeal, (_) {}),
  ('history brush', DevelopTool.historyBrush, _fromHistory),
  ('dodge / burn', DevelopTool.dodgeBurn, (_) {}),
  ('sponge', DevelopTool.sponge, (_) {}),
  ('history restore', DevelopTool.historyRestore, _fromHistory),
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
      '$lang: edit panel',
      (t) => _Bench.run(t, lang, (b) async {
        await b.c.read(penSeenProvider.notifier).mark();
        b.c.read(pressureOptionsProvider.notifier)
          ..setSize(true)
          ..setFlow(true);
        for (final (side, width, home) in [
          ('below', 336.0, Scaffold(body: VerticalAdjustmentPanel(onChanged: (_) {}))),
          ('side', 340.0, const _SidePanel()),
        ]) {
          for (final scale in _scales) {
            b.clear();
            b._window(Size(width, 1500), scale);
            await b._mount(home);
            for (final (name, tool, setup) in _panels) {
              b.where = '$side $name font scale $scale';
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
      '$lang: develop screen and settings page',
      (t) => _Bench.run(t, lang, (b) async {
        final c = b.c;
        const develop = DevelopScreen();
        Future<void> tap(IconData icon) async {
          final f = find.byIcon(icon);
          if (f.evaluate().isNotEmpty) await t.tap(f.first, warnIfMissed: false);
        }

        // The shares are a little below the smallest ones at present.
        await b.page('develop screen', develop, picture: (find.byType(PreviewArea), 0.2));
        c.read(compareViewModeProvider.notifier).toggleSplit();
        await b.page('compare', develop, picture: (find.byType(PreviewArea), 0.2));
        c.read(compareViewModeProvider.notifier).turnOff();
        await b.page(
          'local',
          develop,
          setup: (c) {
            c.read(developToolProvider.notifier).set(DevelopTool.local);
            _local([_brush])(c);
          },
        );
        c.read(developToolProvider.notifier).set(DevelopTool.light);
        await b.page('more menu', develop, act: () => tap(Icons.more_vert), sizes: const [_phone, _phoneFlat, _smallWindow]);
        await b.page('filter menu', develop, act: () => t.tap(find.byTooltip(tr('filter'))), sizes: const [_phone, _desktop]);
        await b.page(
          'history',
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
        await b.page('multi-select', develop);
        c.read(exportSelectionNotifierProvider.notifier).toggleMode();

        c.read(cropEditModeProvider.notifier).set(true);
        // While cropping, the photo itself is measured, which is 3:2 landscape.
        await b.page('crop', develop, picture: (cropPhoto, 0.075));
        c.read(cropEditModeProvider.notifier).set(false);

        final tether = c.read(tetherSessionNotifierProvider.notifier);
        tether.state = TetherSession(
          watcher: TetherWatcher('/x'),
          watchPath: r'C:\Pictures\Tether\2026-12-26 Studio',
          lastShotAt: DateTime.now().subtract(const Duration(minutes: 42)),
        );
        await b.page('tethered', develop);
        final camera = c.read(cameraNotifierProvider.notifier);
        for (final isWaiting in [false, true]) {
          camera.state = CameraState(
            controller: FakeCamera(),
            modelName: 'Panasonic Lumix DC-S5M2X',
            isWaiting: isWaiting,
          );
          await b.page(isWaiting ? 'waiting for the camera' : 'tethered shooting', develop);
        }
        camera.state = const CameraState();
        tether.state = null;

        final permissions = FakePermissions();
        await b.page(
          'tour',
          develop,
          sizes: const [_phone, _phoneFlat, _desktop, _smallWindow],
          act: () async {
            unawaited(showTour(t.element(find.byType(DevelopScreen))));
            for (final button in ['tourStart', for (final _ in tourSteps) 'tourNext']) {
              await b.settle();
              final tour = find.byType(TourSpotlight), next = find.text(tr(button));
              final whole = t.getRect(tour);
              final area = (t.widget<TourSpotlight>(tour).area ?? Rect.zero).shift(whole.topLeft);
              final card = t.getRect(find.descendant(of: tour, matching: find.byType(Material)).first);
              if (card.expandToInclude(whole) != whole) b.found.add('${b.where}: the card is cut');
              if (card.overlaps(area)) b.found.add('${b.where}: the card covers the button');
              if (next.evaluate().isEmpty) break;
              await t.tap(next);
            }
          },
        );
        await b.page('settings', const SettingsScreen());

        const touch = [_phone, _phoneFlat, Size(673, 841), Size(1194, 834)];
        Future<void> until(String text) async {
          for (var i = 0; i < 200 && find.textContaining(text).evaluate().isEmpty; i++) {
            await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
            await t.pump();
          }
          expect(find.textContaining(text), findsWidgets);
        }

        await b.page(
          'photos without access',
          const PhotoPickerScreen(),
          sizes: touch,
          act: () => until(tr('tourAllow')),
        );
        permissions.status[Permission.manageExternalStorage] = PermissionStatus.granted;
        final card = Directory.systemTemp.createTempSync('the folder of a memory card with a very long name ');
        const long = 'a very long file name from the wedding in November edited v2';
        for (final name in ['$long.JPG', '$long.RW2', 'P1.png', 'P2.RW2']) {
          File(p.join(card.path, name)).createSync();
        }
        final now = DateTime.now().millisecondsSinceEpoch;
        FakePhotoIndex(
          () => [
            for (var i = 0; i < 12000; i++)
              (
                path: '/DCIM/$long ${i % 7}/$i.${['jpg', 'heic', 'RW2'][i % 3]}',
                time: now - i * 3600000,
                width: i.isEven ? 3 : 2,
                height: 2,
              ),
          ],
        );
        await b.page(
          'photos',
          const PhotoPickerScreen(),
          sizes: touch,
          act: () async {
            await until(tr('photosToday'));
            await t.tap(find.byWidgetPredicate((w) => w is Semantics && w.properties.label == tr('photosToday')));
            await b.settle();
            await t.tap(find.text(tr('photosRecent')));
          },
        );
        await b.page(
          'photos in a folder',
          const PhotoPickerScreen(),
          sizes: touch,
          setup: (c) => c.read(photoSourceProvider.notifier).set('folder:${card.path}'),
          act: () async {
            await until(tr('selectAll'));
            await t.tap(find.text(tr('selectAll')));
          },
        );
        expect(await deleteTempDirIn(t, card), isTrue);
        await b.page('feedback', const FeedbackScreen(), sizes: const [_phone, _phoneFlat, _desktop], keyboard: true);
        for (var i = 0; i < 30; i++) {
          DebugLogService.instance.add('[HDR] $i.RW2 failed: a longer message about what went wrong');
        }
        await b.page('log', const DebugLogScreen(), sizes: const [_phone, _phoneFlat, _desktop], keyboard: true);
        await b.page(
          'shortcuts',
          const KeybindingSettingsScreen(),
          sizes: const [_phone, _phoneFlat, _desktop, _smallWindow],
        );

        c.read(shotsNotifierProvider.notifier).state = const [];
        (c.read(imageNotifierProvider.notifier) as dynamic).state = const AsyncData<DecodedImageState?>(null);
        await b.page('no photo', develop);
      }),
    );

    testWidgets(
      '$lang: dialogs',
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
          'export one photo',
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
          'batch export',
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
        for (final id in ['custom_openai', 'anthropic']) {
          await AISettings.setProvider(id);
          await dialog('AI settings of $id', keyboard: true, (at) => show(at, const AISettingsDialog()));
        }
        for (final (name, models) in [
          ('models', () => [for (var i = 0; i < 300; i++) _model]),
          ('one model', () => [_model]),
          ('no models', () => throw AIException(tr('aiColorSuggestionApiKeyError', args: ['a long reason ' * 40]))),
        ]) {
          await dialog(
            name,
            keyboard: name == 'models',
            (at) => show(at, AIModelDialog(selected: _model.id, fetch: (_) async => models())),
          );
        }
        for (final s in [null, _suggestion]) {
          await dialog(
            s == null ? 'request' : 'suggestion',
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
        await dialog('save preset', keyboard: true, (at) => showSavePresetDialog(at, c.read(presetNotifierProvider.notifier)));
        await dialog('preset menu', (at) => showPresetOptions(at, _Empty.ref, presets.value!.last));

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
          outputPath: '/storage/emulated/0/Pictures/Lightkiln/P1022345_edit_1.jpg',
        );
        c.read(exportQueueProvider.notifier).state = [for (final s in ExportJobStatus.values) job(s)];
        await dialog('export queue', (at) => showExportQueue(at));

        await b.page(
          'icon style',
          const Scaffold(body: IconStyleTile()),
          sizes: sizes,
          act: () => t.tap(find.byType(IconStyleTile)),
        );
      }),
    );
  }
}
