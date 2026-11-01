// develop 缓存键由上游节点推出（阶段 4）：有局部调整时 develop 结果会被缓存，
// 以前缓存键只含 develop 参数和镜头，改降噪会命中旧的 develop 结果，预览不更新
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/models/adjustment_params.dart';
import 'package:e4pix/render/graph/purpose_table.dart';
import 'package:e4pix/render/graph/render_executor.dart';
import 'package:e4pix/render/graph/shader_registry.dart';

import '../../helpers/render_helpers.dart';
import 'graph_fixtures.dart';

void main() {
  late ShaderRegistry shaders;
  late ui.Image source;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    source = await makeSource();
  });

  tearDownAll(() => source.dispose());

  Future<Uint8List> render(RenderExecutor e, AdjustmentParams d) async {
    final r = await e.render(
      RenderRequest(
        document: d,
        purpose: Purpose.viewport,
        source: source,
        lod: const RenderLod.size(96, 64),
      ),
    );
    final bd = await r.image.toByteData(format: ui.ImageByteFormat.rawRgba);
    r.dispose();
    return bd!.buffer.asUint8List();
  }

  test('有局部调整时改降噪：同一执行器（共享缓存）的结果等于从头渲染', () async {
    final withLocals = graphDocuments()['locals']!;
    final executor = RenderExecutor(shaders);
    addTearDown(executor.dispose);

    final before = await render(executor, withLocals);
    final changed = withLocals.copyWith(denoiseLuma: 80, denoiseColor: 80);
    final cached = await render(executor, changed);
    final freshExecutor = RenderExecutor(shaders);
    addTearDown(freshExecutor.dispose);
    final fresh = await render(freshExecutor, changed);

    expect(cached, isNot(equals(before)));
    expect(cached, equals(fresh));
  });
}
