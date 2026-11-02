import 'dart:convert';
import 'dart:typed_data';

/// 编码树里的二进制叶子（笔画点）：写文件时变成 deflate + base64，算指纹时直接用原始字节
/// （指纹不能依赖压缩器的输出，否则 zlib 版本一变，快照里持久化的笔画引用就对不上了）
final class BinaryBlob {
  final Uint8List bytes;
  const BinaryBlob(this.bytes);
}

/// 编码树里的子对象指纹（算父对象指纹时代替子对象的完整编码，修改一笔只重算这条路径）
final class FpRef {
  final int fp;
  const FpRef(this.fp);
}

/// 不影响渲染、不参与指纹的字段（§3.1.4「id 与版本号」）。键是编码树里的对象种类
/// （[FpKind]），值是那一层的键名。**除这里列出的以外，编解码器写出的每个字段都参与指纹**：
/// 指纹就是对编码结果求哈希（去掉这些键），不手挑字段；`test/architecture_test.dart`
/// 逐个字段检查这一条
const renderIrrelevant = <FpKind, Set<String>>{
  FpKind.document: {'revision'},
  FpKind.local: {'id', 'name', 'presetId'},
  FpKind.component: {'id'},
  FpKind.stroke: {'id'},
  FpKind.retouchStroke: {'id'},
  FpKind.retouchLayer: {'id', 'name'},
  // `at` 参与：H2 只能引用更早的快照，改 `at` 可能改变引用是否有效
  FpKind.snapshot: {'label', 'fromRevision'},
};

/// 有自己指纹（记忆在对象上）的对象种类
enum FpKind {
  document,
  local,
  component,
  stroke,
  retouchStroke,
  retouchLayer,
  snapshot,

  /// 读不懂的占位：对原始 JSON 求哈希，不去掉任何键
  unknown,
}

/// 64 位 FNV-1a，按类型标签流式喂入编码树。算法固定（快照的笔画引用把指纹写进了文件），
/// 改它等于改文件格式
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
        throw ArgumentError('编码树里不能有 ${v.runtimeType}');
    }
  }

  int get value => _h;
}

/// 对编码树求指纹：去掉 [kind] 这一层的 [renderIrrelevant] 键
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

/// 指纹的 16 位十六进制（快照里笔画引用的 `fp`）
String fpHex(int fp) =>
    ((fp >> 32) & 0xffffffff).toRadixString(16).padLeft(8, '0') +
    (fp & 0xffffffff).toRadixString(16).padLeft(8, '0');
