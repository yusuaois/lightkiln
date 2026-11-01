part of '../render_graph.dart';

/// 像素画笔合成（仿制、修复、污点修复、减淡加深、海绵、历史画笔），在 develop 之后、透视之前
///
/// 一支画笔按原有路径迭代；两支以上按笔画 createdAt 排序链式渲染。任何一支失败整次渲染失败。
/// 历史画笔没有快照时不生效（与重开后快照不存在时相同），不算失败
final class PixelBrushNode extends RenderNode {
  final AdjustmentParams params;

  /// 有 marks 的画笔，按 [brushManifests] 注册顺序
  final List<String> brushIds;
  const PixelBrushNode(this.params, this.brushIds);

  @override
  String get id => 'pixelBrushes';
  @override
  NodeKind get kind => NodeKind.pixelBrushes;

  @override
  int get fp => Object.hashAll([
    for (final id in brushIds)
      Object.hash(
        id,
        brushManifests.firstWhere((m) => m.id == id).hashMarks(params),
      ),
  ]);

  @override
  Set<ShaderId> get shaders => {for (final id in brushIds) ShaderId.brush(id)};

  @override
  Future<ui.Image> run(NodeContext ctx, ui.Image input) async {
    final providers = [for (final id in brushIds) ctx.brushLayer(id)];
    // 增量缓存的键：输入图（develop 输出）由上游节点唯一决定
    final developKey = ctx.chainKey;

    if (providers.length >= 2) {
      // 链式中后层输入来自前层输出，按输入键的缓存无效
      for (final p in providers) {
        p.invalidate();
      }
      return _renderTimeOrderedStamps(input, providers, developKey);
    }

    final provider = providers.single;
    final layer = await provider.render(
      params: params,
      developOutput: input,
      developKey: developKey,
      targetWidth: input.width,
      targetHeight: input.height,
    );
    if (!layer.active || layer.texture == null) return input;
    // provider 内部可能缓存这张纹理，取安全副本
    return layer.texture!.clone();
  }

  /// 按笔画时间戳排序合并渲染
  ///
  /// 先按 [StampMark.createdAt] 拆分笔画（Dart sort 不稳定不能直接全量排序），
  /// 再按笔画时间戳排序、合并相邻同类型批次，逐组调用 [BrushLayerProvider.render]
  /// 每组前 [BrushLayerProvider.invalidate]：这条路径不走增量缓存的 count 匹配，
  /// 必须清空避免读到旧纹理
  Future<ui.Image> _renderTimeOrderedStamps(
    ui.Image developOutput,
    List<BrushLayerProvider> providers,
    int developKey,
  ) async {
    final strokes =
        <({String brushId, List<StampMark> marks, DateTime createdAt})>[];
    for (final p in providers) {
      final raw = params.brushMarks[p.id] ?? const [];
      if (raw.isNotEmpty) _buildStrokes(strokes, raw.toList(), p.id);
    }
    if (strokes.isEmpty) return developOutput;

    strokes.sort((a, b) => a.createdAt.compareTo(b.createdAt));

    ui.Image current = developOutput;
    bool currentOwned = false;
    try {
      for (int si = 0; si < strokes.length;) {
        final bid = strokes[si].brushId;
        final batch = <StampMark>[];
        while (si < strokes.length && strokes[si].brushId == bid) {
          batch.addAll(strokes[si].marks);
          si++;
        }

        final provider = providers.firstWhere((p) => p.id == bid);
        final subsetParams = params.copyWith(brushMarks: {bid: batch});

        provider.invalidate();
        final layer = await provider.render(
          params: subsetParams,
          developOutput: current,
          developKey: developKey,
          targetWidth: developOutput.width,
          targetHeight: developOutput.height,
        );
        if (layer.active && layer.texture != null) {
          final next = layer.texture!.clone();
          if (currentOwned) current.dispose();
          current = next;
          currentOwned = true;
        }
      }
    } catch (_) {
      if (currentOwned) current.dispose();
      rethrow;
    }
    return current;
  }

  /// 按相同 createdAt 拆分笔画，保持笔画内 marks 原始顺序
  static void _buildStrokes(
    List<({String brushId, List<StampMark> marks, DateTime createdAt})> out,
    List<StampMark> marks,
    String brushId,
  ) {
    if (marks.isEmpty) return;
    int start = 0;
    for (int i = 1; i <= marks.length; i++) {
      if (i == marks.length || marks[i].createdAt != marks[start].createdAt) {
        out.add((
          brushId: brushId,
          marks: marks.sublist(start, i),
          createdAt: marks[start].createdAt,
        ));
        start = i;
      }
    }
  }
}
