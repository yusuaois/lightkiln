import 'dart:math' as math;

import '../../../core/document/document.dart';
import '../../gpu_limits.dart';
import '../../source_pyramid.dart';
import 'doc_purposes.dart';

/// Returns the output LOD for a whole-layer render: the finest level whose long edge does not
/// exceed [maxEdge], k = ⌈log2(long edge / maxEdge)⌉, but not finer than [finestWholeLod]. A
/// [maxEdge] of 0 or less sets no limit.
///
/// The long edge is that of the document the purpose renders: crop editing removes the crop, and
/// comparing with the original has no geometry.
int wholeImageLod(EditDocument doc, DocPurpose purpose, int maxEdge) {
  final shown = purpose.spec.document(doc);
  final size = shown.chain.outputSize;
  final edge = math.max(size.width, size.height);
  var k = finestWholeLod(shown);
  while (maxEdge > 0 && k < 16 && edge / (1 << k) > maxEdge) {
    k++;
  }
  return k;
}

/// Returns the finest level at which [doc] can render as a whole layer. Such a render reads the
/// whole canonical layer, which must fit in a texture (twice as wide for wide-range photos). Finer
/// levels need tiles.
int finestWholeLod(EditDocument doc) {
  final src = doc.source;
  var k = 0;
  while (k < 16) {
    final s = pyramidLevelSize(src.width, src.height, doc.chain.warpSourceLodFor(k));
    if (GpuLimits.fits(src.wide ? 2 * s.width : s.width, s.height)) break;
    k++;
  }
  return k;
}
