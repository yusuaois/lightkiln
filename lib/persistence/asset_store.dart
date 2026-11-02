import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

import 'atomic_file.dart';

/// 嵌入 sidecar 的资产 PNG 总量上限，超过后新资产改存旁路目录（§3.1.12）
const kAssetEmbedLimitBytes = 2 * 1024 * 1024;

/// 单通道 8 位蒙版资产（SAM / 智能选区的 baseRaster）。
///
/// 内容寻址：[sha256] 对 `mask8:<w>x<h>:` 加像素计算，[id] 取它的前 32 位。
/// 同样的栅格在任何文件里都得到同一个 id。
class MaskAsset {
  static const kind = 'mask8';

  final String id;
  final String sha256;
  final int width;
  final int height;
  final Uint8List pixels;

  MaskAsset._(this.id, this.sha256, this.width, this.height, this.pixels);

  factory MaskAsset(Uint8List pixels, int width, int height) {
    if (pixels.length != width * height) {
      throw ArgumentError('像素数 ${pixels.length} ≠ $width×$height');
    }
    final hex = digest(pixels, width, height);
    return MaskAsset._('a_${hex.substring(0, 32)}', hex, width, height, pixels);
  }

  static String digest(Uint8List pixels, int width, int height) {
    final sink = _DigestSink();
    final input = crypto.sha256.startChunkedConversion(sink);
    input.add(utf8.encode('$kind:${width}x$height:'));
    input.add(pixels);
    input.close();
    return sink.value.toString();
  }

  Uint8List encodePng() => img.encodePng(
    img.Image.fromBytes(
      width: width,
      height: height,
      bytes: pixels.buffer,
      bytesOffset: pixels.offsetInBytes,
      numChannels: 1,
    ),
  );

  /// 解出 PNG 的单通道像素；不是 [width]×[height] 或解码失败时返回 null
  static Uint8List? decodePng(Uint8List png, int width, int height) {
    final image = img.decodePng(png);
    if (image == null || image.width != width || image.height != height) {
      return null;
    }
    final bytes = image.getBytes(order: img.ChannelOrder.red);
    return bytes.length == width * height ? Uint8List.fromList(bytes) : null;
  }
}

class _DigestSink implements Sink<crypto.Digest> {
  late crypto.Digest value;
  @override
  void add(crypto.Digest data) => value = data;
  @override
  void close() {}
}

/// JSON 里所有 `"asset": "a_…"` 引用（包括未知项、未解析引用里的）。
/// 写入后的清理以它为准，所以读不懂的数据引用的资产也不会被删。
Set<String> collectAssetRefs(Object? json) {
  final out = <String>{};
  void walk(Object? v) {
    if (v is Map) {
      for (final e in v.entries) {
        if (e.key == 'asset' && e.value is String && _isAssetId(e.value)) {
          out.add(e.value as String);
        } else {
          walk(e.value);
        }
      }
    } else if (v is List) {
      v.forEach(walk);
    }
  }

  walk(json);
  return out;
}

final _assetIdPattern = RegExp(r'^a_[0-9a-f]{32}$');
bool _isAssetId(Object? s) => s is String && _assetIdPattern.hasMatch(s);

/// 一个 sidecar 的资产存储。资产表（sidecar 的 `assets`）的条目：
/// `{ "kind": "mask8", "w", "h", "sha256", "png": "<base64>" }`，
/// 或者存在旁路目录 `<raw>.e4pix.assets/` 里：`{ …, "file": "<目录名>/<id>.mask" }`。
///
/// 旁路文件内容是 PNG，但扩展名故意不用 `.png`：联机拍摄的目录监听是递归的、
/// 会把 `.png` 当成新照片导入；Android 媒体库也会把它们收进相册。
///
/// 所有方法都只用 dart:io，可以在 isolate 里调用。同一个 sidecar 不能并发写
/// （由 SidecarWriter 保证），否则清理可能删掉另一次写入刚写的文件。
class AssetStore {
  final String sidecarPath;
  AssetStore(this.sidecarPath);

  /// `IMG_0001.ARW.e4pix.json` → `IMG_0001.ARW.e4pix.assets`
  String get dirPath => sidecarPath.endsWith('.json')
      ? '${sidecarPath.substring(0, sidecarPath.length - 5)}.assets'
      : '$sidecarPath.assets';

  static const _fileExt = '.mask';

  String _relFile(String id) => '${p.basename(dirPath)}/$id$_fileExt';

  /// 解出资产表里能读出的蒙版：id → 像素。缺文件、PNG 坏、尺寸或哈希不符的
  /// 不在结果里，引用它们的数据保持未解析、原样写回。
  Future<Map<String, Uint8List>> load(Object? table) async {
    final out = <String, Uint8List>{};
    if (table is! Map) return out;
    for (final e in table.entries) {
      final id = e.key, entry = e.value;
      if (!_isAssetId(id) || entry is! Map) continue;
      final w = entry['w'], h = entry['h'], sha = entry['sha256'];
      if (entry['kind'] != MaskAsset.kind || w is! int || h is! int) continue;
      if (sha is! String) continue;
      try {
        final Uint8List png;
        if (entry['png'] is String) {
          png = base64.decode(entry['png'] as String);
        } else if (entry['file'] == _relFile(id as String)) {
          // 只认我们自己的命名，不跟随任意路径
          png = Uint8List.fromList(
            await AtomicFile.readBytes(p.join(dirPath, '$id$_fileExt')),
          );
        } else {
          continue;
        }
        final pixels = MaskAsset.decodePng(png, w, h);
        if (pixels == null || MaskAsset.digest(pixels, w, h) != sha) continue;
        out[id as String] = pixels;
      } catch (_) {
        // 读不出就当缺失
      }
    }
    return out;
  }

  /// 生成新的资产表并写旁路文件。
  ///
  /// [assets] 是这次要写的栅格；[carried] 是旧资产表里仍被引用、这次没有新数据的
  /// 条目（未知项、未解析的引用），原样保留。新资产 PNG 总量不超过
  /// [kAssetEmbedLimitBytes] 时嵌入 base64，否则每个都写成旁路文件（tmp + rename；
  /// 内容寻址，同名同大小的文件已存在就跳过）。旁路文件必须在 JSON 之前写。
  Future<Map<String, dynamic>> store(
    Map<String, MaskAsset> assets, {
    Map<String, dynamic> carried = const {},
  }) async {
    final pngs = {for (final a in assets.values) a.id: a.encodePng()};
    final total = pngs.values.fold<int>(0, (s, b) => s + b.length);
    final external = total > kAssetEmbedLimitBytes;
    if (external) await Directory(dirPath).create(recursive: true);

    final table = <String, dynamic>{...carried};
    for (final a in assets.values) {
      final png = pngs[a.id]!;
      if (external) {
        final f = File(p.join(dirPath, '${a.id}$_fileExt'));
        if (!(await f.exists() && await f.length() == png.length)) {
          await AtomicFile.writeBytes(f.path, png);
        }
        table[a.id] = {..._entryHead(a), 'file': _relFile(a.id)};
      } else {
        table[a.id] = embeddedEntry(a, png);
      }
    }
    return table;
  }

  static Map<String, dynamic> _entryHead(MaskAsset a) => {
    'kind': MaskAsset.kind,
    'w': a.width,
    'h': a.height,
    'sha256': a.sha256,
  };

  /// 嵌入式条目（base64 PNG）。与 [store] 在不超过阈值时写出的条目相同；
  /// 不碰文件，可以在纯函数（迁移、内存里的编码）里用
  static Map<String, dynamic> embeddedEntry(MaskAsset a, [Uint8List? png]) => {
    ..._entryHead(a),
    'png': base64.encode(png ?? a.encodePng()),
  };

  /// 只解嵌入式条目（不读旁路文件），同步。规则与 [load] 相同：解不出、尺寸或哈希不符的不在结果里
  static Map<String, Uint8List> loadEmbedded(Object? table) {
    final out = <String, Uint8List>{};
    if (table is! Map) return out;
    for (final e in table.entries) {
      final id = e.key, entry = e.value;
      if (!_isAssetId(id) || entry is! Map) continue;
      final w = entry['w'], h = entry['h'], sha = entry['sha256'], png = entry['png'];
      if (entry['kind'] != MaskAsset.kind || w is! int || h is! int) continue;
      if (sha is! String || png is! String) continue;
      try {
        final pixels = MaskAsset.decodePng(base64.decode(png), w, h);
        if (pixels == null || MaskAsset.digest(pixels, w, h) != sha) continue;
        out[id as String] = pixels;
      } catch (_) {
        // 读不出就当缺失
      }
    }
    return out;
  }

  /// JSON 写成功（或 sidecar 被删除）之后调用：删掉旁路目录里不在 [keepIds] 中的
  /// 资产文件，目录空了就删掉目录。只删 `a_<32 位十六进制>.mask`，不碰别的文件。
  Future<void> cleanup(Set<String> keepIds) async {
    final dir = Directory(dirPath);
    if (!await dir.exists()) return;
    await for (final f in dir.list()) {
      if (f is! File) continue;
      final name = p.basename(f.path);
      if (!name.endsWith(_fileExt)) continue;
      final id = name.substring(0, name.length - _fileExt.length);
      if (_isAssetId(id) && !keepIds.contains(id)) await f.delete();
    }
    if (await dir.list().isEmpty) await dir.delete();
  }
}
