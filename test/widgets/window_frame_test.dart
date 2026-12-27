// The title bar that the app draws on Windows and on some Linux desktops: its place on every page, the window buttons,
// and the areas that drag the window. The window itself is a stand-in (FakeWindow).
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/theme/app_colors.dart';
import 'package:lightkiln/screens/develop_screen.dart';
import 'package:lightkiln/screens/settings_screen.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/app/file_name_text.dart';
import 'package:lightkiln/widgets/app/window_frame.dart';
import 'package:lightkiln/widgets/develop/develop_top_bar.dart';
import 'package:lightkiln/widgets/develop/horizontal_adjustment_panel.dart';
import 'package:lightkiln/widgets/develop/portrait_top_bar.dart';

import '../helpers/develop_harness.dart';
import '../helpers/fake_window.dart';
import '../helpers/log_lines.dart';
import '../helpers/translations.dart';

const _wide = Size(1280, 720), _narrow = Size(520, 820);

/// Free space of the title bar in a window of [_wide].
const _free = Offset(1000, 24);

Finder get _title => find.descendant(of: find.byType(WindowTitle), matching: find.byType(FileNameText));

BuildContext _page(WidgetTester tester) => tester.element(find.byType(DevelopScreen));

/// The color drawn at [at].
Future<Color> _colorAt(WidgetTester tester, Offset at) async => (await tester.runAsync(() async {
  final image = await captureImage(find.byType(WindowFrame).evaluate().single);
  final pixels = await image.toByteData();
  final Offset(:dx, :dy) = at * tester.view.devicePixelRatio;
  final first = (dy.toInt() * image.width + dx.toInt()) * 4;
  final [r, g, b, a] = [for (var i = 0; i < 4; i++) pixels!.getUint8(first + i)];
  image.dispose();
  return Color.fromARGB(a, r, g, b);
}))!;

/// Fails to send the areas the first time.
class _FailsOnce extends WindowFrameNotifier {
  bool _hasFailed = false;

  @override
  void setAreas(Rect buttons, List<Rect> drag) {
    if (_hasFailed) return super.setAreas(buttons, drag);
    _hasFailed = true;
    throw StateError('once');
  }
}

void main() {
  setUp(() => loadTranslations('en-US'));

  testWidgets('the log says when the app draws the title bar', (tester) async {
    Future<List<String>?> load() => tester.runAsync(
      () => logLines(() async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        await container.read(windowFrameProvider.notifier).loaded;
      }),
    );
    expect(await load(), isEmpty);
    FakeWindow(tester);
    expect(await load(), ['[Window] the app draws the title bar']);
  });

  testWidgets('without the window code the page stays as it is', (tester) async {
    final h = await DevelopHarness.pump(tester, size: _wide);
    expect(find.byType(TitleBar), findsNothing);
    expect(find.byTooltip(tr('windowMinimize')), findsNothing);
    expect(h.rect.top, 12 + 56 + 12);
    expect(MediaQuery.paddingOf(_page(tester)), EdgeInsets.zero);
  });

  group('wide window', () {
    testWidgets('tools, file name and window buttons share the title bar, the photo starts below it', (tester) async {
      final window = FakeWindow(tester);
      final h = await DevelopHarness.pump(tester, size: _wide);
      expect(window.calls, ['attach']);
      expect(h.rect.top, TitleBar.height);
      expect(h.rect.bottom, 720 - 12);
      expect(window.buttons, const Rect.fromLTRB(1280 - 138, 0, 1280, TitleBar.height));
      expect(tester.getRect(find.byType(DevelopTopBar)).right, window.buttons.left);
      expect(tester.widget<FileNameText>(_title).name, 'a.jpg');
      expect(tester.getCenter(_title).dx, closeTo(640, 1));
      // Below the bar nothing keeps room for it once more.
      expect(MediaQuery.paddingOf(tester.element(find.byType(HorizontalAdjustmentPanel))), EdgeInsets.zero);
    });

    testWidgets('the icon and the free space drag the window, no button is in the way', (tester) async {
      final window = FakeWindow(tester);
      await DevelopHarness.pump(tester, size: _wide);
      expect(window.drags(const Offset(24, 24)), isTrue);
      expect(window.drags(_free), isTrue);
      expect(window.drags(tester.getCenter(_title)), isTrue);
      final tools = find.descendant(of: find.byType(DevelopTopBar), matching: find.bySubtype<InkResponse>());
      expect(tools, findsAtLeast(10));
      for (final button in [
        window.buttons,
        for (final tool in tools.evaluate()) tester.getRect(find.byWidget(tool.widget)),
      ]) {
        for (final area in window.drag) {
          expect(area.overlaps(button), isFalse, reason: '$area is over the button at $button');
        }
      }
    });

    testWidgets('narrower windows move tools to the menu but keep room for dragging', (tester) async {
      final window = FakeWindow(tester);
      for (var width = 600.0; width < 1000; width += 27) {
        await DevelopHarness.pump(tester, size: Size(width, 560));
        final bar = tester.getRect(find.byType(DevelopTopBar));
        final free = window.drag.singleWhere((area) => area.left > 40);
        expect(free.right, bar.right, reason: '$width');
        expect(free.width, greaterThanOrEqualTo(48), reason: '$width');
        // The name would come and go while the window grows.
        if (find.byIcon(Icons.more_vert).evaluate().isNotEmpty) expect(_title, findsNothing, reason: '$width');
      }
    });

    testWidgets('a click on the free space closes an open menu', (tester) async {
      final window = FakeWindow(tester);
      final h = await DevelopHarness.pump(tester, size: _wide);
      await tester.tap(find.byTooltip(tr('filter')));
      await h.settle();
      expect(find.text(tr('filterAllRatings')), findsOneWidget);
      expect(window.drag, isEmpty);
      await tester.tapAt(_free);
      await h.settle();
      expect(find.text(tr('filterAllRatings')), findsNothing);
      expect(window.drags(_free), isTrue);
    });

    testWidgets('a dialog leaves the window buttons and the dragging', (tester) async {
      final window = FakeWindow(tester);
      final h = await DevelopHarness.pump(tester, size: _wide);
      showDialog<void>(
        context: _page(tester),
        builder: (_) => const AlertDialog(title: Text('dialog')),
      );
      await h.settle();
      expect(window.drags(_free), isTrue);
      for (final (name, call) in [('windowMinimize', 'minimize'), ('windowMaximize', 'toggleMaximize')]) {
        await tester.tap(find.byTooltip(tr(name)));
        expect(window.calls.last, call);
      }
      await tester.tapAt(window.buttons.centerRight - const Offset(10, 0));
      expect(window.calls.last, 'close');
      expect(find.text('dialog'), findsOneWidget);
      await h.settle();
    });

    testWidgets('the bar of another page takes the place of the tools', (tester) async {
      final window = FakeWindow(tester);
      final h = await DevelopHarness.pump(tester, size: _wide);
      Navigator.of(_page(tester)).push(MaterialPageRoute<void>(builder: (_) => const SettingsScreen()));
      await h.settle();
      final bar = tester.getRect(find.byType(AppBar));
      expect(bar, const Rect.fromLTRB(0, 0, 1280, TitleBar.height));
      expect(tester.getRect(find.byType(ListView)).top, bar.bottom);
      final back = tester.getRect(find.byType(BackButton));
      expect(back.right, lessThanOrEqualTo(window.drag.single.left));
      expect(window.drag.single.right, closeTo(window.buttons.left, 4));
      await tester.tap(find.byType(BackButton));
      await h.settle();
      expect(window.drags(const Offset(24, 24)), isTrue);
      expect(window.drag, hasLength(2));
    });

    testWidgets('a page without its own part in the title bar stays below it', (tester) async {
      final window = FakeWindow(tester);
      final h = await DevelopHarness.pump(tester, size: _wide);
      showLicensePage(context: _page(tester));
      await h.settle();
      expect(tester.getRect(find.byType(BackButton)).top, greaterThanOrEqualTo(TitleBar.height));
      expect(window.drag, const [Rect.fromLTRB(0, 0, 1280 - 138, TitleBar.height)]);
    });

    testWidgets('a page that fails to build leaves a window that can be moved and closed', (tester) async {
      final window = FakeWindow(tester);
      await DevelopHarness.pump(
        tester,
        size: _wide,
        home: Builder(builder: (_) => throw StateError('broken')),
      );
      expect(tester.takeException(), isStateError);
      expect(window.drags(const Offset(400, 24)), isTrue);
      await tester.tap(find.byTooltip(tr('windowMinimize')));
      expect(window.calls, ['attach', 'minimize']);
    });
  });

  group('strip above the page', () {
    testWidgets('narrow window', (tester) async {
      final window = FakeWindow(tester);
      await DevelopHarness.pump(tester, size: _narrow);
      expect(find.byType(PortraitTopBar), findsOneWidget);
      expect(tester.getRect(find.byType(DevelopScreen)), const Rect.fromLTRB(0, 30, 520, 820));
      expect(MediaQuery.sizeOf(_page(tester)), const Size(520, 790));
      expect(MediaQuery.paddingOf(_page(tester)), EdgeInsets.zero);
      expect(window.buttons, const Rect.fromLTRB(520 - 138, 0, 520, 30));
      expect(window.drag, const [Rect.fromLTRB(0, 0, 520 - 138, 30)]);
      expect(find.text('Lightkiln'), findsOneWidget);
    });

    testWidgets('the strip does not turn a nearly square window into a wide one', (tester) async {
      FakeWindow(tester);
      // Without the strip the page is wider than high.
      await DevelopHarness.pump(tester, size: const Size(650, 660));
      expect(find.byType(PortraitTopBar), findsOneWidget);
      expect(find.byType(TitleBar), findsNothing);
    });

    testWidgets('fullscreen preview, lower when maximized', (tester) async {
      final window = FakeWindow(tester);
      final h = await DevelopHarness.pump(tester, size: _wide);
      final fullscreen = h.c.read(fullscreenPreviewProvider.notifier)..set(true);
      await h.settle();
      expect(h.rect, const Rect.fromLTRB(0, 30, 1280, 720));
      expect(tester.widget<FileNameText>(_title).name, 'a.jpg');
      expect(await _colorAt(tester, _free.translate(0, -20)), AppColors.pureBlack);
      await window.send('maximized', true);
      await h.settle();
      expect(h.rect, const Rect.fromLTRB(0, 22, 1280, 720));
      expect(window.buttons.height, 22);
      fullscreen.set(false);
      await h.settle();
      expect(h.rect.top, TitleBar.height);
    });

    testWidgets('a change between wide and narrow keeps the open pages', (tester) async {
      FakeWindow(tester);
      final h = await DevelopHarness.pump(tester, size: _wide);
      final page = tester.state(find.byType(DevelopScreen));
      Navigator.of(_page(tester)).push(MaterialPageRoute<void>(builder: (_) => const SettingsScreen()));
      await h.settle();
      for (final size in [_narrow, _wide]) {
        tester.view.physicalSize = size * tester.view.devicePixelRatio;
        await h.settle();
        expect(find.byType(SettingsScreen), findsOneWidget);
        expect(tester.state(find.byType(DevelopScreen, skipOffstage: false)), same(page));
      }
    });

    testWidgets('fits every size, also with large text', (tester) async {
      final window = FakeWindow(tester);
      for (final size in const [Size(60, 20), Size(120, 40), Size(200, 200), Size(300, 300), Size(599, 400)]) {
        for (final isFullscreen in [false, true]) {
          final h = await DevelopHarness.pump(tester, size: size, textScale: 2.25, home: const SizedBox());
          h.c.read(fullscreenPreviewProvider.notifier).set(isFullscreen);
          await window.send('maximized', isFullscreen);
          await h.settle();
          expect(window.buttons.right, size.width);
          // Text that is too high would be cut off without an error.
          for (final text in tester.renderObjectList<RenderParagraph>(find.byType(RichText))) {
            expect(text.getMinIntrinsicHeight(double.infinity), lessThanOrEqualTo(window.buttons.height));
          }
        }
      }
    });
  });

  group('window buttons', () {
    testWidgets('maximize turns into restore', (tester) async {
      final window = FakeWindow(tester);
      await DevelopHarness.pump(tester, size: _wide);
      await window.send('maximized', true);
      expect(find.byTooltip(tr('windowMaximize')), findsNothing);
      await tester.tap(find.byTooltip(tr('windowRestore')));
      expect(window.calls.last, 'toggleMaximize');
      await window.send('maximized', false);
      expect(find.byTooltip(tr('windowMaximize')), findsOneWidget);
    });

    testWidgets('change under the mouse, also when only the window sees it', (tester) async {
      final window = FakeWindow(tester);
      await DevelopHarness.pump(tester, size: _wide);
      const minimize = Offset(1280 - 130, 4), maximize = Offset(1280 - 84, 4), close = Offset(1280 - 40, 4);
      Future<List<Color>> colors() async {
        await tester.pump();
        await tester.pump();
        return [
          for (final at in [minimize, maximize, close]) await _colorAt(tester, at),
        ];
      }

      final idle = await colors();
      expect(idle.toSet(), {AppColors.surround});

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: close);
      expect((await colors())[2], AppColors.windowClose);
      await mouse.moveTo(minimize);
      final [hovered, _, left] = await colors();
      expect(hovered, isNot(AppColors.surround));
      expect(left, AppColors.surround);
      await mouse.down(minimize);
      final pressed = (await colors())[0];
      expect(pressed, isNot(anyOf(hovered, AppColors.surround)));
      await mouse.up();
      expect((await colors())[0], hovered);
      await mouse.removePointer();

      await window.send('maximizeButton', WindowButtonState.hovered.index);
      expect(await colors(), [idle[0], hovered, idle[2]]);
      await window.send('maximizeButton', WindowButtonState.pressed.index);
      expect(await colors(), [idle[0], pressed, idle[2]]);
      await window.send('maximizeButton', WindowButtonState.idle.index);
      expect(await colors(), idle);
      await tester.pump(const Duration(seconds: 2));
    });
  });

  testWidgets('the title is dimmed while the window is in the background', (tester) async {
    FakeWindow(tester);
    await DevelopHarness.pump(tester, size: _wide);
    Color? color() => tester.widget<FileNameText>(_title).style.color;
    expect(color(), AppColors.text);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(color(), AppColors.text3);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(color(), AppColors.text);
  });

  testWidgets('the areas are sent only when they change', (tester) async {
    final window = FakeWindow(tester);
    final h = await DevelopHarness.pump(tester, size: _wide);
    final before = window.areasSent;
    await h.settle();
    expect(window.areasSent, before);
    tester.view.physicalSize = const Size(1290, 720) * tester.view.devicePixelRatio;
    await h.settle();
    expect(window.areasSent, before + 1);
    expect(window.buttons.right, 1290);
  });

  testWidgets('the areas follow the page again after an error', (tester) async {
    final window = FakeWindow(tester);
    final h = await DevelopHarness.pump(
      tester,
      size: _wide,
      overrides: [windowFrameProvider.overrideWith(_FailsOnce.new)],
    );
    expect(tester.takeException(), isStateError);
    await h.settle();
    expect(window.buttons.right, 1280);
    expect(window.drags(_free), isTrue);
  });
}
