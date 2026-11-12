// M2 的 v1 参考数据记录器（§3.5.17）：用旧渲染器把 M2 各判据在 v1 一侧需要的量算好，写到
// test/fixtures/sidecar_v1/m2_reference/<fixture>.json（格式见 test/helpers/m2_reference.dart）。
//
// 只在设置 E4PIX_M2_RECORD=1 时运行（旧渲染器删除前跑一次，结果入库；删除旧渲染器时这个文件一起删）。
// 每个量的算法与改成读参考数据之前的 M2 逐项相同（同样的源图、同样的 v1 变体、同样的阈值），
// 所以 M2 的数字不变。E4PIX_M2_EXTRA_OUT=<目录> 时另外把颗粒 fixture 的两张 v1 整图（去掉裁剪框、
// 关掉颗粒）写成 PNG：那两项判据要逐像素比整图，没法用数值表达，留给你决定去留。
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

import 'package:e4pix/brushes/shared/stamp/stamp_mark.dart';
import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/models/adjustment_params.dart';
import 'package:e4pix/core/models/crop_params.dart';
import 'package:e4pix/core/models/grain_params.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/services/export/sidecar_service.dart';
import 'package:e4pix/state/params/history_panel_state.dart';

import '../../fixtures/sidecar_v1/golden_source.dart';
import '../../helpers/image_metrics.dart';
import '../../helpers/m2_helpers.dart';
import '../../helpers/m2_reference.dart';
import '../../helpers/render_helpers.dart';
import '../../helpers/sidecar_v2_helpers.dart';

/// [region] 外为 0 的逐像素感知变化 × 100（|ΔL*| 或 |ΔC*|），与 perceptualStats 同一个量
Uint16List _perceptual(Rgba8 a, Rgba8 b, {required bool chroma}) {
  final out = Uint16List(a.w * a.h);
  for (var i = 0; i < out.length; i++) {
    final (l1, a1, b1) = srgbToLab(a.px[i * 4], a.px[i * 4 + 1], a.px[i * 4 + 2]);
    final (l0, a0, b0) = srgbToLab(b.px[i * 4], b.px[i * 4 + 1], b.px[i * 4 + 2]);
    final v = chroma ? (math.sqrt(a1 * a1 + b1 * b1) - math.sqrt(a0 * a0 + b0 * b0)).abs() : (l1 - l0).abs();
    out[i] = (v * 100).round().clamp(0, 65535);
  }
  return out;
}

List<bool> _crop(List<bool> m, int w, ({int x0, int y0, int x1, int y1}) r) => [
  for (var y = r.y0; y < r.y1; y++)
    for (var x = r.x0; x < r.x1; x++) m[y * w + x],
];

void main() {
  final record = Platform.environment['E4PIX_M2_RECORD'] == '1';
  final extraOut = Platform.environment['E4PIX_M2_EXTRA_OUT'];
  late ShaderRegistry shaders;
  late ui.Image source, noise, flat, gray;

  setUpAll(() async {
    if (!record) return;
    shaders = await loadShaderRegistry();
    source = await goldenSourceImage();
    noise = await noiseSource();
    flat = await flatSource();
    gray = await graySource();
    historyBrushSnapshot.value = null;
  });

  Future<Rgba8> renderV1(AdjustmentParams params, {ui.Image? src}) async {
    final r = await renderAt(shaders, src ?? source, params, width: kGoldenSrcW, height: kGoldenSrcH);
    final out = await readback(r.image);
    r.dispose();
    return out;
  }

  Future<Rgba8> renderV2(EditDocument doc, {ui.Image? src}) async {
    final r = await DocRenderExecutor(shaders).render(
      DocRenderRequest(
        document: doc,
        purpose: DocPurpose.viewport,
        source: CanonicalSource(src ?? source, kFixtureSource),
        outputLod: 0,
      ),
    );
    final out = await readback(r.image);
    r.dispose();
    return out;
  }

  Future<void> savePng(Rgba8 im, String path) async {
    final o = img.Image(width: im.w, height: im.h);
    for (var i = 0; i < im.w * im.h; i++) {
      o.setPixelRgba(i % im.w, i ~/ im.w, im.px[i * 4], im.px[i * 4 + 1], im.px[i * 4 + 2], 255);
    }
    File(path).writeAsBytesSync(img.encodePng(o));
  }

  for (final name in v1FixtureNames()) {
    test('记录 M2 参考数据：$name', () async {
      final v1 = (await SidecarService.read(p.join(kV1FixtureDir, name)))!.params;
      final doc = migrateFixtureModel(name).document;
      final golden = loadGolden(name);
      final w = golden.w, h = golden.h;
      final out = <String, dynamic>{'version': kM2ReferenceVersion, 'fixture': name, 'w': w, 'h': h};

      // ── 局部调整：+3 EV 的 v1 差值；两边底图不一致的像素 ──
      final v1Locals = m2V1Locals(v1);
      final v2Locals = [
        for (final l in doc.locals)
          if (!l.isPlaceholder && l.presetId == null) l,
      ];
      if (v1Locals.isNotEmpty) {
        final v1Bare = v1.copyWith(brushMarks: const {});
        final docBare = doc.copyWith(retouch: RetouchStack.empty, locals: v2Locals);
        final a1 = await renderV1(
          v1Bare.copyWith(locals: [for (final l in v1.locals) v1Locals.contains(l) ? l.copyWith(params: m2LocalPlus3) : l]),
        );
        final b1 = await renderV1(v1Bare.copyWith(locals: const []));
        final b2 = await renderV2(docBare.copyWith(locals: const []));
        final db = maxDelta(b1, b2);
        out['local'] = {
          'd1': M2Blob.u8(maxDelta(a1, b1)),
          'baseMismatch': M2Blob.mask([for (final v in db) v > 6]),
        };
      }

      // ── 修饰：逐笔足迹质心（噪声源图）、仿制 / 修复的足迹覆盖率、去掉修饰前后的差值 ──
      final hasRetouch = m2RetouchIds.any((id) => (v1.brushMarks[id] ?? const []).isNotEmpty);
      if (hasRetouch) {
        final v1Strokes = m2V1RetouchStrokes(v1);
        final v2Strokes = m2V2RetouchStrokes(doc);
        final views = m2RetouchViews(v1, doc);
        final offs = <int, Rgba8>{};
        final strokes = <Map<String, dynamic>?>[];
        for (var i = 0; i < math.min(v1Strokes.length, v2Strokes.length); i++) {
          final (id, marks) = v1Strokes[i];
          final (_, s) = v2Strokes[i];
          if (id == 'history_brush') {
            strokes.add(null);
            continue;
          }
          final sel = m2StrokeView(views, s.stroke);
          final view = sel.view;
          if (view == null) {
            strokes.add(null);
            continue;
          }
          final v1Doc = views[view].$1;
          final off1 = offs[view] ??= await renderV1(v1Doc, src: noise);
          final a1 = await renderV1(v1Doc.copyWith(brushMarks: {id: marks}), src: noise);
          final win = sel.footprint!.inflate(4).intersect(ui.Rect.fromLTWH(0, 0, a1.w * 1.0, a1.h * 1.0));
          final c1 = centroid(threshold(maxDelta(a1, off1), 8), a1.w, win);
          final entry = <String, dynamic>{
            'tool': id,
            'view': view,
            'size': [a1.w, a1.h],
            'window': [win.left, win.top, win.right, win.bottom],
            'centroid': [c1.x, c1.y, c1.n],
          };
          if (id == 'spot_removal' || id == 'healing') {
            final cov1 = stampCoverage(
              await renderV1(v1Doc.copyWith(brushMarks: {'spot_removal': m2AsClone(marks)}), src: noise),
              await renderV1(
                v1Doc.copyWith(brushMarks: {'spot_removal': m2AsClone(marks, scale: 2, hardness: 1)}),
                src: noise,
              ),
              off1,
              win,
            );
            final r = (
              x0: math.max(0, win.left.floor()),
              y0: math.max(0, win.top.floor()),
              x1: math.min(a1.w, win.right.ceil()),
              y1: math.min(a1.h, win.bottom.ceil()),
            );
            entry['coverage'] = {
              'rect': [r.x0, r.y0, r.x1, r.y1],
              'inside': M2Blob.mask(_crop(cov1.inside, a1.w, r)),
              'valid': M2Blob.mask(_crop(cov1.valid, a1.w, r)),
            };
          }
          strokes.add(entry);
        }
        out['retouch'] = {
          'strokes': strokes,
          'goldenVsNoRetouch': M2Blob.u8(maxDelta(golden, await renderV1(withoutMarks(v1, m2RetouchIds)))),
        };
      }

      // ── 减淡 / 加深 / 海绵：每组的足迹覆盖率（平坦源图）、标定点上的感知变化、去掉前后的差值 ──
      final hasEffect = m2EffectIds.any((id) => (v1.brushMarks[id] ?? const []).isNotEmpty);
      if (hasEffect) {
        final geom1 = m2Geom1(v1);
        final off1 = await renderV1(geom1, src: flat);
        final groups = <Map<String, dynamic>>[];
        for (final (id, marks) in m2EffectGroups(v1)) {
          final strokes = [for (final m in marks) m2NormalizedEffect(m)];
          final r = await renderV1(geom1.copyWith(brushMarks: {id: strokes}), src: flat);
          final full = await renderV1(
            geom1.copyWith(
              brushMarks: {
                id: [m2FullEffectMark(strokes.first)],
              },
            ),
            src: flat,
          );
          final d = maxDelta(r, off1);
          final df = maxDelta(full, off1)[(h ~/ 2) * w + w ~/ 2];
          groups.add({
            'id': id,
            'marks': marks.length,
            'df': df,
            'm1': M2Blob.mask([for (final v in d) df > 0 && v > 0.5 * df]),
          });
        }
        final strength = <String, dynamic>{};
        for (final id in m2EffectIds) {
          final marks = v1.brushMarks[id] ?? const <StampMark>[];
          if (marks.isEmpty) continue;
          final src = id == 'dodge_burn' ? gray : flat;
          final o1 = await renderV1(geom1, src: src);
          final r1 = await renderV1(geom1.copyWith(brushMarks: {id: marks}), src: src);
          strength[id] = {
            'changed': M2Blob.mask([for (final v in maxDelta(r1, o1)) v > 2]),
            'perceptual': M2Blob.u16(_perceptual(r1, o1, chroma: id == 'sponge')),
          };
        }
        out['effects'] = {
          'groups': groups,
          'strength': strength,
          'goldenVsNoEffects': M2Blob.u8(maxDelta(golden, await renderV1(withoutMarks(v1, m2EffectIds)))),
        };
      }

      // ── G1 / G2 对照：黄金样本去掉全部画笔前后的差值 ──
      if (name == 'pixel_healing' || name == 'pixel_spot_heal') {
        out['goldenVsNoMarks'] = M2Blob.u8(maxDelta(golden, await renderV1(v1.copyWith(brushMarks: const {}))));
      }

      // ── 颗粒：两张 v1 整图（不入库，见文件头）──
      if (v1.grain.amount > 0 && extraOut != null) {
        Directory(extraOut).createSync(recursive: true);
        await savePng(await renderV1(v1.copyWith(crop: const CropParams())), '$extraOut/${name}_uncropped_v1.png');
        await savePng(await renderV1(v1.copyWith(grain: GrainParams.neutral)), '$extraOut/${name}_no_grain_v1.png');
      }

      Directory(kM2ReferenceDir).createSync(recursive: true);
      m2ReferenceFile(name).writeAsStringSync(const JsonEncoder.withIndent(' ').convert(out));
    }, skip: record ? false : '只在 E4PIX_M2_RECORD=1 时运行', timeout: const Timeout(Duration(minutes: 10)));
  }
}
