// 应用预设：只改 .xmp 预设能表达的全局参数，其余编辑原样保留；预设没写的曝光、白平衡、锐化、降噪也保留；
// 「原图」重置全部调色参数，只保留几何、局部调整、修饰笔画和超分设置
//
// 走真实调用路径：PresetNotifier.build 把内置 .xmp 释放到临时「文档目录」再解析，
// apply() 经 DocumentNotifier.applyV1Global 写入当前文档（5c 起 app 的状态是文档 v2：
// 这份 v1 文档按读 sidecar 时的迁移规则换成 v2 后载入，结果按它的 v1 全局视图比较，
// 局部调整、修饰层、读不懂的数据另外核对没有变）。

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as path_pkg;

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/brushes/clone_stamp/clone_stamp_model.dart';
import 'package:e4pix/core/document/document.dart' show EditDocument, SourceInfo;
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
import 'package:e4pix/core/models/v1_document_interop.dart';
import 'package:e4pix/persistence/migrations/v1_to_v2.dart';
import 'package:e4pix/persistence/tolerant_json.dart';
import 'package:e4pix/services/image/source_probe.dart';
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

/// 对一张照片的修正：.xmp 里的字段 → 参数的键。一组里一个都没写，整组保留照片现在的
const _corrections = [
  {'Exposure2012': 'exposure'},
  {'Temperature': 'temperature', 'Tint': 'tint'},
  {'Sharpness': 'sharpenAmount', 'SharpenRadius': 'sharpenRadius'},
  {'LuminanceSmoothing': 'denoiseLuma', 'ColorNoiseReduction': 'denoiseColor'},
];

/// 套用 [xmp]（不是 e4pix 存的）时保留照片现在的那些键
Set<String> _keptBy(String xmp) => {
  for (final group in _corrections)
    if (!group.keys.any((field) => xmp.contains('crs:$field='))) ...group.values,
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
    distortionScale: 1.04,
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

const _grid = SourceInfo(600, 400);

/// [_doc] 换成 v2（与读 v1 sidecar 时同一套迁移）
EditDocument _docV2([AdjustmentParams? p]) => V1ToV2.toModel(
  {'version': 1, 'params': (p ?? _doc).toJson()},
  _grid,
  const {},
).document;

/// 文档 v1 视图里的全局字段（局部调整、画笔 marks 另外比较）
const _localKeys = {'locals', 'brushMarks'};

/// 记下每一次切图。`ActiveFilePathNotifier.set` 是异步的：它先把目标图的 LUT 预加载进缓存再切，`addFiles`
/// 故意不等它（fire-and-forget）。预加载要列 LUT 库，`LutLibrary` 这时会在「应用支持目录」下建 `luts` 目录——
/// 测试里那就是临时目录。测试不等它的话，它在用例结束之后才建：正好落在 tearDown 删临时目录的过程中，删除就
/// 报「目录不是空的」（Windows 上 errno 145，机器忙时更容易撞上）；落在删完之后，就把临时目录又建了回来
/// （%TEMP% 里留下一个只有 `luts` 的目录）。所以 tearDown 先等这些切图做完再删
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
  // 不 dispose：TetherSessionNotifier 的 onDispose 在 await 之后读 state，
  // 容器销毁时会抛异常（app 里根 ProviderScope 不销毁，所以不会触发）
  late ProviderContainer container;
  late _TrackedActivePath activePath;

  setUp(() async {
    docs = await Directory.systemTemp.createTemp('e4pix_preset_test_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProvider, (_) async => docs.path);
    // 自动保存关掉：这里只看预设怎么改文档，不写 sidecar
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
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
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    activePath = _TrackedActivePath();
    container = _container(activePath);
  });

  tearDown(() async {
    // 产品里没有人等的切图（连同它的 LUT 预加载）做完之后再删目录，见 _TrackedActivePath。
    // 不靠重试：删不掉说明还有人在往里写，那是要查的
    await Future.wait(activePath.pending);
    SourceProbe.debugOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProvider, null);
    await docs.delete(recursive: true);
    expect(docs.existsSync(), isFalse);
  });

  /// 打开一张图（假字节；「解码完成」由覆盖 activeSourceInfoProvider 模拟），载入 [doc]
  Future<void> open(EditDocument doc) async {
    final photo = path_pkg.join(docs.path, 'photo.jpg');
    if (!File(photo).existsSync()) File(photo).writeAsBytesSync([0, 1, 2, 3]);
    await container.read(shotsNotifierProvider.notifier).addFiles([photo]);
    container.listen(documentProvider, (_, _) {});
    container.read(documentProvider.notifier).applyLoaded(doc);
  }

  late EditDocument before;

  /// 打开文档、应用预设，返回结果（文档和它的 v1 全局视图）和预设本身解析出的参数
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

  /// 局部调整、修饰层（v1 的画笔 marks）、读不懂的数据都没有变
  void expectNonGlobalKept(EditDocument after) {
    expect(identical(after.locals, before.locals), isTrue);
    expect(after.retouch, before.retouch);
    expect(after.retouch.layers, isNotEmpty, reason: '文档里确实有修饰笔画');
    expect(after.extras, before.extras);
    expect(after.extras.isEmpty, isFalse, reason: '读不懂的画笔 marks 在 extras 里');
  }

  /// 预设之外的字段里，和文档不一样的字段名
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
        'grain（amount 以外）',
    ];
  }

  test('「原图」：调色参数全部回到中性值，只保留几何、局部调整、修饰笔画和超分设置', () async {
    final (after, _, doc) = await applyPreset('origin');
    const kept = {
      'crop',
      'lensCorrection',
      'perspective',
      'srEnabled', // 超分决定导出尺寸，不属于调色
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
    // 文档里这些参数确实不是中性值，上面的比较不是空比较
    expect([
      for (final k in n.keys)
        if (jsonEncode(d[k]) == jsonEncode(n[k])) k,
    ], isEmpty);
  });

  for (final id in ['Test Full', 'Kodak Tri-X 400']) {
    group('预设 $id', () {
      test('画笔 marks、镜头、透视、局部调整、裁剪等预设之外的编辑不变', () async {
        final (after, _, doc) = await applyPreset(id);
        expect(changedNonPresetFields(after), isEmpty);
        expectNonGlobalKept(doc);
        expect(after.lensCorrection, _doc.lensCorrection);
        expect(after.perspective, _doc.perspective);
        expect(after.crop, _doc.crop);
      });

      test('预设能表达的全局参数取预设的值（没写的回到中性值，没写的修正保留照片现在的）', () async {
        final (after, preset, _) = await applyPreset(id);
        final kept = _keptBy(File('${docs.path}/presets/$id.xmp').readAsStringSync());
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

  group('预设没写的修正：', () {
    /// 调好了曝光、白平衡、锐化、降噪的照片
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
      File('${docs.path}/presets/Mine.xmp').writeAsStringSync(content);
      return (await applyPreset('Mine', on: corrected)).$1;
    }

    List<num> corrections(AdjustmentParams p) =>
        [p.exposure, p.temperature, p.tint, p.sharpenAmount, p.sharpenRadius, p.denoiseLuma, p.denoiseColor];

    test('只有曲线的：四组都保留，别的没写的回到中性值，撤销一次回到套之前', () async {
      final after = await applyXmp(xmp('', body: curve));
      expect(after.curves.master.points.first.y, closeTo(20 / 255, 1e-9));
      expect(corrections(after), corrections(corrected));
      expect(after.contrast, 0);

      container.read(documentProvider.notifier).undo();
      expect(container.read(documentProvider).doc!.develop, before.develop);
    });

    test('写了一个，整组照预设的，没写的那个是默认的', () async {
      expect(corrections(await applyXmp(xmp('crs:Exposure2012="-0.50"'))), [-0.5, 6500, 8, 40, 1.5, 0, 25]);
    });

    test('只写了色调', () async {
      expect(corrections(await applyXmp(xmp('crs:Tint="-5"'))), [1, 5500, -5, 40, 1.5, 0, 25]);
    });

    test('只写了锐化的数量', () async {
      expect(corrections(await applyXmp(xmp('crs:Sharpness="30"'))), [1, 6500, 8, 20, 1, 0, 25]);
    });

    test('只写了明度降噪', () async {
      expect(corrections(await applyXmp(xmp('crs:LuminanceSmoothing="10"'))), [1, 6500, 8, 40, 1.5, 10, 0]);
    });

    for (final (name, content) in [
      ('现在的写法', xmp('crs:Contrast2012="+10.00"', tk: ' x:xmptk="e4pix 2"')),
      (
        '2.10.1 的写法',
        '<?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?>\n${xmp('crs:Contrast2012="+10.00"')}\n<?xpacket end="w"?>\n',
      ),
    ]) {
      test('e4pix 自己存的，值是 0 的没有写进去：套上去带回 0（$name）', () async {
        final after = await applyXmp(content);
        expect(after.contrast, 10);
        expect(corrections(after), corrections(AdjustmentParams.neutral));
      });
    }

    test('存成预设再套到别的照片上：存的时候是什么样就是什么样', () async {
      await container.read(presetNotifierProvider.future);
      await container
          .read(presetNotifierProvider.notifier)
          .saveCurrentAs('Saved', params: AdjustmentParams.neutral.copyWith(contrast: 10));
      final (after, _, _) = await applyPreset('Saved', on: corrected);
      expect(after.contrast, 10);
      expect(corrections(after), corrections(AdjustmentParams.neutral));
    });

    test('「原图」照旧全部重置', () async {
      final (after, _, _) = await applyPreset('origin', on: corrected);
      expect(corrections(after), corrections(AdjustmentParams.neutral));
    });
  });

  test('保存预设 → 重新打开 → 再套用：黑色不变', () async {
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
    await open(_docV2(_doc.copyWith(curves: curves)));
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
    final (after, _, _) = await applyPreset('Test Full');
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
    // 白平衡写了色温，没写的色调也是中性值；锐化一个都没写，保留照片现在的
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
