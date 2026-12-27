import 'package:path/path.dart' as p;

import '../document/document.dart';
import 'adjustment_params.dart';
import 'v1_document_interop.dart';

/// Groups of adjustments that can be synced.
enum SyncItem {
  whiteBalance, // temperature, tint
  tone, // exposure, contrast, highlights, shadows, whites, blacks
  presence, // saturation, vibrance
  hsl,
  curves,
  lut, // both LUTs and their intensities
  detail, // denoise, sharpening, grain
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
    SyncItem.detail => 'syncDetail',
    SyncItem.locals => 'syncLocals',
    SyncItem.crop => 'syncCrop',
    SyncItem.lens => 'syncLens',
    SyncItem.perspective => 'syncPerspective',
  };
}

/// Result of a batch sync.
class SyncReport {
  /// Number of photos that were changed.
  final int synced;

  /// Paths of photos that were not changed, because their edits cannot be saved or their size
  /// cannot be read.
  final List<String> skipped;

  /// Number of changed photos with another aspect ratio, whose local adjustments are only
  /// approximate.
  final int aspectDiffers;

  const SyncReport({this.synced = 0, this.skipped = const [], this.aspectDiffers = 0});

  /// Text for the user. Names up to three skipped files, joined with [separator], or gives their
  /// number. [tr] is the caller's translation function.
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

/// Items selected by default: the look, without exposure, white balance and framing.
const kDefaultSyncItems = {SyncItem.presence, SyncItem.hsl, SyncItem.curves};

/// Merges the selected items of `src` into [target] and keeps the rest.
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
    lutNameA: items.contains(SyncItem.lut) ? src.lutNameA : null,
    lutIntensity: items.contains(SyncItem.lut) ? src.lutIntensity : null,
    lutNameB: items.contains(SyncItem.lut) ? src.lutNameB : null,
    lutIntensityB: items.contains(SyncItem.lut) ? src.lutIntensityB : null,
    denoiseLuma: items.contains(SyncItem.detail) ? src.denoiseLuma : null,
    denoiseColor: items.contains(SyncItem.detail) ? src.denoiseColor : null,
    sharpenAmount: items.contains(SyncItem.detail) ? src.sharpenAmount : null,
    sharpenRadius: items.contains(SyncItem.detail) ? src.sharpenRadius : null,
    sharpenMasking: items.contains(SyncItem.detail) ? src.sharpenMasking : null,
    grain: items.contains(SyncItem.detail) ? src.grain : null,
    locals: items.contains(SyncItem.locals) ? src.locals : null,
    crop: items.contains(SyncItem.crop) ? src.crop : null,
    lensCorrection: items.contains(SyncItem.lens) ? src.lensCorrection : null,
    perspective: items.contains(SyncItem.perspective) ? src.perspective : null,
  );
}

/// Like [mergeParams], for documents.
///
/// Global parameters are merged by group. When locals are selected, those of [src] replace those of
/// [target], with coordinates moved to its grid; with another aspect ratio this is approximate and
/// the caller tells the user. Retouch layers are never synced. A history restore is copied only
/// when its snapshot is usable in [target], that is, when both are the same photo.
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
