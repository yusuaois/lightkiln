// Color picker.
//
// - When the photo changes during a computation, it computes once more, so the readout is that of
//   the final state.
// - Releasing the pointer copies the color of the readout and shows it in a message. Gestures that
//   belong to the preview (pinch, double click, panning) copy nothing.
import 'dart:ui' as ui;

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/preview/color_picker_overlay.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/develop_harness.dart';
import '../helpers/render_helpers.dart';
import '../helpers/translations.dart';

const _gray = '#404040', _blue = '#2040C0';

void main() {
  late ShaderRegistry shaders;
  late List<String> copied;
  late bool clipboardOpens;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    loadTranslations('zh-CN');
    shaders = await loadShaderRegistry();
  });

  setUp(() {
    copied = [];
    clipboardOpens = true;
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        if (!clipboardOpens) throw PlatformException(code: 'Clipboard error', message: 'Unable to open clipboard', details: 5);
        copied.add((call.arguments as Map)['text'] as String);
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
  });

  /// Lets the renders finish. They run on the real clock.
  Future<void> rendered(WidgetTester tester) async {
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
  }

  /// Shows the picker over a photo, [_gray] on the left and [_blue] on the right, and returns a
  /// function that changes the exposure.
  Future<Future<void> Function(double exposure)> open(WidgetTester tester, ProviderContainer c) async {
    final recorder = ui.PictureRecorder();
    Canvas(recorder)
      ..drawPaint(Paint()..color = const Color(0xFF404040))
      ..drawRect(const Rect.fromLTWH(30, 0, 30, 40), Paint()..color = const Color(0xFF2040C0));
    final photo = (await tester.runAsync(() => recorder.endRecording().toImage(60, 40)))!;
    addTearDown(photo.dispose);
    Future<void> show(double exposure) => tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: MaterialApp(
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 300,
                height: 200,
                child: ColorPickerOverlay(
                  shaders: shaders,
                  sourceImage: photo,
                  params: EditDocument(source: const SourceInfo(60, 40), develop: DevelopParams(exposure: exposure)),
                  displaySize: const Size(300, 200),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await show(0);
    return show;
  }

  ProviderContainer container() {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    c.listen(pickedColorProvider, (_, _) {});
    return c;
  }

  Offset gray(WidgetTester tester) => tester.getCenter(find.byType(ColorPickerOverlay)) - const Offset(75, 0);
  Offset blue(WidgetTester tester) => tester.getCenter(find.byType(ColorPickerOverlay)) + const Offset(75, 0);

  testWidgets('fast drag: the readout follows to the end', (tester) async {
    final c = container();
    final show = await open(tester, c);
    Future<int> red() async {
      await rendered(tester);
      return c.read(pickedColorProvider)!.r;
    }

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer();
    addTearDown(mouse.removePointer);
    await mouse.moveTo(gray(tester));
    final dark = await red();
    for (final exposure in [0.5, 1.0, 2.0]) {
      await show(exposure);
    }
    final fast = await red();
    await show(2.0);
    expect(fast, await red());
    expect(fast, greaterThan(dark + 50));
    expect(copied, isEmpty, reason: 'hovering does not copy');
  });

  for (final kind in [PointerDeviceKind.mouse, PointerDeviceKind.touch, PointerDeviceKind.stylus]) {
    testWidgets('a click, a slipped click and a drag copy the color where the pointer is released: ${kind.name}', (tester) async {
      final c = container();
      await open(tester, c);
      await rendered(tester);
      Future<void> release(Offset from, Offset to, String expected) async {
        final g = await tester.startGesture(from, kind: kind);
        await tester.pump(const Duration(milliseconds: 16));
        await g.moveTo(Offset.lerp(from, to, 0.5)!);
        await g.moveTo(to);
        await tester.pump(const Duration(milliseconds: 16));
        expect(copied, isEmpty);
        await g.up();
        await tester.pump();
        expect(copied, [expected]);
        expect(c.read(pickedColorProvider)!.hex, expected);
        expect(find.text('已复制 $expected'), findsOneWidget);
        copied.clear();
      }

      await release(gray(tester), gray(tester), _gray);
      await release(blue(tester), blue(tester) + const Offset(3, 0), _blue);
      await release(blue(tester), gray(tester), _gray);
    });
  }

  testWidgets('a pinch copies nothing, and neither does a drag that the system takes over', (tester) async {
    final c = container();
    await open(tester, c);
    await rendered(tester);
    final one = await tester.startGesture(gray(tester));
    await one.moveBy(const Offset(40, 0));
    await tester.pump();
    expect(c.read(pickedColorProvider), isNotNull);
    final two = await tester.startGesture(blue(tester));
    await tester.pump();
    await two.moveBy(const Offset(40, 0));
    await one.up();
    await tester.pump();
    await two.up();
    await tester.pump();

    final taken = await tester.startGesture(gray(tester));
    await taken.moveBy(const Offset(40, 0));
    await tester.pump();
    await taken.cancel();
    await tester.pump();
    expect(copied, isEmpty);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('released before the picture has been read or while it changes: copied once it has been read, and only once', (tester) async {
    final c = container();
    final show = await open(tester, c);
    await tester.tapAt(gray(tester));
    await tester.pump();
    expect(copied, isEmpty);
    await rendered(tester);
    expect(copied, [_gray]);

    copied.clear();
    await show(1);
    await tester.tapAt(blue(tester));
    await tester.pump();
    expect(copied, isEmpty);
    await rendered(tester);
    expect(copied, [c.read(pickedColorProvider)!.hex]);
    expect(copied, isNot([_blue]));
    await show(0);
    await rendered(tester);
    expect(copied, hasLength(1));
  });

  testWidgets('three quick clicks: the message shows the last color', (tester) async {
    await open(tester, container());
    await rendered(tester);
    for (final at in [blue(tester), gray(tester), blue(tester)]) {
      await tester.tapAt(at);
      for (var i = 0; i < 15; i++) {
        await tester.pump(const Duration(milliseconds: 10));
      }
    }
    expect(copied, [_blue, _gray, _blue]);
    expect(find.text('已复制 $_blue'), findsOneWidget);
  });

  testWidgets('another program has the clipboard open: says that copying failed, and the next click copies', (tester) async {
    await open(tester, container());
    await rendered(tester);
    clipboardOpens = false;
    await tester.tapAt(gray(tester));
    await tester.pump();
    expect(find.text('复制失败，请重试'), findsOneWidget);
    clipboardOpens = true;
    await tester.tapAt(gray(tester));
    await tester.pump();
    expect(copied, [_gray]);
    expect(find.text('已复制 $_gray'), findsOneWidget);
    expect(find.text('复制失败，请重试'), findsNothing);
  });

  testWidgets('develop page: at fit a click copies and does not enter full screen; zoomed in, a double click resets the zoom, a trackpad swipe pans, and neither copies', (tester) async {
    final h = await DevelopHarness.pump(tester, shaders: shaders);
    h.c.read(colorPickerModeProvider.notifier).set(true);
    await h.until(() => find.byType(ColorPickerOverlay).evaluate().isNotEmpty);
    await rendered(tester);
    Future<void> click() => tester.tapAt(h.rect.center, kind: PointerDeviceKind.mouse);

    await click();
    await h.settle();
    expect(copied, hasLength(1));
    expect(h.c.read(fullscreenPreviewProvider), isFalse);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.digit1);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await h.settle();
    expect(h.zoom, greaterThan(1));
    await click();
    await h.settle();
    expect(copied, hasLength(2));

    final before = h.transform.getTranslation();
    final swipe = await tester.createGesture(kind: PointerDeviceKind.trackpad);
    await swipe.panZoomStart(h.rect.center);
    for (var i = 1; i <= 8; i++) {
      await swipe.panZoomUpdate(h.rect.center, pan: Offset(-15.0 * i, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await swipe.panZoomEnd();
    await h.settle();
    expect(h.transform.getTranslation().x, lessThan(before.x - 60));

    await click();
    await tester.pump(const Duration(milliseconds: 80));
    await click();
    await h.settle();
    expect(h.zoom, 1);
    expect(copied, hasLength(2));
    await h.finish();
  });
}
