// M2：迁移视觉对比（§3.2.9 ④、§3.2.6 5b 验收）
//
// 28 个 v1 fixtures（test/fixtures/sidecar_v1/）迁移成 v2 文档，用新管线（DocRenderExecutor，viewport，
// 输出 LOD 0）渲染，对比 S8 用旧渲染器生成的黄金样本。旧渲染器已删除（§3.5.17）：v1 一侧除了黄金样本，
// 判据要用的量（v1 的变体渲染里量出来的差值、覆盖率、质心、强度）在删除前用旧渲染器一次算好，存在
// test/fixtures/sidecar_v1/m2_reference/（m2_reference.dart），算法与以前逐项相同。判据按内容分类：
//
// - 全局与几何：编辑区域（下面几类改动过的像素，膨胀 3 px）之外 ΔE00 均值 ≤ 0.5。
// - 局部画笔、渐变、SAM 栅格：把 v1 的局部调整换成 exposure +3，与去掉它们的结果做差得到 Δ，
//   再除以「同一个局部调整全覆盖时的 Δ」还原出覆盖率 c（Δ 太小、高光被钳住的像素不参与），
//   {c > 0.5} 的 IoU ≥ 0.98。直接对 Δ 取固定阈值是病态的：低不透明度的软笔画在亮处的 Δ 只有几十，
//   阈值落在剖面平坦的地方，±1 的差就让边界移动好几个像素。
// - 仿制、修复、污点修复：「dab 质心」按笔画的落点（足迹）比，与内容无关：源图换成随机噪声纹理，
//   每一笔单独渲染（v1 一笔 = createdAt 相同的连续 marks），比较改动过的像素的质心，误差 ≤ 1 px。
//   被裁剪框切掉的笔画在去掉裁剪框的几何里量（露出的细片的质心是病态的）。
// - 减淡 / 加深 / 海绵（迁移成局部调整，D4 封顶）：「预期变化」。作用区域 = 笔刷足迹：v1 的每一组
//   （同一种模式 / 范围 / 强度）与重叠最多的 v2 预设局部调整配对，比覆盖率 {c > 0.5} 的 IoU ≥ 0.9
//   （v1 的覆盖率在平坦源图上由线性的效果还原，v2 读只含画笔组件的 maskView，见用例里的说明）；
//   强度在迁移换算的标定点上（减淡 / 加深：sRGB 0.5 中灰；海绵：饱和度 0.5）按感知量（|ΔL*| / |ΔC*|）的
//   峰值不超过 v1。
//
// 预期不同（S8 记下的旧渲染器缺陷，新管线不复现，§3.5.10「对 5a」第 2 条）：
// - G1 修复画笔的红 / 青伪色：修复区域里每个改动过的像素，在 Lab 的 (a*, b*) 平面上离「周围一圈
//   出现过的颜色」的距离，95% 分位 ≤ 15（§3.5.16）。原判据 ≤ 12 是按 5b 的「颜色只来自目标周围」
//   定的；现在修复按 PS 式把源的纹理（含颜色）带过来，本来就会出现周围没有的颜色，只是色度偏差
//   限幅到 k = 0.03（heal.frag）。旧渲染器的整块伪色 35.2 仍然远超这个判据（见最后一个用例）；
// - G2 污点修复的放射状条纹：单击的污点，在半径 0.6r 的圆上数暗的局部极小（比中位数暗 8 以上），
//   不超过 4 个（网格交叉处最多 4 条线穿过）；
// - pixel_history_no_snapshot：v1 与 v2 都不生效（快照缺失），按全局判据比较。
// 两个判据对黄金样本本身都不成立（最后一个用例），说明它们确实能发现这两种缺陷。
//
// 另外两项行为变化也按预期不同处理：
// - autoMask：v2 的 EdgeRefine 在阶段 7，5b 渲染时不收边。v1 的收边主要是去掉覆盖（导向滤波在边缘处
//   也会外扩一点），所以要求 v1 的覆盖区域绝大部分在 v2 里（召回 ≥ 0.95），不要求 IoU；
// - 颗粒：不裁剪时两边的噪声在同一组 L0 坐标上生成，按全局判据比较（算法相同）；裁剪后噪声场挪到
//   输出 L0 全局坐标上（§3.1.6），逐像素不可比：关掉颗粒后按全局判据比较，颗粒强度（高通标准差）
//   比值在 [0.9, 1.35]（旧管线的裁剪 pass 用三次卷积，把颗粒柔化了约 20%，新管线没有这一步）。
//   前两项要逐像素比 v1 的整张变体渲染，没法用数值表达：这两张图作为例外存在 m2_reference/
//   （global_grain_uncropped_v1.png、global_grain_no_grain_v1.png，§3.5.18）。
//
// shader 审计（阶段 6 之前）修掉的调色错误会改变用到这些参数的 fixture 的颜色。按决定不加处理版本
// （docs/plan/03-architecture.md 的决策记录）：这类 fixture 的全局色差判据改为「预期变化」（只记录，
// 不判），修饰足迹、减淡 / 海绵作用区域等位置、范围、几何类判据不变。局部覆盖图 IoU 例外，放宽到
// ≥ 0.96（其余 fixture 仍是 0.98）：上面的量法靠「两边底图相同」把 Δ 还原成覆盖率，全局影调一变，
// 底图和 Δ 的分母都跟着变，IoU 会掉一点（everything：0.975）；0.96 仍能抓到明显的错位。哪些 fixture 受影响
// 由文档参数推出（_auditChanges），不按「谁失败了」来列：
// - E1：HSL 的三项调整按饱和度加权（灰色、低饱和像素不再被 HSL 改动）；
// - E2 / E3 / Q3 / Q4：全局对比度、高光、阴影、白色、黑色合成一条单调影调曲线（黑色同时改为 Lightroom
//   方向，v1 迁移时取反）。局部调整的影调五项也换成同一条曲线，但只作用在局部调整的覆盖区域里，
//   那里本来就不比全局色差（编辑区域）。
// 锐化、降噪的改写（Q7 / Q8，阶段 6 子步骤 e：分离的高斯、只锐化亮度、晕边限制；颜色在低分辨率上求、明度核按 L0）
// 也改变观感，但只改高频：全局色差照常判（≤ 0.5），报告里注明（_detailChanges）。global_detail 0.083 → 0.268。
// 镜头暗角（E4：补偿从 sRGB 编码值挪到线性光里）不算「预期变化」：旧的暗角是编码值上的乘法，与
// 之后编码值上的重采样可以交换，黄金样本乘回暗角多项式就是旧渲染器关掉暗角的结果
// （removeEncodedVignette）；新管线同样关掉暗角渲染一次，两边照常比全局色差。这样几何类 fixture
// （geom_lens_barrel_keystone 等）仍然由全局判据守住几何；暗角本身由 vignette_linear_test.dart 守。
//
// 设置环境变量 E4PIX_M2_ONLY=<名字,名字> 时只跑这几个 fixture；E4PIX_M2_OUT=<目录> 时把每个 fixture 的
// 「黄金样本 | 新管线 | 差异 ×4」写成 PNG，供人工查看。

import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/geometry_chain.dart' show CropBox, OrientGeometry;
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/models/grain_params.dart';
import 'package:e4pix/core/registry/registry.dart' show BrushToolPreset;
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/services/export/sidecar_service.dart';

import '../../fixtures/sidecar_v1/golden_source.dart';
import '../../helpers/image_metrics.dart';
import '../../helpers/m2_helpers.dart';
import '../../helpers/m2_reference.dart';
import '../../helpers/render_helpers.dart';
import '../../helpers/sidecar_v2_helpers.dart';
import '../../helpers/vignette_reference.dart';

/// G1 伪色判据（95% 分位，Lab (a*, b*) 距离）。12 → 15：§3.5.16，PS 式修复本来就会带入源的颜色
const double _g1Limit = 15;

/// shader 审计修掉的、会改变 [doc] 全局颜色的错误（见文件头）；非空时全局色差只记录不判
List<String> _auditChanges(EditDocument doc) {
  final d = doc.develop;
  return [
    if (!d.hsl.isNeutral) 'HSL 按饱和度加权（E1）',
    if (d.contrast != 0 || d.highlights != 0 || d.shadows != 0 || d.whites != 0 || d.blacks != 0)
      '影调曲线（E2 / E3 / Q3 / Q4）',
  ];
}

/// 锐化 / 降噪的改写（Q7 / Q8）：观感会变但只改高频，全局色差照常判，报告里注明
List<String> _detailChanges(EditDocument doc) {
  final d = doc.develop;
  return [
    if (d.sharpenAmount > 0) '锐化改写（Q7）',
    if (d.denoiseLuma > 0 || d.denoiseColor > 0) '降噪改写（Q8）',
  ];
}

/// 窗口 [rect]（x0, y0, x1, y1）里的掩码铺回 [w]×[h] 的全图（窗口外为 false）
List<bool> _uncrop(List<bool> m, List<double> rect, int w, int h) {
  final x0 = rect[0].toInt(), y0 = rect[1].toInt(), x1 = rect[2].toInt(), y1 = rect[3].toInt();
  final out = List<bool>.filled(w * h, false);
  final rw = x1 - x0;
  for (var y = y0; y < y1; y++) {
    for (var x = x0; x < x1; x++) {
      out[y * w + x] = m[(y - y0) * rw + (x - x0)];
    }
  }
  return out;
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image source;
  late ui.Image noise;
  late ui.Image flat;
  late ui.Image gray;
  final outDir = Platform.environment['E4PIX_M2_OUT'];

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    source = await goldenSourceImage();
    noise = await noiseSource();
    flat = await flatSource();
    gray = await graySource();
  });

  tearDownAll(() {
    source.dispose();
    noise.dispose();
    flat.dispose();
    gray.dispose();
  });

  Future<Rgba8> renderV2(EditDocument doc, {ui.Image? src}) async {
    // v1 迁移来的污点修复没有源点，渲染里是跳过的（阶段 7c 起渲染不再现搜）：先搜出来（界面上由 SpotHealResolver
    // 做、写回文档；导出自己先解析），画的是解析之后的文档
    final resolved = await DocRenderExecutor(shaders).resolvePendingSpotHeals(
      doc,
      CanonicalSource(src ?? source, kFixtureSource),
    );
    expect(resolved.notFound, isEmpty);
    final r = await DocRenderExecutor(shaders).render(
      DocRenderRequest(
        document: resolved.document,
        purpose: DocPurpose.viewport,
        source: CanonicalSource(src ?? source, kFixtureSource),
        outputLod: 0,
      ),
    );
    final out = await readback(r.image);
    r.dispose();
    return out;
  }

  // E4PIX_M2_ONLY=<名字,名字>：只跑这几个 fixture（Windows 上 flutter.bat 经 cmd 转发，--name 的正则不能用 |）
  final only = Platform.environment['E4PIX_M2_ONLY']?.split(',').toSet();
  for (final name in v1FixtureNames()) {
    if (only != null && !only.contains(name)) continue;
    test(name, () async {
      final v1 = (await SidecarService.read(p.join(kV1FixtureDir, name)))!.params;
      final doc = migrateFixtureModel(name).document;
      final golden = loadGolden(name);
      final ref = M2Reference.load(name);
      final mine = await renderV2(doc);
      expect((mine.w, mine.h), (golden.w, golden.h), reason: '输出尺寸');
      expect((ref.w, ref.h), (golden.w, golden.h), reason: '参考数据与黄金样本的尺寸');
      final failures = <String>[];
      void check(Object? actual, Matcher m, {required String reason}) {
        if (!m.matches(actual, {})) failures.add(reason);
      }

      final w = golden.w, h = golden.h;
      final report = <String>[];
      List<bool>? edited;
      void addEdited(List<bool> m) => edited = edited == null ? m : union(edited!, m);

      // ── 局部画笔、渐变、SAM：还原覆盖率后 {c > 0.5} 的 IoU ──
      final v1Locals = m2V1Locals(v1);
      final v2Locals = [
        for (final l in doc.locals)
          if (!l.isPlaceholder && l.presetId == null) l,
      ];
      if (v1Locals.isNotEmpty) {
        // 只看局部调整：两边都去掉像素画笔（修复、减淡等的算法本来就不同，会改变 Δ 的分母）。
        // v1：局部调整换成 +3 EV 与去掉局部调整的差值 d1（参考数据）
        final plus3v2 = ParamsEffect(LocalParamValues(const {'exposure': 3.0}));
        final docBare = doc.copyWith(retouch: RetouchStack.empty, locals: v2Locals);
        final d1 = ref.u8('local.d1');
        final a2 = await renderV2(docBare.copyWith(locals: [for (final l in v2Locals) l.copyWith(effect: plus3v2)]));
        final b2 = await renderV2(docBare.copyWith(locals: const []));
        // 全覆盖：一个半径很大的硬笔画
        final full = await renderV2(
          docBare.copyWith(
            locals: [
              LocalAdjustment(
                id: const NodeId('l_full'),
                effect: plus3v2,
                components: [
                  BrushComponent(
                    id: const NodeId('c_full'),
                    strokes: [
                      Stroke(
                        id: const NodeId('s_full'),
                        radius: 1e5,
                        hardness: 1,
                        points: StrokePoints.fromVecs(const [Vec2(600, 400)]),
                      ),
                    ],
                  ),
                ],
              ),
            ],
          ),
        );
        final d2 = maxDelta(a2, b2), df = maxDelta(full, b2);
        // 还原覆盖率要求两边的底图相同：重采样不同的细线、纹理（底图差 > 6，参考数据）不参与
        final baseMismatch = ref.mask('local.baseMismatch');
        final valid = [for (var i = 0; i < df.length; i++) df[i] >= 24 && !baseMismatch[i]];
        final m1 = [for (var i = 0; i < d1.length; i++) valid[i] && d1[i] > 0.5 * df[i]];
        final m2 = [for (var i = 0; i < d2.length; i++) valid[i] && d2[i] > 0.5 * df[i]];
        if (name.contains('automask')) {
          final r = recall(m1, m2, valid: valid);
          report.add('局部覆盖（autoMask，EdgeRefine 在阶段 7：预期变化）：v1 覆盖区域在 v2 里的比例 ${r.toStringAsFixed(4)}');
          check(r, greaterThanOrEqualTo(0.95), reason: '$name：召回 $r');
        } else {
          final u = iou(m1, m2, w, h, valid: valid);
          // 全局颜色属于「预期变化」的 fixture 放宽到 0.96（见文件头）
          final limit = _auditChanges(doc).isEmpty ? 0.98 : 0.96;
          report.add('局部覆盖图 IoU ${u.toStringAsFixed(4)}（阈值 $limit）');
          check(u, greaterThanOrEqualTo(limit), reason: '$name：局部覆盖图 IoU $u < $limit');
        }
        addEdited(dilate(union(threshold(d1, 2), threshold(d2, 2)), w, h, 3));
      } else {
        check(ref.has('local'), isFalse, reason: '$name：参考数据里有局部调整，fixture 里没有（参考数据过期）');
      }

      // ── 仿制、修复、污点修复：噪声源图上的逐笔足迹质心；G1 ──
      final hasRetouch = m2RetouchIds.any((id) => (v1.brushMarks[id] ?? const []).isNotEmpty);
      if (hasRetouch) {
        // 逐笔（顺序规则见 m2V1RetouchStrokes）：每一笔单独渲染（其余像素画笔、减淡等局部调整都
        // 去掉），在噪声源图上取足迹。v1 的足迹质心、仿制 / 修复的足迹覆盖率来自参考数据
        final v1Strokes = m2V1RetouchStrokes(v1);
        final v2Strokes = m2V2RetouchStrokes(doc);
        check(
          v2Strokes.length,
          equals(v1Strokes.length),
          reason: '$name：笔画数 v1 ${v1Strokes.length} / v2 ${v2Strokes.length}',
        );
        final refStrokes = ref.at('retouch.strokes')! as List;
        check(refStrokes.length, equals(math.min(v1Strokes.length, v2Strokes.length)), reason: '$name：参考数据的笔画数');
        final views = m2RetouchViews(v1, doc);
        final offs = <int, Rgba8>{};
        var worst = 0.0, checked = 0, uncropped = 0, clipped = 0;
        var worstTool = '';
        var worstIou = 1.0, minArea = double.infinity, maxArea = 0.0;
        var worstIouInfo = '';
        for (var i = 0; i < math.min(v1Strokes.length, v2Strokes.length); i++) {
          final (id, _) = v1Strokes[i];
          final (layer, s) = v2Strokes[i];
          if (id == 'history_brush') continue; // 快照缺失，两边都不生效
          final sel = m2StrokeView(views, s.stroke);
          if (sel.outside) continue; // 落在输出画面外的笔画
          final view = sel.view;
          if (view == null) {
            clipped++;
            continue;
          }
          final key = 'retouch.strokes.$i';
          if (!ref.has(key) || ref.number('$key.view') != view) {
            failures.add('$name：第 $i 笔的参考数据与量的几何不符（参考数据过期）');
            continue;
          }
          final v2Doc = views[view].$2;
          final off2 = offs[view] ??= await renderV2(v2Doc, src: noise);
          final a2 = await renderV2(
            v2Doc.copyWith(
              retouch: RetouchStack(
                layers: [
                  layer.copyWith(strokes: [s]),
                ],
              ),
            ),
            src: noise,
          );
          final size = ref.numbers('$key.size');
          expect((a2.w, a2.h), (size[0].toInt(), size[1].toInt()), reason: '$name：去掉裁剪框后的输出尺寸');
          final win = sel.footprint!.inflate(4).intersect(ui.Rect.fromLTWH(0, 0, a2.w * 1.0, a2.h * 1.0));
          final rw = ref.numbers('$key.window');
          if ([win.left, win.top, win.right, win.bottom].indexed.any((e) => (e.$2 - rw[e.$1]).abs() > 1e-6)) {
            failures.add('$name：第 $i 笔量的窗口与参考数据不同（参考数据过期）');
            continue;
          }
          final c = ref.numbers('$key.centroid');
          final c1 = (x: c[0], y: c[1], n: c[2].toInt());
          final c2 = centroid(threshold(maxDelta(a2, off2), 8), a2.w, win);
          checked++;
          if (view > 0) uncropped++;
          final e = math.sqrt(math.pow(c1.x - c2.x, 2) + math.pow(c1.y - c2.y, 2));
          if (e > worst) {
            worst = e;
            worstTool =
                '${s.toolId} n=${c1.n}/${c2.n}，v1 (${c1.x.toStringAsFixed(1)}, ${c1.y.toStringAsFixed(1)}) / v2 (${c2.x.toStringAsFixed(1)}, ${c2.y.toStringAsFixed(1)})';
          }

          // 宽度（§3.5.13 第 5 条）：仿制 / 修复的足迹覆盖率 {c > 0.5} 的 IoU 和面积比。两边都按仿制
          // 渲染：修复的颜色来源不同，但每个像素被改动的权重（v1 逐 mark 累积的 1 − ∏(1 − gᵢ)、v2 光栅化的
          // 覆盖率）与仿制相同。噪声源图上 c = ⟨A − T, S − T⟩ / |S − T|²：T 不画这一笔，A 按仿制画这一笔，
          // S 是同一笔半径 ×2、硬边时的结果（足迹里每个像素都换成了源）；|S − T| 太小的像素不参与
          if (id == 'spot_removal' || id == 'healing') {
            Future<Rgba8> v2Clone(Stroke st) => renderV2(
              v2Doc.copyWith(
                retouch: RetouchStack(
                  layers: [
                    layer.copyWith(
                      strokes: [RetouchStroke(stroke: st, toolId: 'clone', toolVersion: 1, data: s.data)],
                    ),
                  ],
                ),
              ),
              src: noise,
            );
            final rect = ref.numbers('$key.coverage.rect');
            final cov1 = (
              inside: _uncrop(ref.mask('$key.coverage.inside'), rect, a2.w, a2.h),
              valid: _uncrop(ref.mask('$key.coverage.valid'), rect, a2.w, a2.h),
            );
            final cov2 = stampCoverage(
              await v2Clone(s.stroke),
              await v2Clone(s.stroke.copyWith(radius: s.stroke.radius * 2, hardness: 1)),
              off2,
              win,
            );
            final valid = [for (var k = 0; k < cov1.valid.length; k++) cov1.valid[k] && cov2.valid[k]];
            final u = iou(cov1.inside, cov2.inside, a2.w, a2.h, valid: valid);
            var n1 = 0, n2 = 0;
            for (var k = 0; k < valid.length; k++) {
              if (!valid[k]) continue;
              if (cov1.inside[k]) n1++;
              if (cov2.inside[k]) n2++;
            }
            final area = n1 == 0 ? 0.0 : n2 / n1;
            if (u < worstIou) {
              worstIou = u;
              worstIouInfo = '${s.toolId}，面积比 v2 / v1 ${area.toStringAsFixed(3)}';
            }
            minArea = math.min(minArea, area);
            maxArea = math.max(maxArea, area);
          }
        }
        report.add(
          '修饰：$checked 笔，足迹质心最大误差 ${worst.toStringAsFixed(2)} px（$worstTool）'
          '${uncropped > 0 ? '；其中 $uncropped 笔被裁剪框切掉，去掉裁剪框后量' : ''}'
          '${clipped > 0 ? '；$clipped 笔伸出源图，不比' : ''}',
        );
        check(checked, greaterThan(0), reason: '$name：没有可比较的修饰笔画');
        check(worst, lessThanOrEqualTo(1.0), reason: '$name：修饰质心误差 $worst px');
        if (maxArea > 0) {
          report.add(
            '仿制 / 修复足迹 {c > 0.5} IoU（最小）${worstIou.toStringAsFixed(3)}（$worstIouInfo），'
            '面积比 ${minArea.toStringAsFixed(3)}–${maxArea.toStringAsFixed(3)}',
          );
          check(worstIou, greaterThanOrEqualTo(0.9), reason: '$name：仿制 / 修复足迹 IoU $worstIou');
          check(minArea, greaterThanOrEqualTo(0.9), reason: '$name：仿制 / 修复足迹面积比 $minArea');
          check(maxArea, lessThanOrEqualTo(1.1), reason: '$name：仿制 / 修复足迹面积比 $maxArea');
        }

        // G1：在真实内容上看修复区域的颜色
        final r2 = await renderV2(doc.copyWith(retouch: RetouchStack.empty));
        final changed = threshold(maxDelta(mine, r2), 6);
        var worstFc = 0.0;
        for (final (rect, s) in retouchWindows(doc)) {
          if (s.toolId != 'heal') continue;
          worstFc = math.max(worstFc, falseColor(mine, changed, rect));
        }
        if (worstFc > 0) report.add('修复区域的颜色离周围最远（95% 分位）${worstFc.toStringAsFixed(1)}');
        check(worstFc, lessThanOrEqualTo(_g1Limit), reason: '$name：G1 伪色 $worstFc');
        // 黄金样本去掉修饰前后的差值（参考数据）
        final dr1 = ref.u8('retouch.goldenVsNoRetouch');
        addEdited(dilate(union(threshold(dr1, 2), threshold(maxDelta(mine, r2), 2)), w, h, 3));
      }

      // ── 减淡 / 加深 / 海绵：预期变化 ──
      final hasEffect = m2EffectIds.any((id) => (v1.brushMarks[id] ?? const []).isNotEmpty);
      if (hasEffect) {
        // 作用区域 = 笔刷足迹，只由落点、半径、硬度决定，与强度、内容无关，直接比覆盖率：
        // - v1：蒙版只用 target / radius / hardness 光栅化（旧管线的 dodge_burn / sponge 图层），强度只进
        //   shader，且效果对蒙版线性（减淡 / 加深 s = 蒙版 × exposure × 范围 × 0.7，screen / multiply；
        //   海绵 ΔS = flow × 蒙版）。量足迹时把一组的强度换成固定值（exposure 1、中间调；flow 0.5），
        //   在不会钳位的平坦源图上渲染，覆盖率 = 差值 ÷ 同参数全覆盖时的差值（参考数据：{c > 0.5}）；
        // - v2：预设局部调整只留画笔组件，读 maskView 的覆盖率。
        // 显影参数一律中性（只留几何），免得色调曲线把线性关系弄弯。v1 的一组 = 同一种 (模式, 范围,
        // 强度) 的 marks（迁移把它们合成一个局部调整），与重叠最多的 v2 预设局部调整配对，比
        // {c > 0.5} 的 IoU。以前按效果差值的相对阈值比，量到的是两边强度传递函数的差别（v1 对蒙版
        // 线性，v2 是按 D4 封顶的曝光 EV），不是位置
        final geom2 = EditDocument(source: doc.source, geometry: doc.geometry);
        final groups = m2EffectGroups(v1);
        final refGroups = ref.at('effects.groups')! as List;
        check(refGroups.length, equals(groups.length), reason: '$name：参考数据的减淡 / 海绵分组数');
        final v2Masks = <List<bool>>[];
        for (final l in doc.locals.where((l) => l.presetId != null)) {
          final brushOnly = l.copyWith(
            components: [
              for (final c in l.components)
                if (c is BrushComponent) c,
            ],
          );
          final r = await DocRenderExecutor(shaders).render(
            DocRenderRequest(
              document: geom2.copyWith(locals: [brushOnly]),
              purpose: DocPurpose.maskView,
              source: CanonicalSource(flat, kFixtureSource),
              outputLod: 0,
              maskLocal: l.id,
            ),
          );
          final cov = await readback(r.image);
          r.dispose();
          v2Masks.add([for (var i = 0; i < w * h; i++) cov.px[i * 4 + 3] > 127]);
        }
        var u = 1.0;
        final perGroup = <String>[];
        for (var g = 0; g < math.min(groups.length, refGroups.length); g++) {
          final (id, marks) = groups[g];
          final key = 'effects.groups.$g';
          if (ref.at('$key.id') != id || ref.number('$key.marks') != marks.length) {
            failures.add('$name：第 $g 组减淡 / 海绵与参考数据不符（参考数据过期）');
            continue;
          }
          final df = ref.number('$key.df').toInt();
          final m1 = ref.mask('$key.m1');
          var best = 0.0, bestK = -1;
          for (var k = 0; k < v2Masks.length; k++) {
            final v = iou(m1, v2Masks[k], w, h);
            if (v > best) (best, bestK) = (v, k);
          }
          u = math.min(u, best);
          perGroup.add('${best.toStringAsFixed(3)}（${marks.length} 个 mark，全覆盖差值 $df）');
          final dbg = Platform.environment['E4PIX_M2_FOOTPRINT'];
          if (dbg != null) {
            final o = img.Image(width: w, height: h);
            for (var i = 0; i < w * h; i++) {
              final b = bestK >= 0 && v2Masks[bestK][i];
              o.setPixelRgba(i % w, i ~/ w, m1[i] ? 255 : 0, b ? 255 : 0, 0, 255);
            }
            Directory(dbg).createSync(recursive: true);
            File('$dbg/${name}_g${perGroup.length}.png').writeAsBytesSync(img.encodePng(o));
          }
        }
        // 强度（D4 封顶后不超过 v1）：在迁移换算的标定点上比（§3.5.11 决定 2）——减淡 / 加深在 sRGB 0.5
        // 的中灰上、海绵在 HSL 饱和度 0.5 的平坦图上，按文档原来的参数渲染（多笔重叠处 v1 逐笔累积、
        // v2 封顶），比作用区域里的平均差值和峰值（99% 分位）。v1 的逐像素感知变化来自参考数据。真实
        // 内容上只记录不判：中灰等效的 EV 在亮部比 v1 的 screen / multiply 强、在暗部弱，平均值随内容变
        final strength = <String>[];
        for (final id in m2EffectIds) {
          if ((v1.brushMarks[id] ?? const []).isEmpty) continue;
          final src = id == 'dodge_burn' ? gray : flat;
          final presets = id == 'dodge_burn'
              ? {BrushToolPreset.dodgeId, BrushToolPreset.burnId}
              : {BrushToolPreset.spongeId};
          final o2 = await renderV2(geom2, src: src);
          final r2 = await renderV2(
            geom2.copyWith(
              locals: [
                for (final l in doc.locals)
                  if (presets.contains(l.presetId)) l,
              ],
            ),
            src: src,
          );
          final changed1 = ref.mask('effects.strength.$id.changed');
          final e2 = maxDelta(r2, o2);
          final region = [for (var k = 0; k < e2.length; k++) changed1[k] || e2[k] > 2];
          final chroma = id == 'sponge';
          final (mean1, peak1) = m2StatsOf(ref.u16('effects.strength.$id.perceptual'), region);
          final (mean2, peak2) = perceptualStats(r2, o2, region, chroma: chroma);
          final unit = chroma ? '|ΔC*|' : '|ΔL*|';
          strength.add(
            '$id $unit 峰值 v1 ${peak1.toStringAsFixed(1)} / v2 ${peak2.toStringAsFixed(1)}，'
            '平均 ${mean1.toStringAsFixed(1)} / ${mean2.toStringAsFixed(1)}',
          );
          check(peak2, lessThanOrEqualTo(peak1 + 1), reason: '$name：$id 峰值强度 $peak2 超过 v1 的 $peak1');
        }
        // 真实内容（只记录）
        final noPreset = doc.copyWith(
          locals: [
            for (final l in doc.locals)
              if (l.presetId == null) l,
          ],
        );
        final dd1 = ref.u8('effects.goldenVsNoEffects');
        final dd2 = maxDelta(mine, await renderV2(noPreset));
        final (real1, _) = deltaStats(dd1, dd2, dd1);
        final (real2, _) = deltaStats(dd1, dd2, dd2);
        report.add(
          '减淡 / 加深 / 海绵（预期变化）：${groups.length} 组，作用区域 IoU（最小）${u.toStringAsFixed(3)}'
          '（${perGroup.join('、')}）；标定点上的强度：${strength.join('；')}；真实内容上的平均差值 '
          'v1 ${real1.toStringAsFixed(1)} / v2 ${real2.toStringAsFixed(1)}（只记录）',
        );
        check(u, greaterThanOrEqualTo(0.9), reason: '$name：作用区域 IoU $u');
        addEdited(dilate(union(threshold(dd1, 2), threshold(dd2, 2)), w, h, 3));
      }

      // ── 全局与几何 ──
      if (v1.grain.amount > 0) {
        // 不裁剪时两边在同一组 L0 坐标上生成噪声，算法相同，逐像素可比。v1 一侧是旧渲染器删除前存下的
        // 整图变体渲染（m2_reference 不存图片的例外，§3.5.18）
        final uncropped1 = loadM2ReferenceImage(name, 'uncropped');
        final uncropped2 = await renderV2(
          doc.copyWith(
            geometry: doc.geometry.copyWith(orient: OrientGeometry.none, crop: CropBox.full),
          ),
        );
        expect((uncropped2.w, uncropped2.h), (uncropped1.w, uncropped1.h), reason: '不裁剪时的输出尺寸');
        final (_, deUncropped) = deltaEOutside(uncropped1, uncropped2, null);
        // 裁剪后：噪声场挪到输出坐标上（图样不同）；旧管线的裁剪 pass 用 FilterQuality.high（三次卷积）
        // 又把颗粒柔化了一次，新管线没有这一步，所以颗粒更清楚，只比统计量
        final ratio = highPassStd(mine) / highPassStd(golden);
        final off1 = loadM2ReferenceImage(name, 'no_grain');
        final off2 = await renderV2(
          doc.copyWith(develop: doc.develop.copyWith(grain: GrainParams.neutral)),
        );
        expect((off2.w, off2.h), (off1.w, off1.h), reason: '关掉颗粒后的输出尺寸');
        final (deOffFull, deOff) = deltaEOutside(off1, off2, edited);
        report.add(
          '颗粒：不裁剪时 ΔE00 ${deUncropped.toStringAsFixed(3)}；裁剪后（预期变化）关掉颗粒 ΔE00 '
          '${deOff.toStringAsFixed(3)}（全分辨率 ${deOffFull.toStringAsFixed(3)}），'
          '高通标准差比 ${ratio.toStringAsFixed(3)}（旧管线的三次卷积裁剪柔化了颗粒）',
        );
        if (_auditChanges(doc).isEmpty) {
          check(deUncropped, lessThanOrEqualTo(0.5), reason: '$name：不裁剪时 ΔE00 $deUncropped');
          check(deOff, lessThanOrEqualTo(0.5), reason: '$name：关掉颗粒后 ΔE00 $deOff');
        } else {
          report.add('（预期变化：${_auditChanges(doc).join('、')}，上面两项 ΔE00 只记录）');
        }
        check(ratio, inInclusiveRange(0.9, 1.35), reason: '$name：颗粒强度比 $ratio');
      } else {
        // 暗角（E4）：两边都去掉暗角再比；黄金样本里还原不出来的（钳过的）像素不比
        var reference = golden, compared = mine;
        var compareMask = edited;
        var vignette = '';
        final lens = doc.geometry.lens;
        if (lens.vignettingEnabled) {
          final (removed, clipped) = removeEncodedVignette(golden, doc);
          reference = removed;
          compared = await renderV2(
            doc.copyWith(geometry: doc.geometry.copyWith(lens: lens.copyWith(vignettingEnabled: false))),
          );
          compareMask = compareMask == null ? clipped : union(compareMask, clipped);
          vignette = '两边去掉暗角后，';
        }
        final (deFull, de) = deltaEOutside(reference, compared, compareMask);
        final why = _auditChanges(doc);
        final values = '$vignette编辑区域外 ΔE00 均值 ${de.toStringAsFixed(3)}（全分辨率 ${deFull.toStringAsFixed(3)}）';
        if (why.isEmpty) {
          final detail = _detailChanges(doc);
          report.add('全局 / 几何${detail.isEmpty ? '' : '（${detail.join('、')}：只改高频，照常判）'}：$values');
          check(de, lessThanOrEqualTo(0.5), reason: '$name：ΔE00 均值 $de');
        } else {
          report.add('全局（预期变化：${why.join('、')}，只记录）：$values');
        }
      }

      // ignore: avoid_print
      print('M2 $name：${report.join('；')}');

      expect(failures, isEmpty, reason: failures.join('\n'));

      if (outDir != null) {
        // 黄金样本 | 新管线 | 差异 ×4
        final o = img.Image(width: w * 3, height: h);
        for (var y = 0; y < h; y++) {
          for (var x = 0; x < w; x++) {
            final i = (y * w + x) * 4;
            o.setPixelRgba(x, y, golden.px[i], golden.px[i + 1], golden.px[i + 2], 255);
            o.setPixelRgba(x + w, y, mine.px[i], mine.px[i + 1], mine.px[i + 2], 255);
            int d(int c) => math.min(255, (golden.px[i + c] - mine.px[i + c]).abs() * 4);
            o.setPixelRgba(x + 2 * w, y, d(0), d(1), d(2), 255);
          }
        }
        Directory(outDir).createSync(recursive: true);
        File('$outDir/$name.png').writeAsBytesSync(img.encodePng(o));
      }
    }, timeout: const Timeout(Duration(minutes: 10)));
  }

  test('G1 / G2 的判据能发现旧渲染器的缺陷（黄金样本本身不满足）；新管线满足 G2', () async {
    // G1：pixel_healing 的黄金样本；改动过的像素 = 黄金样本去掉全部画笔前后差 > 6（参考数据）
    final doc = migrateFixtureModel('pixel_healing').document;
    final golden = loadGolden('pixel_healing');
    final changed = threshold(M2Reference.load('pixel_healing').u8('goldenVsNoMarks'), 6);
    var g1 = 0.0;
    for (final (rect, _) in retouchWindows(doc)) {
      g1 = math.max(g1, falseColor(golden, changed, rect));
    }
    // ignore: avoid_print
    print('G1 黄金样本：$g1');
    expect(g1, greaterThan(_g1Limit), reason: '黄金样本应当有 G1 伪色');

    // G2：pixel_spot_heal（条纹出现在 V 形笔画穿过网格线的地方）
    final sdoc = migrateFixtureModel('pixel_spot_heal').document;
    final sGolden = loadGolden('pixel_spot_heal');
    final sMine = await renderV2(sdoc);
    final sChanged1 = threshold(M2Reference.load('pixel_spot_heal').u8('goldenVsNoMarks'), 6);
    final sChanged2 = threshold(maxDelta(sMine, await renderV2(sdoc.copyWith(retouch: RetouchStack.empty))), 6);
    var goldenMax = 0.0, mineMax = 0.0;
    for (final (rect, s) in retouchWindows(sdoc)) {
      if (s.toolId != 'spotHeal') continue;
      goldenMax = math.max(goldenMax, diagonalEnergy(sGolden, sChanged1, rect));
      mineMax = math.max(mineMax, diagonalEnergy(sMine, sChanged2, rect));
    }
    // ignore: avoid_print
    print('G2 斜向梯度能量：黄金样本 ${goldenMax.toStringAsFixed(1)}，新管线 ${mineMax.toStringAsFixed(1)}');
    expect(goldenMax, greaterThan(2 * mineMax), reason: '黄金样本应当有 G2 放射状条纹');
  }, timeout: const Timeout(Duration(minutes: 10)));
}
