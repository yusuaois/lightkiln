// The file name of the current photo. The horizontal layout shows it at the right end of the top
// bar, the vertical layout at the right end of the row with the rating, and the page next to the
// histogram in the first line. It neither pushes buttons into the menu nor makes a row higher. It
// also appears only once without shooting info and for a photo that cannot be opened.
import 'dart:ui' as ui;

import 'package:lightkiln/core/models/tethered_shot.dart';
import 'package:lightkiln/core/theme/app_theme.dart';
import 'package:lightkiln/native/raw_bridge.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/services/debug/debug_log_service.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/app/file_name_text.dart';
import 'package:lightkiln/widgets/app/image_info_bar.dart';
import 'package:lightkiln/widgets/develop/develop_misc_widgets.dart';
import 'package:lightkiln/widgets/develop/develop_top_bar.dart';
import 'package:lightkiln/widgets/develop/histogram_info_combo.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/develop_harness.dart';
import '../helpers/roboto.dart';
import '../helpers/translations.dart';

const _exif = RawMetadata(
  iso: 200,
  shutter: 1 / 500,
  aperture: 5.6,
  focalLength: 35,
  cameraMake: 'Sony',
  cameraModel: 'ILCE-7M4',
  lensModel: '',
  timestamp: null,
  cameraWhiteBalance: [1, 1, 1, 1],
);

class _Image extends ImageNotifier {
  _Image(this.first);
  final DecodedImageState? first;

  @override
  Future<DecodedImageState?> build() async => first;

  void fail() => state = AsyncError(StateError('cannot open'), StackTrace.empty);
}

class _Path extends ActiveFilePathNotifier {
  _Path(this.path);
  final String? path;

  @override
  String? build() => path;
}

class _NoCamera extends CameraNotifier {
  @override
  CameraState build() => const CameraState();
}

void main() {
  setUp(() => loadTranslations('zh-CN'));

  const exif = 'ILCE-7M4 · ISO 200 · 1/500 · f/5.6 · 35mm';

  group('develop screen', () {
    /// The file names shown in the top bar and in the info bar.
    List<String> inside<T>(WidgetTester tester) => [
      for (final w in tester.widgetList<FileNameText>(
        find.descendant(of: find.byType(T), matching: find.byType(FileNameText)),
      ))
        w.name,
    ];

    for (final (name, size, portrait) in const [
      ('desktop', Size(1400, 900), false),
      ('tablet, landscape', Size(1152, 720), false),
      ('tablet, portrait', Size(720, 1152), false),
      ('phone, landscape', Size(902, 406), false),
      ('phone, portrait', Size(406, 902), true),
      ('narrow desktop window', Size(590, 900), true),
    ]) {
      testWidgets('$name: shown in one place and follows a change of the photo', (tester) async {
        final h = await DevelopHarness.pump(tester, size: size);
        for (final file in ['a.jpg', 'b.jpg']) {
          if (file == 'b.jpg') {
            h.c.read(selectShotProvider)(h.c.read(shotsNotifierProvider.notifier).shotByPath(h.b)!);
            await h.settle();
          }
          expect(inside<DevelopTopBar>(tester), portrait ? isEmpty : [file]);
          expect(inside<ImageInfoBar>(tester), portrait ? [file] : isEmpty);
          expect(find.text(file), findsOneWidget);
        }
        // Both places are right-aligned, 8 from the edge. The margin of the top bar comes on top.
        final bar = tester.getRect(portrait ? find.byType(ImageInfoBar) : find.byType(DevelopTopBar));
        final inset = portrait ? 16 : (size.shortestSide < 600 ? 8 : 16);
        expect(tester.getRect(find.text('b.jpg')).right, closeTo(bar.right - inset - 8, 0.5));
        await h.finish();
      });
    }

    testWidgets('top bar: shown only when all buttons fit and enough room is left, and no button moves', (tester) async {
      if (!await loadRoboto(tester)) return;
      final h = await DevelopHarness.pump(tester);
      // Where each button is, and whether some went into the menu.
      Future<(List<Rect>, bool)> bar(double width, {required bool name}) async {
        await h.c.read(activeFilePathProvider.notifier).set(name ? h.a : null);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: h.c,
            child: MaterialApp(
              theme: appTheme(customColorScheme(0xFF888888)),
              home: Material(
                child: Align(
                  alignment: Alignment.topLeft,
                  child: SizedBox(
                    width: width,
                    child: DevelopTopBar(
                      onExport: () {},
                      onSync: () {},
                      onTetherFolder: () {},
                      onTetherCamera: () {},
                      onStopTether: () {},
                      onAI: () {},
                      onAILongPress: () {},
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));
        return (
          [
            for (var i = 0; i < find.byType(IconButton).evaluate().length; i++)
              tester.getRect(find.byType(IconButton).at(i)),
          ],
          find.byIcon(Icons.more_vert).evaluate().isNotEmpty,
        );
      }

      var narrowest = double.infinity;
      for (var width = 1000.0; width >= 400; width -= 10) {
        final (plain, menu) = await bar(width, name: false);
        expect(find.byType(FileNameText), findsNothing);
        final (named, _) = await bar(width, name: true);
        expect(named, plain, reason: '$width');
        final shown = find.byType(FileNameText).evaluate().isNotEmpty;
        final free = width - 16 - plain.last.right - 24;
        expect(shown, !menu && free >= 96, reason: '$width, $free left');
        if (shown) {
          narrowest = width;
          expect(tester.getRect(find.byType(FileNameText)).left, greaterThanOrEqualTo(plain.last.right + 16));
        }
      }
      expect(narrowest, inInclusiveRange(500, 720), reason: 'fits on a tablet in portrait');
      await h.finish();
    });
  });

  /// One part laid out on its own, [width] wide, for a photo called [name]. [image] tells whether
  /// it is loaded and has shooting info.
  Future<_Image> pump(
    WidgetTester tester,
    Widget child, {
    required double width,
    String? name = 'DSC04512.ARW',
    RawMetadata? metadata = _exif,
    bool opened = true,
    bool preliminary = false,
    double scale = 1,
  }) async {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    final path = name == null ? null : '/p/$name';
    final image = await tester.runAsync(() => _solid());
    addTearDown(image!.dispose);
    final notifier = _Image(
      !opened
          ? null
          : DecodedImageState(
              path: '$path',
              uiImage: image,
              width: 7008,
              height: 4672,
              bitsPerChannel: 14,
              metadata: metadata,
              decodeTime: const Duration(milliseconds: 412),
              convertTime: const Duration(milliseconds: 63),
              isPreliminary: preliminary,
            ),
    );
    await tester.pumpWidget(
      ProviderScope(
        key: UniqueKey(),
        overrides: [
          imageNotifierProvider.overrideWith(() => notifier),
          activeFilePathProvider.overrideWith(() => _Path(path)),
          activeShotMarksProvider.overrideWithValue(path == null ? null : (path: path, rating: 3, flag: ShotFlag.pick)),
          cameraNotifierProvider.overrideWith(_NoCamera.new),
        ],
        child: MaterialApp(
          theme: appTheme(customColorScheme(0xFF888888)),
          builder: (context, app) =>
              MediaQuery(data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)), child: app!),
          home: Material(
            // The content determines the height, as on the develop screen.
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [SizedBox(width: width, child: child)],
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    return notifier;
  }

  /// The texts on screen and their positions, from top to bottom and left to right. The page
  /// scrolled off to the left does not count.
  List<(String, Rect)> written(WidgetTester tester) => [
    for (final e in find.byType(Text).evaluate())
      if (tester.getRect(find.byWidget(e.widget)) case final rect when rect.left >= 0) ((e.widget as Text).data!, rect),
  ]..sort((a, b) => a.$2.top != b.$2.top ? a.$2.top.compareTo(b.$2.top) : a.$2.left.compareTo(b.$2.left));
  List<String> texts(WidgetTester tester) => [for (final (text, _) in written(tester)) text];

  group('info bar of a phone in portrait', () {
    Future<_Image> bar(
      WidgetTester tester, {
      double width = 382,
      String? name = 'DSC04512.ARW',
      RawMetadata? metadata = _exif,
      bool opened = true,
      double scale = 1,
    }) => pump(
      tester,
      const ImageInfoBar(),
      width: width,
      name: name,
      metadata: metadata,
      opened: opened,
      scale: scale,
    );

    testWidgets('with shooting info, without it, not loaded yet, and without a photo', (tester) async {
      if (!await loadRoboto(tester)) return;
      await bar(tester);
      expect(texts(tester), [exif, '7008×4672', 'DSC04512.ARW']);
      await bar(tester, metadata: null);
      expect(texts(tester), ['无拍摄信息', '7008×4672', 'DSC04512.ARW']);
      await bar(tester, opened: false);
      expect(texts(tester), ['DSC04512.ARW']);
      await bar(tester, name: null, opened: false);
      expect(texts(tester), ['未选择照片']);
    });

    testWidgets('photo that cannot be opened: the shooting info and size of the previous one do not stay', (tester) async {
      final image = await bar(tester);
      image.fail();
      await tester.pump();
      expect(texts(tester), ['无拍摄信息', 'DSC04512.ARW']);
    });

    for (final (width, scale) in [(382.0, 1.0), (336.0, 1.0), (382.0, 1.3), (336.0, 2.0), (200.0, 1.0)]) {
      testWidgets('$width wide, font scale $scale: rating and flags unchanged, same row height, and a name that does not fit keeps its extension', (tester) async {
        if (!await loadRoboto(tester)) return;
        await pump(tester, const Align(child: RatingFlagBar()), width: width - 32, scale: scale);
        final alone = tester.getSize(find.byType(RatingFlagBar));
        await bar(tester, width: width, name: 'IMG_20261225_160312.jpg', scale: scale);
        final stars = tester.getRect(find.byType(RatingFlagBar));
        expect(stars.width, closeTo(alone.width, 0.01));
        expect(stars.height, closeTo(alone.height, 0.01));
        expect(tester.getRect(find.byType(ImageInfoBar)).bottom, closeTo(stars.bottom + 6, 0.01));
        expect(texts(tester).last, anyOf(endsWith('.jpg'), isEmpty));
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('shooting info that does not fit: a tap shows the whole line, and the row does not get higher', (tester) async {
      if (!await loadRoboto(tester)) return;
      await bar(tester, width: 320, metadata: null);
      final height = tester.getSize(find.byType(ImageInfoBar)).height;
      await bar(tester, width: 320);
      expect(tester.getSize(find.byType(ImageInfoBar)).height, height);
      final line = tester.renderObject<RenderParagraph>(find.text(exif));
      expect(line.didExceedMaxLines, isTrue);
      await tester.tapAt(tester.getRect(find.text(exif)).centerLeft + const Offset(20, 14));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text(exif), findsNWidgets(2));
      final whole = tester.renderObject<RenderParagraph>(find.text(exif).last);
      expect(whole.didExceedMaxLines, isFalse);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(find.text(exif), findsOneWidget);
    });

    testWidgets('file names of cameras fit completely on a phone', (tester) async {
      if (!await loadRoboto(tester)) return;
      await bar(tester);
      expect(find.text('DSC04512.ARW'), findsOneWidget);
    });
  });

  group('page next to the histogram', () {
    Future<_Image> page(
      WidgetTester tester, {
      RawMetadata? metadata = _exif,
      bool preliminary = false,
      double scale = 1,
    }) async {
      final image = await pump(
        tester,
        HistogramInfoCombo(shaders: ShaderRegistry.of(const {}), sourceImage: null),
        width: 340,
        metadata: metadata,
        preliminary: preliminary,
        scale: scale,
      );
      await tester.drag(find.byType(PageView), const Offset(-300, 0));
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }
      return image;
    }

    const size = '7008×4672 · 14-bit';

    testWidgets('the first line is the file name, shown once', (tester) async {
      if (!await loadRoboto(tester)) return;
      final image = await page(tester);
      expect(texts(tester), ['DSC04512.ARW', exif, size]);
      image.fail();
      await tester.pump();
      expect(texts(tester), ['DSC04512.ARW']);
    });

    testWidgets('debug mode also shows the decode time', (tester) async {
      if (!await loadRoboto(tester)) return;
      final log = DebugLogService.instance;
      log.enabled = true;
      addTearDown(() => log.enabled = false);
      await page(tester);
      expect(texts(tester).last, '$size · decode 412ms · convert 63ms');
    });

    testWidgets('no shooting info', (tester) async {
      if (!await loadRoboto(tester)) return;
      await page(tester, metadata: null);
      expect(texts(tester), ['DSC04512.ARW', size]);
    });

    for (final scale in [1.0, 1.3, 1.5]) {
      testWidgets('still loading full resolution, font scale $scale: everything fits', (tester) async {
        if (!await loadRoboto(tester)) return;
        await page(tester, preliminary: true, scale: scale);
        expect(texts(tester).toSet(), {'DSC04512.ARW', '正在加载高清画面…', exif, size});
        final box = tester.getRect(find.byType(PageView));
        for (final (text, rect) in written(tester)) {
          expect(rect.top, greaterThanOrEqualTo(box.top), reason: text);
          expect(rect.bottom, lessThanOrEqualTo(box.bottom), reason: text);
        }
        expect(tester.takeException(), isNull);
      });
    }
  });
}

Future<ui.Image> _solid() async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawPaint(Paint());
  return recorder.endRecording().toImage(8, 6);
}
