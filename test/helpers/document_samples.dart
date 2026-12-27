// Samples of the v2 document model that use every object kind and every field. Shared by the codec,
// fingerprint and field audit tests.

import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/geometry/raster_frame.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/models/grain_params.dart';
import 'package:lightkiln/core/models/hsl_bands.dart';
import 'package:lightkiln/core/models/lens_correction_params.dart';
import 'package:lightkiln/core/models/perspective_params.dart';
import 'package:lightkiln/core/models/rgb_curves.dart';
import 'package:lightkiln/core/models/tethered_shot.dart';
import 'package:lightkiln/core/models/tone_curve.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/persistence/asset_store.dart';
import 'package:lightkiln/persistence/codec_v2/codec_v2.dart';

const kSampleSource = SourceInfo(
  6000,
  4000,
  orientation: SourceOrientation.libraw(6),
  decoder: SourceDecoder.libraw('0.22.0', Demosaic.ahd),
);

Stroke sampleStroke(
  String id, {
  double x0 = 100,
  double y0 = 200,
  int n = 12,
  StrokeMode mode = StrokeMode.paint,
  double radius = 38.5,
}) => Stroke(
  id: NodeId(id),
  mode: mode,
  radius: radius,
  hardness: 0.7,
  flow: 0.6,
  opacity: 0.9,
  pressure: const PressureMapping(size: true, flow: false, curve: 'linear', minSize: 0.25),
  points: StrokePoints.fromVecs(
    [for (var i = 0; i < n; i++) Vec2(x0 + i * 7.25, y0 + i * i * 0.5)],
    pressure01: [for (var i = 0; i < n; i++) i / (n - 1)],
    dtMs: [for (var i = 0; i < n; i++) 8 + i % 3],
  ),
);

AssetRef sampleAsset({int w = 64, int h = 48, int seed = 1}) {
  final px = Uint8List(w * h);
  for (var i = 0; i < px.length; i++) {
    px[i] = (i * 37 + seed * 101) % 256;
  }
  final a = MaskAsset(px, w, h);
  return AssetRef(a.id, w, h, px);
}

LocalAdjustment sampleLocal(String id, List<MaskComponent> components, {LocalEffect? effect}) =>
    LocalAdjustment(
      id: NodeId(id),
      name: '局部 $id',
      enabled: true,
      amount: 0.85,
      invert: false,
      components: components,
      effect: effect ?? ParamsEffect(LocalParamValues(const {'exposure': -0.5, 'saturation': 12.0})),
      presetId: 'dodge',
    );

RetouchLayer sampleRetouchLayer({String id = 'r_layer1', String strokePrefix = 's_rt'}) => RetouchLayer(
  id: NodeId(id),
  name: '修饰',
  enabled: true,
  opacity: 0.95,
  strokes: [
    RetouchStroke(
      stroke: sampleStroke('${strokePrefix}1', x0: 500),
      toolId: 'clone',
      toolVersion: 1,
      data: const OffsetToolData(Vec2(-312.0, 40.5)),
    ),
    RetouchStroke(
      stroke: sampleStroke('${strokePrefix}2', x0: 900, n: 3),
      toolId: 'heal',
      toolVersion: 1,
      data: const OffsetToolData(Vec2(12, -8)),
    ),
    RetouchStroke(
      stroke: sampleStroke('${strokePrefix}3', x0: 1300, n: 1),
      toolId: 'spotHeal',
      toolVersion: 1,
      data: const SpotHealData(offset: Vec2(30, 4)),
    ),
    RetouchStroke(
      stroke: sampleStroke('${strokePrefix}4', x0: 1400, n: 2),
      toolId: 'spotHeal',
      toolVersion: 1,
      data: SpotHealData.pending,
    ),
    RetouchStroke(
      stroke: sampleStroke('${strokePrefix}5', x0: 1500),
      toolId: 'history',
      toolVersion: 1,
      data: const HistoryToolData(snapshotId: NodeId('h_snap1')),
    ),
  ],
);

/// Document that uses every component, effect, tool and snapshot kind.
EditDocument sampleDocument() {
  final brush = BrushComponent(
    id: const NodeId('c_brush1'),
    op: MaskOp.add,
    enabled: true,
    opacity: 0.8,
    strokes: [sampleStroke('s_a'), sampleStroke('s_b', mode: StrokeMode.erase, x0: 140)],
    refine: const EdgeRefine(tolerance: 0.2, edgeStrength: 0.7),
  );
  final local1 = sampleLocal('l_one', [
    RasterComponent(
      id: const NodeId('c_raster1'),
      asset: sampleAsset(),
      frame: const RasterFrame(Rect.fromLTRB(0, 0, 6000, 4000), 64, 48),
      provenance: const RasterProvenance(
        producer: 'sam',
        model: 'sam2-tiny',
        modelVersion: '1.0',
        seeds: [(1200.5, 800.0, 1), (100.0, 50.0, -1)],
        guideTap: 'retouched',
        guideMaxEdge: 1024,
      ),
    ),
    brush,
    const LuminanceRangeComponent(
      id: NodeId('c_lum1'),
      op: MaskOp.intersect,
      opacity: 0.9,
      curve: LumPresetCurve(LumPreset.highlights),
    ),
  ]);
  final local2 = sampleLocal('l_two', [
    const LinearGradientComponent(
      id: NodeId('c_lin1'),
      op: MaskOp.subtract,
      start: Vec2(10, 20),
      end: Vec2(3000.25, 1999.5),
    ),
    const RadialGradientComponent(
      id: NodeId('c_rad1'),
      op: MaskOp.add,
      enabled: false,
      center: Vec2(2500, 1500),
      rx: 400,
      ry: 250.5,
      rotation: 0.3,
      feather: 0.4,
      inverted: true,
    ),
    const LuminanceRangeComponent(
      id: NodeId('c_lum2'),
      curve: LumCustomCurve(lo: 0.2, hi: 0.7, feather: 0.05),
    ),
    const ColorRangeComponent(
      id: NodeId('c_col1'),
      opacity: 0.8,
      samples: [
        [0.2031, 0.4375, 0.7422],
        [0.9102, 0.8516, 0.5],
      ],
      range: 0.375,
    ),
  ]);
  final h2 = sampleLocal('l_hist', [
    BrushComponent(id: const NodeId('c_brush2'), strokes: [sampleStroke('s_c', x0: 2000)]),
  ], effect: const HistoryRestoreEffect(NodeId('h_snap1')));

  final snap1 = HistorySnapshot(
    label: '快照 1',
    at: DateTime.utc(2026, 11, 1, 10, 30, 15, 123),
    fromRevision: 7,
    develop: const DevelopParams(exposure: 0.25, denoiseLuma: 20),
    retouch: RetouchStack(layers: [sampleRetouchLayer()]),
    locals: [local1],
  );
  final snap2 = HistorySnapshot(
    label: '快照 2',
    at: DateTime.utc(2026, 11, 2, 9),
    fromRevision: 12,
    locals: [
      sampleLocal('l_nested', [
        BrushComponent(id: const NodeId('c_brush3'), strokes: [sampleStroke('s_d', x0: 2500)]),
      ], effect: const HistoryRestoreEffect(NodeId('h_snap1'))),
    ],
  );

  return EditDocument(
    source: kSampleSource,
    develop: const DevelopParams(
      exposure: 0.3,
      temperature: 6100,
      tint: 4,
      contrast: 12,
      highlights: -20,
      shadows: 15,
      whites: 3,
      blacks: -4,
      saturation: 6,
      vibrance: 9,
      sharpenAmount: 40,
      sharpenRadius: 1.2,
      sharpenMasking: 10,
      denoiseLuma: 30,
      denoiseColor: 25,
      lutNameA: 'film.cube',
      lutIntensityA: 0.7,
      lutNameB: 'b.cube',
      lutIntensityB: 0.4,
      curves: RgbCurves(
        master: ToneCurve([Offset2(0, 0), Offset2(0.3, 0.25), Offset2(1, 1)]),
        red: ToneCurve([Offset2(0, 0.02), Offset2(1, 0.98)]),
      ),
      hsl: HslBands(
        hues: [1, 0, 0, 0, 0, 0, 0, -2],
        sats: [0, 3, 0, 0, 0, 0, 0, 0],
        lums: [0, 0, 0, 0, 0, 4, 0, 0],
      ),
      grain: GrainParams(amount: 25, size: 1.4),
    ),
    geometry: const DocumentGeometry(
      lens: LensCorrectionParams(
        enabled: true,
        caRed: 1.001,
        caBlue: 0.999,
        distortionEnabled: true,
        distortionK1: -0.05,
        distortionK2: 0.01,
        distortionK3: 0.002,
        distortionK4: 0.0001,
        distortionK5: 0.00001,
        distortionScale: 1.06,
        opticalCenterX: 0.51,
        opticalCenterY: 0.49,
        vignettingEnabled: true,
        vignettingK1: 0.3,
        vignettingK2: -0.1,
        vignettingK3: 0.05,
      ),
      perspective: PerspectiveParams(topLeftX: 0.05, topRightX: -0.05, bottomLeftY: 0.01),
      orient: OrientGeometry(quarterTurns: 1, straighten: 2.5, flipH: true),
      crop: CropBox(x: 0.1, y: 0.05, width: 0.8, height: 0.85),
    ),
    retouch: RetouchStack(layers: [sampleRetouchLayer()]),
    locals: [local1, local2, h2],
    snapshots: {const NodeId('h_snap1'): snap1, const NodeId('h_snap2'): snap2},
    output: const OutputParams(srEnabled: true, srScale: 2),
    revision: 42,
  );
}

SidecarV2 sampleFile() => SidecarV2(
  document: sampleDocument(),
  rating: 3,
  flag: ShotFlag.pick,
  writer: RawJson(const {'app': 'lightkiln-test', 'at': '2026-11-02T00:00:00.000Z'}),
);

/// [n] noise rasters of 1100², nearly incompressible (about 1.2 MB each as PNG). Two are too much to
/// be embedded in the edit file.
SidecarV2 noiseFile(int n) {
  final rnd = math.Random(7);
  final locals = <LocalAdjustment>[];
  for (var k = 0; k < n; k++) {
    final px = Uint8List.fromList(List.generate(1100 * 1100, (_) => rnd.nextInt(256)));
    final a = MaskAsset(px, 1100, 1100);
    locals.add(
      LocalAdjustment(
        id: NodeId('l_noise$k'),
        components: [
          RasterComponent(
            id: NodeId('c_noise$k'),
            asset: AssetRef(a.id, 1100, 1100, px),
            frame: const RasterFrame(Rect.fromLTRB(0, 0, 6000, 4000), 1100, 1100),
          ),
        ],
        effect: ParamsEffect(LocalParamValues(const {'exposure': 1.0})),
      ),
    );
  }
  return SidecarV2(document: EditDocument(source: kSampleSource, locals: locals));
}
