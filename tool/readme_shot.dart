// Draws the picture at the top of the README, docs/screenshot_main.png. Run "README Screenshots" on the Actions page
// of GitHub, or on your own computer:
//
//   fvm flutter run --profile -d windows -t tool/readme_shot.dart
//
// Add --dart-define=LANG=zh_CN for docs/screenshot_main.zh-CN.png. The UI is the real one, the photo is drawn here,
// and the settings and presets of the computer stay untouched.
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:lightkiln/main.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:easy_localization/easy_localization.dart' hide TextDirection;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _lang = String.fromEnvironment('LANG', defaultValue: 'en_US');

/// Window sizes of the computer on the left and the phone on the right, and picture pixels per logical pixel.
const _windows = [Size(1100, 700), Size(340, 700)];
const _ratio = 2.0;

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final temp = Directory.systemTemp.createTempSync('lightkiln_readme_');
  var code = 1;
  try {
    const name = _lang == 'zh_CN' ? 'screenshot_main.zh-CN.png' : 'screenshot_main.png';
    final out = File(p.join(_projectRoot(), 'docs', name));
    out.writeAsBytesSync(await _join(await _shoot(temp)));
    debugPrint('saved ${out.path}');
    code = 0;
  } catch (e, stack) {
    debugPrint('no picture: $e\n$stack');
  }
  try {
    temp.deleteSync(recursive: true);
  } on FileSystemException {
    // Files still open are left to the system.
  }
  exit(code);
}

/// Opens the app with the photo and takes one picture per window size.
Future<List<ui.Image>> _shoot(Directory temp) async {
  PathProviderPlatform.instance = _TempPaths(temp.path);
  // Keeps the settings in memory.
  // ignore: invalid_use_of_visible_for_testing_member
  SharedPreferences.setMockInitialValues({'locale': _lang});
  await EasyLocalization.ensureInitialized();
  final container = ProviderContainer(overrides: [windowFrameProvider.overrideWith(_WindowFrame.new)]);
  await loadSettings(container);
  await container.read(updateCheckOnStartProvider.notifier).set(false);
  await container.read(tourSeenProvider.notifier).set(true);
  await container.read(sidecarEnabledProvider.notifier).set(false);

  final photo = File(p.join(temp.path, 'DSC04127.jpg'));
  photo.writeAsBytesSync(await _drawPhoto(3000, 2000));

  final boundary = GlobalKey();
  final window = ValueNotifier(_windows.first);
  runApp(
    UncontrolledProviderScope(
      container: container,
      child: EasyLocalization(
        supportedLocales: const [Locale('en', 'US'), Locale('zh', 'CN')],
        path: 'assets/translations',
        fallbackLocale: const Locale('en', 'US'),
        child: ValueListenableBuilder(
          valueListenable: window,
          child: const LightkilnApp(),
          builder: (context, size, app) => MediaQuery(
            data: MediaQueryData(size: size, devicePixelRatio: _ratio),
            child: OverflowBox(
              alignment: Alignment.topLeft,
              minWidth: size.width,
              maxWidth: size.width,
              minHeight: size.height,
              maxHeight: size.height,
              child: RepaintBoundary(key: boundary, child: app),
            ),
          ),
        ),
      ),
    ),
  );
  await WidgetsBinding.instance.waitUntilFirstFrameRasterized;
  container.read(shotsNotifierProvider.notifier).addFiles([photo.path]);
  await _until('the photo did not open', () => container.read(imageNotifierProvider).value != null);

  final shots = <ui.Image>[];
  for (final size in _windows) {
    window.value = size;
    (container.read(windowFrameProvider.notifier) as _WindowFrame).show(size == _windows.first);
    shots.add(await _settled(boundary));
  }
  return shots;
}

/// Draws the title bar of the app in the picture of the computer, whichever system this runs on.
class _WindowFrame extends WindowFrameNotifier {
  void show(bool isShown) => state = WindowFrameState(isCustom: isShown);

  @override
  WindowFrameState build() => const WindowFrameState();

  @override
  void attach() {}

  @override
  void setAreas(Rect buttons, List<Rect> drag) {}
}

/// Takes the picture once the screen has not changed for 3 seconds.
Future<ui.Image> _settled(GlobalKey boundary) async {
  RenderRepaintBoundary object() => boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  Uint8List? last;
  final still = Stopwatch()..start();
  await _until('the screen kept changing', () async {
    final image = await object().toImage(pixelRatio: .5);
    final now = (await image.toByteData())!.buffer.asUint8List();
    image.dispose();
    if (!listEquals(now, last)) still.reset();
    last = now;
    return still.elapsed > const Duration(seconds: 3);
  });
  return object().toImage(pixelRatio: _ratio);
}

Future<void> _until(String failure, FutureOr<bool> Function() done) async {
  final watch = Stopwatch()..start();
  do {
    if (watch.elapsed > const Duration(minutes: 2)) throw TimeoutException(failure);
    await Future<void>.delayed(const Duration(milliseconds: 200));
  } while (!await done());
}

/// Puts the pictures side by side with rounded corners. The gap and the corners are transparent, which suits both the
/// light and the dark theme of GitHub.
Future<Uint8List> _join(List<ui.Image> shots) async {
  const gap = 40.0, radius = Radius.circular(24);
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  var x = 0.0;
  for (final shot in shots) {
    final rect = Rect.fromLTWH(x, 0, shot.width.toDouble(), shot.height.toDouble());
    canvas
      ..save()
      ..clipRRect(RRect.fromRectAndRadius(rect, radius))
      ..drawImage(shot, rect.topLeft, Paint())
      ..restore();
    x = rect.right + gap;
  }
  final joined = await recorder.endRecording().toImage((x - gap).round(), shots.first.height);
  return (await joined.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
}

/// Draws the sample photo, an evening sky above three ridges. The numbers are the heights of a ridge from left to
/// right, in thousandths of the photo height.
Future<Uint8List> _drawPhoto(int width, int height) async {
  const ridges = [
    (
      Color(0xFF80808C),
      '630 628 627 627 626 620 610 599 591 587 582 575 570 574 587 603 610 604 590 580 581 '
          '593 604 610 612 621 641 667 689 695 686 673 665 668 676 682 680 671 654 635 616 602 '
          '598 604 616 626 630 629 627 627 627 623 614 603 594 588 584 577 571 572 581',
    ),
    (
      Color(0xFF545C67),
      '668 659 646 638 645 666 692 713 727 742 763 786 799 793 767 737 717 716 725 735 738 '
          '740 744 751 754 750 742 737 742 754 761 753 734 712 699 697 701 702 695 681 665 651 '
          '643 643 651 662 668 664 651 640 640 657 682 706 722 736 754 777 796 798 779',
    ),
    (
      Color(0xFF2C3339),
      '774 794 814 823 822 818 820 828 834 834 830 828 833 843 854 863 867 870 871 870 869 '
          '870 875 884 890 886 873 854 836 821 808 793 776 763 756 755 757 759 765 781 806 830 '
          '839 825 797 774 770 786 807 821 823 819 818 824 832 835 832 828 830 839 850',
    ),
  ];
  final w = width.toDouble(), h = height.toDouble();
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder)
    ..drawPaint(
      Paint()
        ..shader = ui.Gradient.linear(Offset.zero, Offset(0, h * .67), const [Color(0xFF5F7894), Color(0xFFB8A696)]),
    );
  for (final (color, numbers) in ridges) {
    final heights = [for (final n in numbers.split(' ')) int.parse(n)];
    Offset at(int i) {
      final n = i.clamp(0, heights.length - 1);
      return Offset(w * i / (heights.length - 1), h * heights[n] / 1000);
    }

    final ridge = Path()
      ..moveTo(0, h)
      ..lineTo(0, at(0).dy);
    for (var i = 0; i < heights.length - 1; i++) {
      final a = at(i), b = at(i + 1);
      final c1 = a + (b - at(i - 1)) / 6, c2 = b - (at(i + 2) - a) / 6;
      ridge.cubicTo(c1.dx, c1.dy, c2.dx, c2.dy, b.dx, b.dy);
    }
    canvas.drawPath(ridge..lineTo(w, h), Paint()..color = color);
  }
  final image = await recorder.endRecording().toImage(width, height);
  final rgba = (await image.toByteData())!.buffer;
  return img.encodeJpg(
    img.Image.fromBytes(width: width, height: height, bytes: rgba, order: img.ChannelOrder.rgba),
    quality: 95,
    chroma: img.JpegChroma.yuv444,
  );
}

String _projectRoot() {
  for (var dir = Directory.current; ; dir = dir.parent) {
    if (File(p.join(dir.path, 'pubspec.yaml')).existsSync()) return dir.path;
    if (dir.parent.path == dir.path) throw StateError('run this inside the repository');
  }
}

class _TempPaths extends PathProviderPlatform {
  _TempPaths(this._root);
  final String _root;

  Future<String> _folder(String name) async => (await Directory(p.join(_root, name)).create()).path;

  @override
  Future<String?> getTemporaryPath() => _folder('temp');
  @override
  Future<String?> getApplicationSupportPath() => _folder('support');
  @override
  Future<String?> getApplicationDocumentsPath() => _folder('documents');
  @override
  Future<String?> getApplicationCachePath() => _folder('cache');
}
