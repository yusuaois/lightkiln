// Applying a preset changes only the global parameters that a .xmp preset can express and keeps all
// other edits. Exposure, white balance, sharpening and noise reduction are kept too when the preset
// does not set them. "Original" resets all develop parameters and keeps only geometry, local
// adjustments, retouch strokes and super-resolution settings.
//
// Follows the real path: PresetNotifier.build releases the bundled .xmp files to a temporary
// documents folder and parses them, and apply() writes to the current document through
// DocumentNotifier.applyV1Global. A v1 document is loaded with the migration used for sidecars and
// the result is compared in its v1 global view. Local adjustments, retouch layers and unknown data
// are checked separately.

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as path_pkg;

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/brushes/clone_stamp/clone_stamp_model.dart';
import 'package:lightkiln/core/document/document.dart' show EditDocument, SourceInfo;
import 'package:lightkiln/core/models/adjustment_params.dart';
import 'package:lightkiln/core/models/crop_params.dart';
import 'package:lightkiln/core/models/grain_params.dart';
import 'package:lightkiln/core/models/hsl_bands.dart';
import 'package:lightkiln/core/models/lens_correction_params.dart';
import 'package:lightkiln/core/models/local_adjustment.dart';
import 'package:lightkiln/core/models/mask_shape.dart';
import 'package:lightkiln/core/models/perspective_params.dart';
import 'package:lightkiln/core/models/rgb_curves.dart';
import 'package:lightkiln/core/models/tone_curve.dart';
import 'package:lightkiln/core/models/v1_document_interop.dart';
import 'package:lightkiln/persistence/migrations/v1_to_v2.dart';
import 'package:lightkiln/persistence/tolerant_json.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';

/// Global parameters a .xmp preset can express (the fields mapped by XmpImport.parse). curves holds
/// only master, red, green and blue, and grain only amount; they are compared below.
const _presetKeys = {
  'exposure',
  'temperature',
  'tint',
  'contrast',
  'highlights',
  'shadows',
  'whites',
  'blacks',
  'saturation',
  'vibrance',
  'sharpenAmount',
  'sharpenRadius',
  'denoiseLuma',
  'denoiseColor',
  'hsl',
  'curves',
  'grain',
};

/// Corrections that belong to a photo: field in the .xmp → parameter key. A group of which the
/// preset sets nothing keeps the values of the photo.
const _corrections = [
  {'Exposure2012': 'exposure'},
  {'Temperature': 'temperature', 'Tint': 'tint'},
  {'Sharpness': 'sharpenAmount', 'SharpenRadius': 'sharpenRadius'},
  {'LuminanceSmoothing': 'denoiseLuma', 'ColorNoiseReduction': 'denoiseColor'},
];

/// Keys that keep the photo's values when [xmp], not saved by Lightkiln, is applied.
Set<String> _keptBy(String xmp) => {
  for (final group in _corrections)
    if (!group.keys.any((field) => xmp.contains('crs:$field='))) ...group.values,
};

/// A custom preset with every kind of mapped field (basic, HSL, curves, grain).
const _fullPresetXmp = '''
<x:xmpmeta xmlns:x="adobe:ns:meta/">
  <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
    <rdf:Description xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"
      crs:Exposure2012="-0.70"
      crs:Contrast2012="+30"
      crs:Temperature="6800"
      crs:LuminanceSmoothing="12"
      crs:SaturationAdjustmentBlue="-40"
      crs:GrainAmount="35">
      <crs:ToneCurvePV2012>
        <rdf:Seq>
          <rdf:li>0, 20</rdf:li>
          <rdf:li>255, 235</rdf:li>
        </rdf:Seq>
      </crs:ToneCurvePV2012>
    </rdf:Description>
  </rdf:RDF>
</x:xmpmeta>
''';

/// A document with all kinds of edits.
final _doc = AdjustmentParams(
  exposure: 1.5,
  temperature: 4200,
  tint: 7,
  contrast: 12,
  highlights: -30,
  shadows: 25,
  whites: 5,
  blacks: -5,
  saturation: 10,
  vibrance: 15,
  sharpenAmount: 40,
  sharpenRadius: 1.5,
  sharpenMasking: 60,
  denoiseLuma: 20,
  denoiseColor: 30,
  lutNameA: 'film.cube',
  lutIntensity: 0.6,
  lutNameB: 'tone.cube',
  lutIntensityB: 0.4,
  curves: const RgbCurves(
    master: ToneCurve([Offset2(0, 0), Offset2(0.5, 0.6), Offset2(1, 1)]),
    luminance: ToneCurve([Offset2(0, 0.1), Offset2(1, 0.9)]),
  ),
  hsl: const HslBands(sats: [10, 0, 0, 0, 0, 0, 0, 0]),
  grain: const GrainParams(amount: 20, size: 3.0, redRatio: 1.1),
  crop: const CropParams(
    x: 0.1,
    y: 0.05,
    width: 0.8,
    height: 0.9,
    orientation: 1,
  ),
  locals: const [
    LocalAdjustment(
      id: 'm_1',
      name: 'Linear 1',
      mask: LinearGradientMask(startX: 0.5, startY: 0, endX: 0.5, endY: 1),
    ),
  ],
  lensCorrection: const LensCorrectionParams(
    enabled: true,
    distortionEnabled: true,
    distortionK1: 0.05,
    distortionScale: 1.04,
    vignettingEnabled: true,
    vignettingK1: 0.3,
  ),
  perspective: const PerspectiveParams(topLeftX: 0.05, topRightX: 0.95),
  srEnabled: true,
  srScale: 4, // Differs from the default only to check that "Original" keeps it.
  brushMarks: {
    'spot_removal': [
      SpotMark(
        source: const Offset(0.1, 0.1),
        target: const Offset(0.2, 0.2),
        createdAt: DateTime.utc(2026, 10, 1),
      ),
    ],
  },
  unknownBrushMarks: {
    'future_brush': [
      UnknownJson(const {'x': 1}),
    ],
  },
);

const _grid = SourceInfo(600, 400);

/// [_doc] as v2, through the migration used for v1 sidecars.
EditDocument _docV2([AdjustmentParams? p]) => V1ToV2.toModel(
  {'version': 1, 'params': (p ?? _doc).toJson()},
  _grid,
  const {},
).document;

/// Global fields of the v1 view. Local adjustments and brush marks are compared separately.
const _localKeys = {'locals', 'brushMarks'};

/// Records every photo change. `ActiveFilePathNotifier.set` starts loading the photo's LUT into the
/// cache, and `addFiles` does not wait for it. Listing the LUT library creates a `luts` folder in
/// the application support folder, which is the temp folder here. Without waiting, that could happen
/// while tearDown deletes the folder, so that the deletion fails, or after it, so that the folder
/// comes back. tearDown therefore waits for these changes first.
class _TrackedActivePath extends ActiveFilePathNotifier {
  final pending = <Future<void>>[];

  @override
  Future<void> set(String? newPath) {
    final done = super.set(newPath);
    pending.add(done);
    return done;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
  late Directory docs;
  // Not disposed: TetherSessionNotifier reads its state after an await in onDispose, which throws
  // when the container is destroyed. In the app the root ProviderScope is never destroyed.
  late ProviderContainer container;
  late _TrackedActivePath activePath;

  setUp(() async {
    docs = await Directory.systemTemp.createTemp('lightkiln_preset_test_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProvider, (_) async => docs.path);
    // Auto-save is off: only the change of the document matters here, no sidecar is written.
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    PackageInfo.setMockInitialValues(
      appName: 'Lightkiln',
      packageName: 'lightkiln',
      version: 'test',
      buildNumber: '0',
      buildSignature: '',
    );
    await Directory('${docs.path}/Lightkiln/presets').create(recursive: true);
    await File(
      '${docs.path}/Lightkiln/presets/Test Full.xmp',
    ).writeAsString(_fullPresetXmp);
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    activePath = _TrackedActivePath();
    container = _container(activePath);
  });

  tearDown(() async {
    // Delete the folder only after the photo changes that nobody waits for are done, with their LUT
    // loading (see _TrackedActivePath). Do not retry: a failed deletion means something is still
    // writing there, which has to be found.
    await Future.wait(activePath.pending);
    SourceProbe.debugOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProvider, null);
    await docs.delete(recursive: true);
    expect(docs.existsSync(), isFalse);
  });

  /// Opens a photo with fake content and loads [doc]. Overriding activeSourceInfoProvider simulates
  /// the end of decoding.
  Future<void> open(EditDocument doc) async {
    final photo = path_pkg.join(docs.path, 'photo.jpg');
    if (!File(photo).existsSync()) File(photo).writeAsBytesSync([0, 1, 2, 3]);
    await container.read(shotsNotifierProvider.notifier).addFiles([photo]);
    container.listen(documentProvider, (_, _) {});
    container.read(documentProvider.notifier).applyLoaded(doc);
  }

  late EditDocument before;

  /// Opens a document and applies a preset. Returns the result as a document and as its v1 global
  /// view, and the parameters parsed from the preset itself.
  Future<(AdjustmentParams, AdjustmentParams, EditDocument)> applyPreset(
    String id, {
    AdjustmentParams? on,
  }) async {
    final presets = await container.read(presetNotifierProvider.future);
    final preset = presets.firstWhere((p) => p.id == id);
    before = _docV2(on);
    await open(before);
    container.read(presetNotifierProvider.notifier).apply(id);
    final after = container.read(documentProvider).doc!;
    return (after.v1Global, preset.params, after);
  }

  /// Checks that local adjustments, retouch layers (v1 brush marks) and unknown data are unchanged.
  void expectNonGlobalKept(EditDocument after) {
    expect(identical(after.locals, before.locals), isTrue);
    expect(after.retouch, before.retouch);
    expect(after.retouch.layers, isNotEmpty, reason: 'the document does have retouch strokes');
    expect(after.extras, before.extras);
    expect(after.extras.isEmpty, isFalse, reason: 'unreadable brush marks are in extras');
  }

  /// Names of the fields outside the preset that differ from the document.
  List<String> changedNonPresetFields(AdjustmentParams after) {
    final a = after.toJson(), d = _doc.toJson();
    return [
      for (final k in d.keys)
        if (!_presetKeys.contains(k) &&
            !_localKeys.contains(k) &&
            jsonEncode(a[k]) != jsonEncode(d[k]))
          k,
      if (after.curves.luminance != _doc.curves.luminance) 'curves.luminance',
      if (after.grain.copyWith(amount: _doc.grain.amount) != _doc.grain)
        'grain (other than amount)',
    ];
  }

  test('"Original" resets all develop parameters and keeps only geometry, local adjustments, retouch strokes and super-resolution settings', () async {
    final (after, _, doc) = await applyPreset('origin');
    const kept = {
      'crop',
      'lensCorrection',
      'perspective',
      'srEnabled', // Super-resolution decides the export size and is not part of develop.
      'srScale',
    };
    final a = after.toJson(),
        d = _doc.toJson(),
        n = AdjustmentParams.neutral.toJson();
    expect([
      for (final k in n.keys)
        if (!_localKeys.contains(k) &&
            jsonEncode(a[k]) != jsonEncode(kept.contains(k) ? d[k] : n[k]))
          k,
    ], isEmpty);
    expectNonGlobalKept(doc);
    // These parameters are not neutral in the document, so the comparison above is not empty.
    expect([
      for (final k in n.keys)
        if (jsonEncode(d[k]) == jsonEncode(n[k])) k,
    ], isEmpty);
  });

  for (final id in ['Test Full', 'Kodak Tri-X 400']) {
    group('preset $id', () {
      test('edits outside the preset are unchanged: brush marks, lens, perspective, local adjustments, crop', () async {
        final (after, _, doc) = await applyPreset(id);
        expect(changedNonPresetFields(after), isEmpty);
        expectNonGlobalKept(doc);
        expect(after.lensCorrection, _doc.lensCorrection);
        expect(after.perspective, _doc.perspective);
        expect(after.crop, _doc.crop);
      });

      test("global parameters take the values of the preset; unset ones become neutral, and unset corrections keep the photo's values", () async {
        final (after, preset, _) = await applyPreset(id);
        final kept = _keptBy(File('${docs.path}/Lightkiln/presets/$id.xmp').readAsStringSync());
        expect(kept, isNotEmpty);
        final a = after.toJson(), p = preset.toJson(), d = _doc.toJson();
        final differ = [
          for (final k in _presetKeys)
            if (k != 'curves' &&
                k != 'grain' &&
                jsonEncode(a[k]) != jsonEncode(kept.contains(k) ? d[k] : p[k]))
              k,
        ];
        expect(differ, isEmpty);
        expect(after.grain.amount, preset.grain.amount);
        final c = after.curves, pc = preset.curves;
        expect(
          [c.master, c.red, c.green, c.blue],
          [pc.master, pc.red, pc.green, pc.blue],
        );
      });
    });
  }

  group('corrections the preset does not set:', () {
    /// A photo with exposure, white balance, sharpening and noise reduction adjusted.
    final corrected = AdjustmentParams.neutral.copyWith(
      exposure: 1,
      temperature: 6500,
      tint: 8,
      contrast: 30,
      sharpenAmount: 40,
      sharpenRadius: 1.5,
      denoiseColor: 25,
    );
    const curve =
        '<crs:ToneCurvePV2012><rdf:Seq><rdf:li>0, 20</rdf:li><rdf:li>255, 235</rdf:li></rdf:Seq></crs:ToneCurvePV2012>';

    String xmp(String attributes, {String body = '', String tk = ''}) =>
        '<x:xmpmeta xmlns:x="adobe:ns:meta/"$tk>'
        '<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">'
        '<rdf:Description xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/" $attributes>$body</rdf:Description>'
        '</rdf:RDF></x:xmpmeta>';

    Future<AdjustmentParams> applyXmp(String content) async {
      File('${docs.path}/Lightkiln/presets/Mine.xmp').writeAsStringSync(content);
      return (await applyPreset('Mine', on: corrected)).$1;
    }

    List<num> corrections(AdjustmentParams p) =>
        [p.exposure, p.temperature, p.tint, p.sharpenAmount, p.sharpenRadius, p.denoiseLuma, p.denoiseColor];

    test('a preset with only curves keeps all four groups and resets the rest, and one undo returns to before', () async {
      final after = await applyXmp(xmp('', body: curve));
      expect(after.curves.master.points.first.y, closeTo(20 / 255, 1e-9));
      expect(corrections(after), corrections(corrected));
      expect(after.contrast, 0);

      container.read(documentProvider.notifier).undo();
      expect(container.read(documentProvider).doc!.develop, before.develop);
    });

    test('with one field of a group set, the whole group follows the preset and the unset one takes its default', () async {
      expect(corrections(await applyXmp(xmp('crs:Exposure2012="-0.50"'))), [-0.5, 6500, 8, 40, 1.5, 0, 25]);
    });

    test('only tint set', () async {
      expect(corrections(await applyXmp(xmp('crs:Tint="-5"'))), [1, 5500, -5, 40, 1.5, 0, 25]);
    });

    test('only the amount of sharpening set', () async {
      expect(corrections(await applyXmp(xmp('crs:Sharpness="30"'))), [1, 6500, 8, 20, 1, 0, 25]);
    });

    test('only luma denoise set', () async {
      expect(corrections(await applyXmp(xmp('crs:LuminanceSmoothing="10"'))), [1, 6500, 8, 40, 1.5, 10, 0]);
    });

    for (final (name, content) in [
      ('current format', xmp('crs:Contrast2012="+10.00"', tk: ' x:xmptk="Lightkiln 2"')),
      ('current format, former name of the app', xmp('crs:Contrast2012="+10.00"', tk: ' x:xmptk="e4pix 2"')),
      (
        'format of 2.10.1',
        '<?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?>\n${xmp('crs:Contrast2012="+10.00"')}\n<?xpacket end="w"?>\n',
      ),
    ]) {
      test('a preset saved by Lightkiln omits values of 0, and applying it sets them back to 0 ($name)', () async {
        final after = await applyXmp(content);
        expect(after.contrast, 10);
        expect(corrections(after), corrections(AdjustmentParams.neutral));
      });
    }

    test('saved as a preset and applied to another photo: the same values as when it was saved', () async {
      await container.read(presetNotifierProvider.future);
      await container
          .read(presetNotifierProvider.notifier)
          .saveCurrentAs('Saved', params: AdjustmentParams.neutral.copyWith(contrast: 10));
      final (after, _, _) = await applyPreset('Saved', on: corrected);
      expect(after.contrast, 10);
      expect(corrections(after), corrections(AdjustmentParams.neutral));
    });

    test('"Original" still resets everything', () async {
      final (after, _, _) = await applyPreset('origin', on: corrected);
      expect(corrections(after), corrections(AdjustmentParams.neutral));
    });
  });

  test('save a preset, open it again and apply it: blacks are unchanged', () async {
    await container.read(presetNotifierProvider.future);
    await open(_docV2(_doc.copyWith(blacks: 30, curves: const RgbCurves())));
    final saved = container.read(documentProvider).doc!.v1Global.blacks;
    expect(saved.abs(), 30);
    await container.read(presetNotifierProvider.notifier).saveCurrentAs('Saved Blacks');

    await open(_docV2());
    final reopened = ProviderContainer();
    addTearDown(reopened.dispose);
    final preset = (await reopened.read(presetNotifierProvider.future)).firstWhere((p) => p.id == 'Saved Blacks');
    container.read(documentProvider.notifier).applyV1Global(preset.applyTo);
    expect(container.read(documentProvider).doc!.v1Global.blacks, saved);
  });

  test('save a preset and load it again: the curves match (the .xmp has integers 0..255, so within half a level)', () async {
    const curves = RgbCurves(
      master: ToneCurve([Offset2(0, 0), Offset2(0.25, 0.3), Offset2(1, 1)]),
      red: ToneCurve([Offset2(0, 0.1), Offset2(0.6, 0.55), Offset2(1, 0.95)]),
      green: ToneCurve([
        Offset2(0, 0),
        Offset2(0.123, 0.2),
        Offset2(0.8, 0.85),
        Offset2(1, 1),
      ]),
      blue: ToneCurve([Offset2(0, 0.05), Offset2(1, 0.9)]),
      luminance: ToneCurve([Offset2(0, 0.1), Offset2(1, 0.9)]),
    );
    await container.read(presetNotifierProvider.future);
    await open(_docV2(_doc.copyWith(curves: curves)));
    await container
        .read(presetNotifierProvider.notifier)
        .saveCurrentAs('Saved Curves');

    // A new container reads the .xmp files from the preset folder again.
    final reloaded = (await ProviderContainer().read(
      presetNotifierProvider.future,
    )).firstWhere((p) => p.id == 'Saved Curves').params.curves;
    const tol = 0.5 / 255 + 1e-9;
    for (final (name, saved, loaded) in [
      ('master', curves.master, reloaded.master),
      ('red', curves.red, reloaded.red),
      ('green', curves.green, reloaded.green),
      ('blue', curves.blue, reloaded.blue),
    ]) {
      expect(loaded.points.length, saved.points.length, reason: name);
      for (var i = 0; i < saved.points.length; i++) {
        expect(loaded.points[i].x, closeTo(saved.points[i].x, tol));
        expect(loaded.points[i].y, closeTo(saved.points[i].y, tol));
      }
    }
    // A .xmp preset has no luminance curve, since Adobe has no such field. Applying it keeps the
    // current one.
    expect(reloaded.luminance.isIdentity, isTrue);
  });

  test('every kind of field in the custom preset is parsed, so the comparisons above are not empty', () async {
    final (after, _, _) = await applyPreset('Test Full');
    expect(after.exposure, -0.7);
    expect(after.contrast, 30);
    expect(after.temperature, 6800);
    expect(after.denoiseLuma, 12);
    expect(after.hsl.sats[HslBand.blue.index], -40);
    expect(after.grain.amount, 35);
    expect(after.curves.master.points.first.y, closeTo(20 / 255, 1e-9));
    // Mapped fields that the preset does not set become neutral and are not added to the document's
    // values.
    expect(after.highlights, 0);
    expect(after.hsl.sats[0], 0);
    // Of the white balance only the temperature is set, so the tint is neutral too. Nothing of
    // sharpening is set, so the photo's values stay.
    expect(after.tint, 0);
    expect(after.sharpenAmount, _doc.sharpenAmount);

    final (triX, _, _) = await applyPreset('Kodak Tri-X 400');
    expect(triX.grain.amount, greaterThan(0));
    expect(triX.temperature, _doc.temperature);
  });
}

ProviderContainer _container(_TrackedActivePath activePath) => ProviderContainer(
  overrides: [
    activeSourceInfoProvider.overrideWith(
      (ref) => ref.watch(activeShotPathProvider) == null ? null : _grid,
    ),
    activeFilePathProvider.overrideWith(() => activePath),
  ],
);
