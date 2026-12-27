// The lens page. The auto button writes the calibration from the lens database to the document and
// says which lens it recognized. When it recognizes none, nothing changes. Uses the real panel and
// the real document, with a small lens database written here.
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/models/lens_correction_params.dart';
import 'package:e4pix/core/theme/app_theme.dart';
import 'package:e4pix/native/raw_bridge.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/services/lens/lens_match.dart';
import 'package:e4pix/services/lens/lensfun_database.dart';
import 'package:e4pix/services/lens/lensfun_xml.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/develop/sections/lens/lens_section.dart';
import 'package:e4pix/widgets/develop/sections/shared.dart';
import 'package:e4pix/widgets/develop/tracked_slider.dart';

import '../helpers/translations.dart';

const _grid = SourceInfo(6000, 4000);

/// Two camera bodies and three lenses. The zoom has all three calibrations, the prime has only
/// distortion, and the third does not fit either body.
String _library({String prime = 'Acme 50mm f/2'}) =>
    '''
<lensdatabase version="2">
  <mount><name>Acme</name></mount>
  <mount><name>Other</name></mount>
  <camera><maker>Acme</maker><model>One</model><mount>Acme</mount><cropfactor>1</cropfactor></camera>
  <camera><maker>Acme</maker><model>Two</model><mount>Acme</mount><cropfactor>1.5</cropfactor></camera>
  <lens>
    <maker>Acme</maker><model>Acme 24-70mm f/4</model><mount>Acme</mount><cropfactor>1</cropfactor>
    <calibration>
      <distortion model="ptlens" focal="24" a="0.0172" b="-0.0492" c="0"/>
      <distortion model="ptlens" focal="70" a="0" b="0.0061" c="0"/>
      <tca model="linear" focal="24" kr="1.0004" kb="0.9997"/>
      <vignetting model="pa" focal="24" aperture="4" distance="1000" k1="-0.55" k2="0.12" k3="-0.09"/>
    </calibration>
  </lens>
  <lens>
    <maker>Acme</maker><model>$prime</model><mount>Acme</mount><cropfactor>1</cropfactor>
    <calibration><distortion model="poly3" focal="50" k1="-0.01"/></calibration>
  </lens>
  <lens>
    <maker>Other</maker><model>Other 35mm f/2</model><mount>Other</mount><cropfactor>1</cropfactor>
    <calibration><distortion model="poly3" focal="35" k1="-0.01"/></calibration>
  </lens>
</lensdatabase>
''';

/// Values set by hand before.
const _manual = LensCorrectionParams(
  enabled: true,
  caRed: 1.01,
  distortionEnabled: true,
  distortionK1: 0.1,
  opticalCenterX: 0.52,
  vignettingEnabled: true,
  vignettingK1: -0.5,
);

class _Image extends ImageNotifier {
  _Image(this.path, this.image, this.metadata);
  final String path;
  final ui.Image image;
  final RawMetadata? metadata;

  @override
  Future<DecodedImageState?> build() async => DecodedImageState(
    path: path,
    uiImage: image,
    width: _grid.width,
    height: _grid.height,
    bitsPerChannel: 8,
    metadata: metadata,
    decodeTime: Duration.zero,
    convertTime: Duration.zero,
  );
}

RawMetadata _metadata({
  String model = 'One',
  String lens = 'Acme 24-70mm f/4',
  String lensMake = '',
  double focal = 24,
  double aperture = 4,
}) => RawMetadata(
  iso: 100,
  shutter: 0.01,
  aperture: aperture,
  focalLength: focal,
  cameraMake: 'Acme',
  cameraModel: model,
  lensModel: lens,
  lensMake: lensMake,
  timestamp: null,
  cameraWhiteBalance: const [1, 1, 1, 1],
);

void main() {
  late Directory dir;
  late ProviderContainer c;
  late ui.Image image;

  /// What reading the lens database returns. Replacing it replaces the file of the database.
  late LensfunData data;

  /// Cannot be read.
  late bool broken;
  var reads = 0;

  Future<LensfunData> parse(String xml) async {
    final folder = Directory(p.join(dir.path, 'lensfun'))..createSync();
    File(p.join(folder.path, 'a.xml')).writeAsStringSync(xml);
    return readLensfunDir(folder.path);
  }

  setUp(() async {
    loadTranslations('zh-CN');
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    addTearDown(() => SourceProbe.debugOverride = null);
    dir = Directory.systemTemp.createTempSync('e4pix_lens_section_');
    addTearDown(() => dir.deleteSync(recursive: true));
    data = await parse(_library());
    broken = false;
    reads = 0;
    LensfunDatabase.debugOverride = LensfunDatabase.forTest(
      dir.path,
      read: (_) async {
        reads++;
        if (broken) throw const FileSystemException('读不了');
        return data;
      },
    );
    addTearDown(() => LensfunDatabase.debugOverride = null);
    final pixels = Completer<ui.Image>();
    ui.decodeImageFromPixels(Uint8List(4 * 3 * 4), 4, 3, ui.PixelFormat.rgba8888, pixels.complete);
    image = await pixels.future;
    addTearDown(image.dispose);
  });

  /// Opens a photo whose document has the lens correction [_manual] and lays out the lens page.
  Future<void> open(WidgetTester tester, RawMetadata? metadata) async {
    final path = p.join(dir.path, 'a.jpg');
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
        imageNotifierProvider.overrideWith(() => _Image(path, image, metadata)),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    await tester.runAsync(() async {
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([path]);
      await c.read(imageNotifierProvider.future);
    });
    c.read(activeShotPathProvider.notifier).set(path);
    c
        .read(documentProvider.notifier)
        .applyLoaded(
          const EditDocument(
            source: _grid,
            geometry: DocumentGeometry(lens: _manual),
          ),
        );
    tester.view.physicalSize = const Size(400, 1400) * tester.view.devicePixelRatio;
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: MaterialApp(
          theme: appTheme(customColorScheme(0xFF888888)),
          home: const Scaffold(body: LensSection()),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> auto(WidgetTester tester) async {
    await tester.tap(find.text('自动'));
    await tester.pumpAndSettle();
  }

  LensCorrectionParams lens() => c.read(documentProvider).doc!.geometry.lens;
  LensAutoCorrection? expected(RawMetadata m) => autoLensCorrection(
    data,
    cameraMake: m.cameraMake,
    cameraModel: m.cameraModel,
    lensNames: [m.lensModel, m.lensMake],
    focalLength: m.focalLength,
    aperture: m.aperture,
    width: _grid.width,
    height: _grid.height,
  );
  Finder tile(String label) => find.byWidgetPredicate((w) => w is DevelopSliderTile && w.label == label);

  testWidgets('认得的：三样都照镜头库的，光心回正中间，说出是哪一支；撤销一次回去', (tester) async {
    final m = _metadata();
    await open(tester, m);
    expect(reads, 1, reason: '打开这一页就先读');
    await auto(tester);
    final want = expected(m)!;
    expect(lens(), want.params);
    expect((want.params.enabled, want.params.distortionEnabled, want.params.vignettingEnabled), (true, true, true));
    expect(want.params.distortionK1, greaterThan(0), reason: '桶形的往外拉');
    expect((lens().opticalCenterX, lens().opticalCenterY), (0.5, 0.5));
    expect(find.text('已按 Acme 24-70mm f/4 校正'), findsOneWidget);
    expect(reads, 1);

    c.read(documentProvider.notifier).undo();
    await tester.pumpAndSettle();
    expect(lens(), _manual);
  });

  testWidgets('镜头库里没有的那一样关掉、归零', (tester) async {
    await open(tester, _metadata(lens: 'Acme 50mm f/2', focal: 50));
    await auto(tester);
    expect(lens().distortionEnabled, isTrue);
    expect((lens().enabled, lens().caRed, lens().caBlue), (false, 1, 1));
    expect((lens().vignettingEnabled, lens().vignettingK1), (false, 0));
    expect(find.text('已按 Acme 50mm f/2 校正'), findsOneWidget);
  });

  testWidgets('光圈不知道：不做暗角，别的照做', (tester) async {
    await open(tester, _metadata(aperture: 0));
    await auto(tester);
    expect((lens().enabled, lens().distortionEnabled, lens().vignettingEnabled), (true, true, false));
  });

  testWidgets('镜头的名字记在厂名那一栏的机身', (tester) async {
    await open(tester, _metadata(lens: '', lensMake: 'Acme 24-70mm f/4'));
    await auto(tester);
    expect(find.text('已按 Acme 24-70mm f/4 校正'), findsOneWidget);
  });

  for (final (why, m, said) in [
    ('没有这支镜头', _metadata(lens: 'Acme 85mm f/1.4', focal: 85), '无镜头配置文件：One / Acme 85mm f/1.4'),
    ('装不上这台机身', _metadata(lens: 'Other 35mm f/2', focal: 35), '无镜头配置文件：One / Other 35mm f/2'),
    ('没有写镜头', _metadata(lens: ' '), '无镜头配置文件：One / —'),
    ('没有这台机身', _metadata(model: 'Nine'), '无镜头配置文件：Nine / Acme 24-70mm f/4'),
  ]) {
    testWidgets('认不出（$why）：什么都不动，说一句', (tester) async {
      await open(tester, m);
      final before = c.read(documentProvider);
      await auto(tester);
      expect(c.read(documentProvider).doc, same(before.doc));
      expect(c.read(documentProvider).canUndo, before.canUndo);
      expect(find.text(said), findsOneWidget);
    });
  }

  testWidgets('没有拍摄信息', (tester) async {
    await open(tester, null);
    await auto(tester);
    expect(lens(), _manual);
    expect(find.text('无镜头信息'), findsOneWidget);
  });

  testWidgets('更新过镜头库：再点用的是新的', (tester) async {
    await open(tester, _metadata(lens: 'Acme 50mm f/1.4', focal: 50));
    await auto(tester);
    expect(lens(), _manual);
    data = (await tester.runAsync(() => parse(_library(prime: 'Acme 50mm f/1.4'))))!;
    LensfunDatabase.instance.invalidate();
    ScaffoldMessenger.of(tester.element(find.byType(LensSection))).clearSnackBars();
    await tester.pumpAndSettle();
    await auto(tester);
    expect(find.text('已按 Acme 50mm f/1.4 校正'), findsOneWidget);
    expect(reads, 2);
  });

  testWidgets('镜头库读不了：说一句，不动文档；好了之后再点就行', (tester) async {
    broken = true;
    await open(tester, _metadata());
    expect(find.byType(SnackBar), findsNothing, reason: '打开这一页时先不说');
    await auto(tester);
    expect(find.text('无法加载 LensFun 数据库'), findsOneWidget);
    expect(lens(), _manual);
    broken = false;
    ScaffoldMessenger.of(tester.element(find.byType(LensSection))).clearSnackBars();
    await tester.pumpAndSettle();
    await auto(tester);
    expect(find.text('已按 Acme 24-70mm f/4 校正'), findsOneWidget);
  });

  testWidgets('畸变的几个滑块：缩放在最前面，双击回 1；超出滑块的数照样留着', (tester) async {
    await open(tester, _metadata());
    c
        .read(documentProvider.notifier)
        .apply(
          (d) => d.copyWith(
            geometry: d.geometry.copyWith(lens: _manual.copyWith(distortionScale: 1.12, distortionK4: 2.5)),
          ),
        );
    await tester.pumpAndSettle();
    final order = ['缩放', 'K1', 'K2', 'K3', 'K4', 'K5'];
    final tops = [for (final label in order) tester.getTopLeft(tile(label).first).dy];
    expect(tops, [...tops]..sort());
    expect(find.descendant(of: tile('K4'), matching: find.text('+2.5000')), findsOneWidget);

    // Press, wait and release: the thumb stays at the end, and the value must not be clamped to
    // 0.5.
    final slider = find.descendant(of: tile('K4'), matching: find.byType(TrackedSlider));
    final press = await tester.startGesture(tester.getCenter(slider));
    await tester.pump(const Duration(milliseconds: 600));
    await press.up();
    await tester.pumpAndSettle();
    expect(lens().distortionK4, 2.5);

    final value = find.descendant(of: tile('缩放'), matching: find.text('1.120'));
    await tester.tap(value);
    await tester.pump(kDoubleTapMinTime);
    await tester.tap(value);
    await tester.pumpAndSettle();
    expect(lens().distortionScale, 1);
  });
}
