import 'package:path/path.dart' as p;

import '../document/document.dart';
import 'adjustment_params.dart';
import 'v1_document_interop.dart';

/// 可选择性同步的调整项分组
enum SyncItem {
  whiteBalance, // temperature, tint
  tone, // exposure, contrast, highlights, shadows, whites, blacks
  presence, // saturation, vibrance
  hsl,
  curves,
  lut, // lutIntensity, lutIntensityB
  locals,
  crop,
  lens, // lens correction params
  perspective, // perspective correction
}

extension SyncItemLabel on SyncItem {
  String get labelKey => switch (this) {
    SyncItem.whiteBalance => 'syncWhiteBalance',
    SyncItem.tone => 'syncTone',
    SyncItem.presence => 'syncPresence',
    SyncItem.hsl => 'syncHsl',
    SyncItem.curves => 'syncCurves',
    SyncItem.lut => 'syncLut',
    SyncItem.locals => 'syncLocals',
    SyncItem.crop => 'syncCrop',
    SyncItem.lens => 'syncLens',
    SyncItem.perspective => 'syncPerspective',
  };
}

/// 批量同步的结果
class SyncReport {
  /// 换上了的张数
  final int synced;

  /// 存不了编辑（读取失败、对不上、源图尺寸不符）或者读不出尺寸的照片：没有换。路径
  final List<String> skipped;

  /// 换上了、而纵横比和来源不同的张数：局部调整只能近似保持
  final int aspectDiffers;

  const SyncReport({this.synced = 0, this.skipped = const [], this.aspectDiffers = 0});

  /// 给用户看的说明。跳过的三张以内写文件名，用 [separator] 连起来，再多写张数。[tr] 是调用方的翻译函数
  String describe(String Function(String key, List<String> args) tr, {required String separator}) => [
    if (skipped.isNotEmpty)
      tr('syncDoneSkipped', [
        '$synced',
        skipped.length > 3 ? tr('shotCount', ['${skipped.length}']) : skipped.map(p.basename).join(separator),
      ])
    else if (aspectDiffers == 0)
      tr('syncDone', ['$synced']),
    if (aspectDiffers > 0) tr('syncAspectWarn', ['$aspectDiffers']),
  ].join('\n');
}

/// 默认勾选：调色风格类（保留各自曝光/白平衡/构图）
const kDefaultSyncItems = {SyncItem.presence, SyncItem.hsl, SyncItem.curves};

/// 把 src 的选中项合并进 target，未选中项保留 target 原值
AdjustmentParams mergeParams(
  AdjustmentParams target,
  AdjustmentParams src,
  Set<SyncItem> items,
) {
  return target.copyWith(
    temperature: items.contains(SyncItem.whiteBalance) ? src.temperature : null,
    tint: items.contains(SyncItem.whiteBalance) ? src.tint : null,
    exposure: items.contains(SyncItem.tone) ? src.exposure : null,
    contrast: items.contains(SyncItem.tone) ? src.contrast : null,
    highlights: items.contains(SyncItem.tone) ? src.highlights : null,
    shadows: items.contains(SyncItem.tone) ? src.shadows : null,
    whites: items.contains(SyncItem.tone) ? src.whites : null,
    blacks: items.contains(SyncItem.tone) ? src.blacks : null,
    saturation: items.contains(SyncItem.presence) ? src.saturation : null,
    vibrance: items.contains(SyncItem.presence) ? src.vibrance : null,
    hsl: items.contains(SyncItem.hsl) ? src.hsl : null,
    curves: items.contains(SyncItem.curves) ? src.curves : null,
    lutIntensity: items.contains(SyncItem.lut) ? src.lutIntensity : null,
    lutIntensityB: items.contains(SyncItem.lut) ? src.lutIntensityB : null,
    locals: items.contains(SyncItem.locals) ? src.locals : null,
    crop: items.contains(SyncItem.crop) ? src.crop : null,
    lensCorrection: items.contains(SyncItem.lens) ? src.lensCorrection : null,
    perspective: items.contains(SyncItem.perspective) ? src.perspective : null,
  );
}

/// 文档版的 [mergeParams]：全局参数按分组合并（经 v1 全局视图，分组规则不变）；
/// 选了局部调整时，用 [src] 的局部调整替换 [target] 的，坐标按 [target] 的网格 retarget
/// （§3.1.4；纵横比不同时只能近似，由调用方提示）。修饰层不同步（v1 的画笔 marks 也不同步）。
/// 恢复历史画面的快照是 [src] 那张照片的，不跟着过去：[target] 里它的快照能用（同步到同一张照片）才带这一项
EditDocument mergeDocument(
  EditDocument target,
  EditDocument src,
  Set<SyncItem> items,
) {
  var out = target.withV1Global(
    mergeParams(target.v1Global, src.v1Global, items),
  );
  if (items.contains(SyncItem.locals)) {
    final locals = src.source == target.source
        ? src.locals
        : src.retarget(target.source).locals;
    bool usable(LocalAdjustment l) => switch (l.effect) {
      HistoryRestoreEffect(:final snapshotId) => target.snapshotRefStatus(snapshotId) == SnapshotRefStatus.ok,
      _ => true,
    };
    out = out.copyWith(locals: [for (final l in locals) if (usable(l)) l]);
  }
  return out;
}
