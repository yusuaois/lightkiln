// 应用预设：只改 .xmp 预设能表达的全局参数，其余编辑原样保留；
// 「原图」重置全部调色参数，只保留几何、局部调整、修饰笔画和超分设置
//
// 走真实调用路径：PresetNotifier.build 把内置 .xmp 释放到临时「文档目录」再解析，
// apply() 经 currentParamsNotifierProvider.update 写入当前参数。

import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/brushes/clone_stamp/clone_stamp_model.dart';
import 'package:e4pix/core/models/adjustment_params.dart';
import 'package:e4pix/core/models/crop_params.dart';
import 'package:e4pix/core/models/grain_params.dart';
import 'package:e4pix/core/models/hsl_bands.dart';
import 'package:e4pix/core/models/lens_correction_params.dart';
import 'package:e4pix/core/models/local_adjustment.dart';
import 'package:e4pix/core/models/mask_shape.dart';
import 'package:e4pix/core/models/perspective_params.dart';
import 'package:e4pix/core/models/rgb_curves.dart';
import 'package:e4pix/core/models/tone_curve.dart';
import 'package:e4pix/persistence/tolerant_json.dart';
import 'package:e4pix/state/providers.dart';

/// .xmp 预设能表达的全局参数（XmpImport.parse 映射的字段）。
/// curves 只含 master / red / green / blue，grain 只含 amount，下面单独比较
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

/// 自定义预设：每类映射字段都有（基础、HSL、曲线、颗粒）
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

/// 一份有各种编辑的文档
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
    vignettingEnabled: true,
    vignettingK1: 0.3,
  ),
  perspective: const PerspectiveParams(topLeftX: 0.05, topRightX: 0.95),
  srEnabled: true,
  srScale: 4, // 只为和默认值不同，检验「原图」保留它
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
  late Directory docs;
  // 不 dispose：TetherSessionNotifier 的 onDispose 在 await 之后读 state，
  // 容器销毁时会抛异常（app 里根 ProviderScope 不销毁，所以不会触发）
  late ProviderContainer container;

  setUp(() async {
    docs = await Directory.systemTemp.createTemp('e4pix_preset_test_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProvider, (_) async => docs.path);
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'e4pix',
      packageName: 'e4pix',
      version: 'test',
      buildNumber: '0',
      buildSignature: '',
    );
    await Directory('${docs.path}/presets').create();
    await File(
      '${docs.path}/presets/Test Full.xmp',
    ).writeAsString(_fullPresetXmp);
    container = ProviderContainer();
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProvider, null);
    await docs.delete(recursive: true);
  });

  /// 打开文档、应用预设，返回结果和预设本身解析出的参数
  Future<(AdjustmentParams, AdjustmentParams)> applyPreset(String id) async {
    final presets = await container.read(presetNotifierProvider.future);
    final preset = presets.firstWhere((p) => p.id == id);
    container.read(currentParamsNotifierProvider.notifier).update(_doc);
    container.read(presetNotifierProvider.notifier).apply(id);
    return (container.read(currentParamsNotifierProvider), preset.params);
  }

  /// 预设之外的字段里，和文档不一样的字段名
  List<String> changedNonPresetFields(AdjustmentParams after) {
    final a = after.toJson(), d = _doc.toJson();
    return [
      for (final k in d.keys)
        if (!_presetKeys.contains(k) && jsonEncode(a[k]) != jsonEncode(d[k])) k,
      if (after.curves.luminance != _doc.curves.luminance) 'curves.luminance',
      if (after.grain.copyWith(amount: _doc.grain.amount) != _doc.grain)
        'grain（amount 以外）',
    ];
  }

  test('「原图」：调色参数全部回到中性值，只保留几何、局部调整、修饰笔画和超分设置', () async {
    final (after, _) = await applyPreset('origin');
    const kept = {
      'crop',
      'lensCorrection',
      'perspective',
      'locals',
      'brushMarks', // toJson 里也包含读不懂的 marks
      'srEnabled', // 超分决定导出尺寸，不属于调色
      'srScale',
    };
    final a = after.toJson(),
        d = _doc.toJson(),
        n = AdjustmentParams.neutral.toJson();
    expect([
      for (final k in n.keys)
        if (jsonEncode(a[k]) != jsonEncode(kept.contains(k) ? d[k] : n[k])) k,
    ], isEmpty);
    expect(after.unknownBrushMarks, _doc.unknownBrushMarks);
    // 文档里这些参数确实不是中性值，上面的比较不是空比较
    expect([
      for (final k in n.keys)
        if (jsonEncode(d[k]) == jsonEncode(n[k])) k,
    ], isEmpty);
  });

  for (final id in ['Test Full', 'Kodak Tri-X 400']) {
    group('预设 $id', () {
      test('画笔 marks、镜头、透视、局部调整、裁剪等预设之外的编辑不变', () async {
        final (after, _) = await applyPreset(id);
        expect(changedNonPresetFields(after), isEmpty);
        expect(after.brushMarks, _doc.brushMarks);
        expect(after.unknownBrushMarks, _doc.unknownBrushMarks);
        expect(after.lensCorrection, _doc.lensCorrection);
        expect(after.perspective, _doc.perspective);
        expect(after.locals, _doc.locals);
        expect(after.crop, _doc.crop);
      });

      test('预设能表达的全局参数全部取预设的值（预设没写的回到中性值）', () async {
        final (after, preset) = await applyPreset(id);
        final a = after.toJson(), p = preset.toJson();
        final differ = [
          for (final k in _presetKeys)
            if (k != 'curves' &&
                k != 'grain' &&
                jsonEncode(a[k]) != jsonEncode(p[k]))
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

  test('保存预设 → 重新加载：曲线一致（.xmp 里是 0..255 整数，误差不超过半级）', () async {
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
    container
        .read(currentParamsNotifierProvider.notifier)
        .update(_doc.copyWith(curves: curves));
    await container
        .read(presetNotifierProvider.notifier)
        .saveCurrentAs('Saved Curves');

    // 新容器从预设目录重新读 .xmp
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
    // .xmp 预设不含亮度曲线（Adobe 没有对应字段），应用时保留当前的
    expect(reloaded.luminance.isIdentity, isTrue);
  });

  test('自定义预设的各类字段确实被解析出来（防止上面的比较变成空比较）', () async {
    final (after, _) = await applyPreset('Test Full');
    expect(after.exposure, -0.7);
    expect(after.contrast, 30);
    expect(after.temperature, 6800);
    expect(after.denoiseLuma, 12);
    expect(after.hsl.sats[HslBand.blue.index], -40);
    expect(after.grain.amount, 35);
    expect(after.curves.master.points.first.y, closeTo(20 / 255, 1e-9));
    // 预设没写的映射字段回到中性值，不和文档原来的值叠加
    expect(after.highlights, 0);
    expect(after.hsl.sats[0], 0);

    final (triX, _) = await applyPreset('Kodak Tri-X 400');
    expect(triX.grain.amount, greaterThan(0));
    expect(triX.temperature, AdjustmentParams.neutral.temperature);
  });
}
