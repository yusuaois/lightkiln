import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

import 'atomic_file.dart';
import 'sidecar_names.dart';

/// Limit for the total PNG size embedded in a sidecar. Beyond it, new assets go to a folder next to
/// it.
const kAssetEmbedLimitBytes = 2 * 1024 * 1024;

/// An 8-bit single-channel mask asset: the baseRaster of SAM or a smart region.
///
/// Addressed by content: [sha256] covers `mask8:<w>x<h>:` and the pixels, and [id] is its first 32
/// digits, so the same raster has the same id in every file.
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
      throw ArgumentError('${pixels.length} pixels do not match $width×$height');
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

  /// Decodes a single-channel PNG. Null when that fails or the size is not [width]×[height].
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

/// All `"asset": "a_…"` references in the JSON, including those in unknown items.
///
/// The cleanup after a write relies on it, so assets of unreadable data are kept.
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

/// Asset storage of one sidecar.
///
/// An entry of its `assets` table is `{ "kind": "mask8", "w", "h", "sha256", "png": "<base64>" }`,
/// or has `"file": "<folder>/<id>.mask"` instead of `png` for a file in `<raw>.lightkiln.assets/`.
/// Those files are PNG with another extension on purpose: folder watching during tethering would
/// import a `.png` as a new photo, and Android would list it in the gallery.
///
/// Uses only dart:io, so it works in isolates. Never write one sidecar concurrently (SidecarWriter
/// prevents it), or the cleanup may delete files another write has just made.
class AssetStore {
  final String sidecarPath;
  AssetStore(this.sidecarPath);

  /// `IMG_0001.ARW.lightkiln.json` → `IMG_0001.ARW.lightkiln.assets`
  String get dirPath => _dirOf(sidecarPath);

  static String _dirOf(String sidecarPath) => sidecarPath.endsWith('.json')
      ? '${sidecarPath.substring(0, sidecarPath.length - 5)}.assets'
      : '$sidecarPath.assets';

  /// Asset folder of the old edit file of the same photo ([kOldSidecarSuffix]), which is only read.
  /// Null for the store of that file itself.
  String? get _oldDirPath => sidecarPath.endsWith(kSidecarSuffix)
      ? _dirOf('${sidecarPath.substring(0, sidecarPath.length - kSidecarSuffix.length)}$kOldSidecarSuffix')
      : null;

  static const _fileExt = '.mask';

  static String _relFile(String dir, String id) => '${p.basename(dir)}/$id$_fileExt';

  /// Path of the asset file that a table entry names. Null for any name that [store] does not write,
  /// so that a sidecar cannot make the app read other files.
  String? _pathOf(String id, Object? name) {
    for (final dir in [dirPath, _oldDirPath]) {
      if (dir != null && name == _relFile(dir, id)) return p.join(dir, '$id$_fileExt');
    }
    return null;
  }

  /// Reads the masks of an asset table: id → pixels.
  ///
  /// Entries with a missing file, damaged PNG, or wrong size or hash are left out. Data that refers
  /// to them stays unresolved and is written back verbatim.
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
        } else {
          final path = _pathOf(id as String, entry['file']);
          if (path == null) continue;
          png = Uint8List.fromList(await AtomicFile.readBytes(path));
        }
        final pixels = MaskAsset.decodePng(png, w, h);
        if (pixels == null || MaskAsset.digest(pixels, w, h) != sha) continue;
        out[id as String] = pixels;
      } catch (_) {
        // Unreadable counts as missing.
      }
    }
    return out;
  }

  /// Writes the asset files and returns the new asset table.
  ///
  /// [assets] are the rasters to write. [carried] are entries of the old table that are still
  /// referenced but have no pixels here (unknown items, unresolved references); they are kept
  /// verbatim, only files in the old folder are copied over ([_takeOver]). New assets are embedded
  /// as base64 up to [kAssetEmbedLimitBytes] in total, otherwise each becomes a file; an existing
  /// file of the same name and size is reused. Call this before writing the JSON.
  Future<Map<String, dynamic>> store(
    Map<String, MaskAsset> assets, {
    Map<String, dynamic> carried = const {},
  }) async {
    final pngs = {for (final a in assets.values) a.id: a.encodePng()};
    final total = pngs.values.fold<int>(0, (s, b) => s + b.length);
    final external = total > kAssetEmbedLimitBytes;
    if (external) await Directory(dirPath).create(recursive: true);

    final table = <String, dynamic>{
      for (final e in carried.entries) e.key: await _takeOver(e.key, e.value),
    };
    for (final a in assets.values) {
      final png = pngs[a.id]!;
      if (external) {
        final f = File(p.join(dirPath, '${a.id}$_fileExt'));
        if (!(await f.exists() && await f.length() == png.length)) {
          await AtomicFile.writeBytes(f.path, png);
        }
        table[a.id] = {..._entryHead(a), 'file': _relFile(dirPath, a.id)};
      } else {
        table[a.id] = embeddedEntry(a, png);
      }
    }
    return table;
  }

  /// Copies the file of a carried entry from the old folder to this one, so that nothing is lost when
  /// the user deletes the old files. When that fails the entry stays, and [load] finds the file in
  /// the old folder.
  Future<Object?> _takeOver(String id, Object? entry) async {
    final from = _oldDirPath;
    if (from == null || !_isAssetId(id) || entry is! Map || entry['file'] != _relFile(from, id)) return entry;
    try {
      final file = File(p.join(dirPath, '$id$_fileExt'));
      if (!await file.exists()) {
        final bytes = await AtomicFile.readBytes(p.join(from, '$id$_fileExt'));
        await Directory(dirPath).create(recursive: true);
        await AtomicFile.writeBytes(file.path, bytes);
      }
    } on FileSystemException {
      return entry;
    }
    return {...entry, 'file': _relFile(dirPath, id)};
  }

  static Map<String, dynamic> _entryHead(MaskAsset a) => {
    'kind': MaskAsset.kind,
    'w': a.width,
    'h': a.height,
    'sha256': a.sha256,
  };

  /// An embedded entry with a base64 PNG, as [store] writes it. Pure, without file access.
  static Map<String, dynamic> embeddedEntry(MaskAsset a, [Uint8List? png]) => {
    ..._entryHead(a),
    'png': base64.encode(png ?? a.encodePng()),
  };

  /// Reads only the embedded entries, synchronously. Same rules as [load].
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
        // Unreadable counts as missing.
      }
    }
    return out;
  }

  /// Deletes asset files that are not in [keepIds], and the folder when it is empty.
  ///
  /// Call it after the JSON was written or the sidecar was deleted. Touches only `a_<32 hex
  /// digits>.mask`.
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
