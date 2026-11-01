// v1 fixtures 的黄金渲染（S8 ②；阶段 5b 的迁移视觉对比 M2 要用，§3.2.9 ④）
//
// 每个 test/fixtures/sidecar_v1/<名字>.e4pix.json 经真实的 v1 读取（SidecarService.read，
// 含栅格资产）得到参数，用当前渲染器（RenderExecutor，viewport 用途，工作尺寸 = 源图
// 1200×800）渲染 golden_source.dart 的源图，与 golden/<名字>.png 比较。
// golden/index.json 记下每个样本的输出尺寸和执行了哪些节点。
//
// 重新生成：flutter test test/render/v1_golden_test.dart --update-goldens
// 只有在有意改变 v1 渲染结果、并且确认新结果正确时才重新生成；阶段 5c 删除旧渲染器之后
// 这些黄金样本就是 v1 渲染结果的唯一记录。
//
// 判据与 §3.1.6 ②（同 LOD 像素一致）相同：|Δ| ≤ 1 的像素占比 ≥ 99.99%，max |Δ| ≤ 2。

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/services/export/sidecar_service.dart';
import 'package:e4pix/state/params/history_panel_state.dart';

import '../fixtures/sidecar_v1/golden_source.dart';
import '../helpers/render_helpers.dart';

const _dir = 'test/fixtures/sidecar_v1';
const _goldenDir = '$_dir/golden';
const _suffix = '.e4pix.json';

List<String> _fixtureNames() {
  final names = Directory(_dir)
      .listSync()
      .whereType<File>()
      .map((f) => p.basename(f.path))
      .where((n) => n.endsWith(_suffix))
      .map((n) => n.substring(0, n.length - _suffix.length))
      .toList()
    ..sort();
  return names;
}

/// (|Δ| ≤ 1 的像素占比, 最大 |Δ|)，RGBA 直通 alpha
(double, int) _compare(Uint8List a, Uint8List b) {
  var ok = 0, maxD = 0;
  final n = a.length ~/ 4;
  for (var i = 0; i < n; i++) {
    var d = 0;
    for (var c = 0; c < 4; c++) {
      d = math.max(d, (a[i * 4 + c] - b[i * 4 + c]).abs());
    }
    if (d <= 1) ok++;
    maxD = math.max(maxD, d);
  }
  return (ok / n, maxD);
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image source;
  final names = _fixtureNames();
  final index = <String, Object?>{};

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    source = await goldenSourceImage();
    // v1 不保存历史画笔的快照：重新打开后 history_brush 的 marks 不生效
    historyBrushSnapshot.value = null;
  });

  tearDownAll(() {
    source.dispose();
    if (autoUpdateGoldenFiles) {
      File('$_goldenDir/index.json').writeAsStringSync(
        '${const JsonEncoder.withIndent('  ').convert(index)}\n',
      );
    }
  });

  test('fixtures 齐全：每个 fixture 都有黄金样本', () {
    expect(names, isNotEmpty);
    if (autoUpdateGoldenFiles) return;
    for (final n in names) {
      expect(File('$_goldenDir/$n.png').existsSync(), isTrue, reason: n);
    }
  });

  for (final name in names) {
    test(name, () async {
      final data = await SidecarService.read(p.join(_dir, name));
      expect(data, isNotNull, reason: '$name：没有读到 sidecar');
      expect(data!.readFailed, isFalse, reason: '$name：整份读失败');

      final r = await renderAt(
        shaders,
        source,
        data.params,
        width: kGoldenSrcW,
        height: kGoldenSrcH,
      );
      final out = r.image;
      final bd = await out.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
      final rgba = bd!.buffer.asUint8List();
      final nodes = [for (final n in r.manifest.nodes) n.kind.name];

      if (autoUpdateGoldenFiles) {
        Directory(_goldenDir).createSync(recursive: true);
        final png = await out.toByteData(format: ui.ImageByteFormat.png);
        File('$_goldenDir/$name.png').writeAsBytesSync(png!.buffer.asUint8List());
        index[name] = {'width': out.width, 'height': out.height, 'nodes': nodes};
        r.dispose();
        return;
      }

      final golden = img.decodePng(File('$_goldenDir/$name.png').readAsBytesSync())!;
      expect((out.width, out.height), (golden.width, golden.height), reason: '$name：输出尺寸');
      final want = golden.convert(numChannels: 4).getBytes(order: img.ChannelOrder.rgba);
      final (ratio, maxD) = _compare(rgba, want);
      expect(ratio, greaterThanOrEqualTo(0.9999), reason: '$name：|Δ| ≤ 1 的占比 $ratio');
      expect(maxD, lessThanOrEqualTo(2), reason: '$name：max |Δ| = $maxD');

      final idx = jsonDecode(File('$_goldenDir/index.json').readAsStringSync()) as Map;
      expect(nodes, (idx[name] as Map)['nodes'], reason: '$name：执行的节点');
      r.dispose();
    }, timeout: const Timeout(Duration(minutes: 5)));
  }
}
