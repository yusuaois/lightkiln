// M2 的 v1 参考数据（§3.5.17）：旧渲染器删除之前，用它把 M2 各判据在 v1 一侧需要的量一次算好，
// 存在 test/fixtures/sidecar_v1/m2_reference/<fixture>.json，M2 只读这些数据，不再渲染 v1。
//
// 只存判据要用的量，不存参考图片（例外：global_grain 的两张整图变体渲染，不裁剪 / 关掉颗粒，
// <fixture>_<变体>_v1.png，见 m2_helpers.dart 的 loadM2ReferenceImage，§3.5.18）：
// - 数值：修饰笔画的足迹质心与点数、量的窗口；减淡 / 海绵每组的全覆盖差值；
// - 位图（每像素 1 位，打包后 zlib 压缩）：覆盖率 {c > 0.5}、仿制 / 修复足迹、两边底图不一致的像素；
// - 逐像素数组（zlib 压缩，绝大部分是 0）：局部调整 +3 EV 的差值、去掉画笔前后的差值、减淡 / 海绵
//   在标定点上的感知变化（|ΔL*| 或 |ΔC*| × 100）。
//
// 数组都是全分辨率（黄金样本的输出尺寸），不降采样：判据（IoU 0.98、质心 1 px）对 1 px 敏感，
// 压缩后总量仍在几 MB 以内。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'sidecar_v2_helpers.dart';

const kM2ReferenceDir = '$kV1FixtureDir/m2_reference';
const kM2ReferenceVersion = 1;

File m2ReferenceFile(String name) => File('$kM2ReferenceDir/$name.json');

/// 一个 fixture 的参考数据（只读）
class M2Reference {
  final Map<String, dynamic> json;
  M2Reference(this.json);

  static M2Reference load(String name) {
    final f = m2ReferenceFile(name);
    if (!f.existsSync()) {
      throw StateError('缺少 M2 参考数据 ${f.path}（旧渲染器删除前用 m2_reference_record 生成）');
    }
    final j = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
    if (j['version'] != kM2ReferenceVersion) {
      throw StateError('${f.path} 的版本 ${j['version']}，需要 $kM2ReferenceVersion');
    }
    return M2Reference(j);
  }

  int get w => json['w'] as int;
  int get h => json['h'] as int;

  /// 路径 a.b.c（不存在时为 null）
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
      throw StateError('参考数据 $path 不是 $kind');
    }
    return Uint8List.fromList(zlib.decode(base64Decode(blob['data'] as String)));
  }
}

/// 参考数据的编码（记录器用）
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

/// [values] 里落在 [region] 的数（× 0.01）的平均值和 99% 分位（与 M2 的 perceptualStats 同一个算法）
(double, double) m2StatsOf(Uint16List values, List<bool> region) {
  final v = <double>[
    for (var i = 0; i < region.length; i++)
      if (region[i]) values[i] / 100,
  ];
  if (v.isEmpty) return (0, 0);
  v.sort();
  return (v.reduce((x, y) => x + y) / v.length, v[((v.length - 1) * 0.99).round()]);
}
