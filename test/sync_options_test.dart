// Syncing adjustments: a group copies its own parameters and no others, and together the groups
// cover all parameters of the develop panels.
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/models/grain_params.dart';
import 'package:lightkiln/core/models/hsl_bands.dart';
import 'package:lightkiln/core/models/rgb_curves.dart';
import 'package:lightkiln/core/models/sync_options.dart';
import 'package:lightkiln/core/models/tone_curve.dart';
import 'package:lightkiln/core/models/v1_document_interop.dart';

const _plain = EditDocument(source: SourceInfo(800, 600));

const _changed = DevelopParams(
  exposure: 1,
  temperature: 6000,
  tint: 1,
  contrast: 1,
  highlights: 1,
  shadows: 1,
  whites: 1,
  blacks: 1,
  saturation: 1,
  vibrance: 1,
  sharpenAmount: 1,
  sharpenRadius: 2,
  sharpenMasking: 1,
  denoiseLuma: 1,
  denoiseColor: 1,
  lutNameA: 'a',
  lutIntensityA: 0.5,
  lutNameB: 'b',
  lutIntensityB: 0.5,
  curves: RgbCurves(master: ToneCurve([Offset2(0, 0), Offset2(0.5, 0.6), Offset2(1, 1)])),
  hsl: HslBands(hues: [10, 0, 0, 0, 0, 0, 0, 0]),
  grain: GrainParams(amount: 1),
);

void main() {
  DevelopParams sync(Set<SyncItem> items) =>
      mergeDocument(_plain, _plain.copyWith(develop: _changed), items).develop;

  test('all groups together copy every parameter', () {
    final before = _plain.v1Global.toJson(), after = _plain.copyWith(develop: _changed).v1Global.toJson();
    expect(
      [
        for (final key in before.keys)
          if ('${before[key]}' == '${after[key]}') key,
      ],
      ['crop', 'locals', 'lensCorrection', 'perspective', 'srEnabled', 'srScale', 'brushMarks'],
      reason: 'every parameter of the develop panels must differ from its default in this test',
    );
    expect(sync(SyncItem.values.toSet()), _changed);
  });

  test('LUTs are copied with their intensities', () {
    expect(
      sync({SyncItem.lut}),
      const DevelopParams(lutNameA: 'a', lutIntensityA: 0.5, lutNameB: 'b', lutIntensityB: 0.5),
    );
  });

  test('details are denoise, sharpening and grain', () {
    expect(
      sync({SyncItem.detail}),
      const DevelopParams(
        sharpenAmount: 1,
        sharpenRadius: 2,
        sharpenMasking: 1,
        denoiseLuma: 1,
        denoiseColor: 1,
        grain: GrainParams(amount: 1),
      ),
    );
  });
}
