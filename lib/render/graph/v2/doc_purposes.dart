import 'package:flutter/foundation.dart';

import '../../../core/document/document.dart';
import '../../../core/geometry/geometry_chain.dart';
import 'doc_graph.dart';

/// Purpose of a render. Decides only the tap and the LOD; the algorithm is the same for all
/// purposes.
enum DocPurpose {
  viewport,
  export,
  thumbnail,
  histogram,
  colorPicker,
  aiInput,
  maskView,

  /// For sampling: the developed image, before local adjustments.
  developedSample,
  samGuide,
  smartRegionGuide,
  historySnapshot,
  historyRestoreSource,
  cropEditor,
  compareBefore,
}

/// LOD rule.
sealed class DocLodRule {
  const DocLodRule();
}

/// The caller gives the output LOD, such as the display LOD or a readback size.
final class OutLodByCaller extends DocLodRule {
  const OutLodByCaller();
}

/// Output LOD 0 (full size).
final class OutLodFull extends DocLodRule {
  const OutLodFull();
}

/// The coarsest output LOD whose long edge is at least [minEdge], for thumbnails and histograms.
final class OutLodCoarsest extends DocLodRule {
  final int minEdge;
  const OutLodCoarsest(this.minEdge);
}

/// The whole canonical layer with a long edge of at most [maxEdge], as guide for smart select.
final class CanonMaxEdge extends DocLodRule {
  final int maxEdge;
  const CanonMaxEdge(this.maxEdge);
}

/// Canonical space on the same frame as the requesting render, for the snapshot sub-graph of the
/// history brush.
final class CanonByCaller extends DocLodRule {
  const CanonByCaller();
}

@immutable
class DocPurposeSpec {
  /// The tap. For [DocPurpose.maskView] the request names the local adjustment.
  final DocTapKind tap;

  /// Returns the document to render: the same one or one derived from it (crop editing, comparing
  /// with the original).
  final EditDocument Function(EditDocument doc) document;

  /// Space of the result.
  final GeoSpace space;
  final DocLodRule lod;

  /// Whether export stages follow the render (super-resolution → watermark → encoding). Recorded in
  /// the manifest.
  final bool exportStages;

  /// Whether a request can cover parts of the output layer: tiles (`DocRenderExecutor.renderTiles`)
  /// or batches of rectangles for export (`DocRenderExecutor.renderRegions`). Other purposes render
  /// whole layers only.
  final bool tiles;

  const DocPurposeSpec({
    required this.tap,
    required this.document,
    required this.space,
    required this.lod,
    this.exportStages = false,
    this.tiles = false,
  });
}

EditDocument _same(EditDocument doc) => doc;

/// Removes the crop for crop editing, including orientation, straightening and flips. The display
/// matrix applies the orientation and an overlay draws the crop box. Lens correction and
/// perspective still render.
EditDocument _withoutCrop(EditDocument doc) => doc.copyWith(
  geometry: doc.geometry.copyWith(orient: OrientGeometry.none, crop: CropBox.full),
);

/// Returns the document without any edits, for comparing with the original.
EditDocument _original(EditDocument doc) => EditDocument.original(doc.source);

/// Fixed table of purposes. Callers cannot change it.
const Map<DocPurpose, DocPurposeSpec> docPurposeTable = {
  DocPurpose.viewport: DocPurposeSpec(
    tap: DocTapKind.full,
    document: _same,
    space: GeoSpace.output,
    lod: OutLodByCaller(),
    tiles: true,
  ),
  DocPurpose.export: DocPurposeSpec(
    tap: DocTapKind.full,
    document: _same,
    space: GeoSpace.output,
    lod: OutLodFull(),
    exportStages: true,
    tiles: true,
  ),
  DocPurpose.thumbnail: DocPurposeSpec(
    tap: DocTapKind.full,
    document: _same,
    space: GeoSpace.output,
    lod: OutLodCoarsest(240),
  ),
  DocPurpose.histogram: DocPurposeSpec(
    tap: DocTapKind.full,
    document: _same,
    space: GeoSpace.output,
    lod: OutLodCoarsest(256),
  ),
  DocPurpose.colorPicker: DocPurposeSpec(
    tap: DocTapKind.full,
    document: _same,
    space: GeoSpace.output,
    lod: OutLodByCaller(),
  ),
  DocPurpose.aiInput: DocPurposeSpec(
    tap: DocTapKind.full,
    document: _same,
    space: GeoSpace.output,
    lod: OutLodByCaller(),
  ),
  DocPurpose.maskView: DocPurposeSpec(
    tap: DocTapKind.mask,
    document: _same,
    space: GeoSpace.output,
    lod: OutLodByCaller(),
    tiles: true,
  ),
  DocPurpose.developedSample: DocPurposeSpec(
    tap: DocTapKind.developed,
    document: _same,
    space: GeoSpace.output,
    lod: OutLodByCaller(),
    tiles: true,
  ),
  DocPurpose.samGuide: DocPurposeSpec(
    tap: DocTapKind.retouched,
    document: _same,
    space: GeoSpace.canonical,
    lod: CanonMaxEdge(1024),
  ),
  DocPurpose.smartRegionGuide: DocPurposeSpec(
    tap: DocTapKind.retouched,
    document: _same,
    space: GeoSpace.canonical,
    lod: CanonMaxEdge(1280),
  ),
  DocPurpose.historySnapshot: DocPurposeSpec(
    tap: DocTapKind.retouched,
    document: _same,
    space: GeoSpace.canonical,
    lod: CanonByCaller(),
  ),
  // Source of history restore: the sub-document of the snapshot up to the local adjustments, before
  // sharpen, with the region and LOD of the requesting render. The executor computes it within that
  // render and makes no request of its own; this row serves reference renders and key debugging.
  DocPurpose.historyRestoreSource: DocPurposeSpec(
    tap: DocTapKind.localsApplied,
    document: _same,
    space: GeoSpace.output,
    lod: OutLodByCaller(),
    tiles: true,
  ),
  DocPurpose.cropEditor: DocPurposeSpec(
    tap: DocTapKind.full,
    document: _withoutCrop,
    space: GeoSpace.perspectiveCorrected,
    lod: OutLodByCaller(),
  ),
  DocPurpose.compareBefore: DocPurposeSpec(
    tap: DocTapKind.full,
    document: _original,
    space: GeoSpace.canonical,
    lod: OutLodByCaller(),
  ),
};

extension DocPurposeSpecOf on DocPurpose {
  DocPurposeSpec get spec => docPurposeTable[this]!;
}
