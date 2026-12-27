import 'dart:convert';
import 'dart:typed_data';

/// Binary leaf of an encoded tree (stroke points): deflated base64 in files, raw bytes for
/// fingerprints.
///
/// Fingerprints must not depend on the compressor: snapshots store them as stroke references, and
/// another zlib version would break those.
final class BinaryBlob {
  final Uint8List bytes;
  const BinaryBlob(this.bytes);
}

/// Fingerprint of a child in an encoded tree, in place of its full encoding.
final class FpRef {
  final int fp;
  const FpRef(this.fp);
}

/// Keys that do not affect rendering and are left out of fingerprints, by object kind.
///
/// Every other field the codec writes is part of the fingerprint.
const renderIrrelevant = <FpKind, Set<String>>{
  FpKind.document: {'revision'},
  FpKind.local: {'id', 'name', 'presetId'},
  FpKind.component: {'id'},
  FpKind.stroke: {'id'},
  FpKind.retouchStroke: {'id'},
  FpKind.retouchLayer: {'id', 'name'},
  // `at` counts: a snapshot may only refer to earlier ones, so changing it can change what is
  // valid.
  FpKind.snapshot: {'label', 'fromRevision'},
};

/// Kinds of objects with their own memoized fingerprint.
enum FpKind {
  document,
  local,
  component,
  stroke,
  retouchStroke,
  retouchLayer,
  snapshot,

  /// Unknown placeholder: hashes the original JSON with all its keys.
  unknown,
}

/// 64-bit FNV-1a over an encoded tree, with a tag per type.
///
/// The algorithm is part of the file format, because stroke references store fingerprints.
final class TreeHasher {
  static const _offset = -3750763034362895579; // 0xcbf29ce484222325
  static const _prime = 1099511628211; // 0x100000001b3

  int _h = _offset;
  final _scratch = ByteData(8);

  void _byte(int b) {
    _h ^= b & 0xff;
    _h *= _prime;
  }

  void _bytes(List<int> bytes) {
    var h = _h;
    for (final b in bytes) {
      h ^= b & 0xff;
      h *= _prime;
    }
    _h = h;
  }

  void _int64(int v) {
    _scratch.setInt64(0, v, Endian.little);
    for (var i = 0; i < 8; i++) {
      _byte(_scratch.getUint8(i));
    }
  }

  void add(Object? v) {
    switch (v) {
      case null:
        _byte(0);
      case bool b:
        _byte(b ? 2 : 1);
      case int i:
        _byte(3);
        _int64(i);
      case double d:
        _byte(4);
        _scratch.setFloat64(0, d, Endian.little);
        for (var i = 0; i < 8; i++) {
          _byte(_scratch.getUint8(i));
        }
      case String s:
        final u = utf8.encode(s);
        _byte(5);
        _int64(u.length);
        _bytes(u);
      case BinaryBlob b:
        _byte(8);
        _int64(b.bytes.length);
        _bytes(b.bytes);
      case FpRef r:
        _byte(9);
        _int64(r.fp);
      case List l:
        _byte(6);
        _int64(l.length);
        for (final e in l) {
          add(e);
        }
      case Map m:
        _byte(7);
        _int64(m.length);
        for (final e in m.entries) {
          add(e.key as String);
          add(e.value);
        }
      default:
        throw ArgumentError('${v.runtimeType} is not allowed in an encoded tree');
    }
  }

  int get value => _h;
}

/// Fingerprint of an encoded tree without the [renderIrrelevant] keys of [kind] at its top level.
int hashTree(FpKind kind, Object? tree) {
  final drop = renderIrrelevant[kind] ?? const <String>{};
  final h = TreeHasher()..add(kind.index);
  if (tree is Map && drop.isNotEmpty) {
    h.add({
      for (final e in tree.entries)
        if (!drop.contains(e.key)) e.key: e.value,
    });
  } else {
    h.add(tree);
  }
  return h.value;
}

/// Fingerprint as 16 hex digits, used as `fp` in stroke references.
String fpHex(int fp) =>
    ((fp >> 32) & 0xffffffff).toRadixString(16).padLeft(8, '0') +
    (fp & 0xffffffff).toRadixString(16).padLeft(8, '0');
