// The v1 reference data of the visual migration test, computed once with the old renderer and
// stored in test/fixtures/sidecar_v1/m2_reference/<fixture>.json. The test reads it and does not
// render v1.
//
// Only the quantities the criteria need are stored, not reference images. The exceptions are the
// two whole-image variants of global_grain, uncropped and without grain
// (<fixture>_<variant>_v1.png, see loadM2ReferenceImage in m2_helpers.dart).
// - Numbers: footprint centroid, pixel count and window of each retouch stroke; full-coverage
//   difference of each dodge or sponge group.
// - Bitmaps (1 bit per pixel, packed, zlib): coverage {c > 0.5}, clone and heal footprints, pixels
//   where the bases of the two sides disagree.
// - Per-pixel arrays (zlib, mostly 0): difference made by local adjustments at +3 EV, difference
//   with and without the brushes, perceptual change of dodge and sponge at the calibration point
//   (|ΔL*| or |ΔC*| × 100).
//
// Arrays have the full output resolution of the golden samples, because the criteria (IoU 0.98,
// centroid 1 px) are sensitive to 1 px.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'sidecar_v2_helpers.dart';

const kM2ReferenceDir = '$kV1FixtureDir/m2_reference';
const kM2ReferenceVersion = 1;

File m2ReferenceFile(String name) => File('$kM2ReferenceDir/$name.json');

/// Reference data of one fixture, read only.
class M2Reference {
  final Map<String, dynamic> json;
  M2Reference(this.json);

  static M2Reference load(String name) {
    final f = m2ReferenceFile(name);
    if (!f.existsSync()) {
      throw StateError('missing reference data ${f.path} (generated with m2_reference_record before the old renderer was removed)');
    }
    final j = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
    if (j['version'] != kM2ReferenceVersion) {
      throw StateError('${f.path} has version ${j['version']}, expected $kM2ReferenceVersion');
    }
    return M2Reference(j);
  }

  int get w => json['w'] as int;
  int get h => json['h'] as int;

  /// Value at the path a.b.c, or null when it does not exist.
  Object? at(String path) {
    Object? cur = json;
    for (final k in path.split('.')) {
      if (cur is Map<String, dynamic>) {
        cur = cur[k];
      } else if (cur is List && int.tryParse(k) != null) {
        final i = int.parse(k);
        cur = i < cur.length ? cur[i] : null;
      } else {
        return null;
      }
    }
    return cur;
  }

  bool has(String path) => at(path) != null;
  double number(String path) => (at(path)! as num).toDouble();
  List<double> numbers(String path) => [for (final v in at(path)! as List) (v as num).toDouble()];

  Uint8List u8(String path) => _blob(path, 'u8');

  Uint16List u16(String path) {
    final b = _blob(path, 'u16');
    return Uint16List.view(Uint8List.fromList(b).buffer);
  }

  List<bool> mask(String path) {
    final blob = at(path)! as Map<String, dynamic>;
    final n = blob['n'] as int;
    final b = _blob(path, 'mask');
    return [for (var i = 0; i < n; i++) (b[i >> 3] >> (7 - (i & 7))) & 1 == 1];
  }

  Uint8List _blob(String path, String kind) {
    final blob = at(path);
    if (blob is! Map<String, dynamic> || blob['kind'] != kind) {
      throw StateError('reference data $path is not $kind');
    }
    return Uint8List.fromList(zlib.decode(base64Decode(blob['data'] as String)));
  }
}

/// Encoding of the reference data, for the recorder.
abstract final class M2Blob {
  static Map<String, dynamic> _enc(String kind, int n, List<int> bytes) => {
    'kind': kind,
    'n': n,
    'data': base64Encode(zlib.encode(bytes)),
  };

  static Map<String, dynamic> u8(Uint8List v) => _enc('u8', v.length, v);

  static Map<String, dynamic> u16(Uint16List v) =>
      _enc('u16', v.length, Uint8List.view(Uint16List.fromList(v).buffer));

  static Map<String, dynamic> mask(List<bool> m) {
    final b = Uint8List((m.length + 7) >> 3);
    for (var i = 0; i < m.length; i++) {
      if (m[i]) b[i >> 3] |= 1 << (7 - (i & 7));
    }
    return _enc('mask', m.length, b);
  }
}

/// Mean and 99th percentile of the [values] (× 0.01) inside [region], with the same algorithm as
/// perceptualStats.
(double, double) m2StatsOf(Uint16List values, List<bool> region) {
  final v = <double>[
    for (var i = 0; i < region.length; i++)
      if (region[i]) values[i] / 100,
  ];
  if (v.isEmpty) return (0, 0);
  v.sort();
  return (v.reduce((x, y) => x + y) / v.length, v[((v.length - 1) * 0.99).round()]);
}
