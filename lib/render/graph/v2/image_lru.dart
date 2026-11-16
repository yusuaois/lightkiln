import 'dart:ui' as ui;

/// 按字节的 LRU（阶段 6 子步骤 d：修饰层的笔画补丁、修复的膜；子步骤 g 并入 TileCache）。
///
/// 放进去的图归缓存所有；[get] 返回一份 clone（调用方释放），所以淘汰只释放缓存自己那一份，不影响一次渲染里
/// 正在用的图（渲染开始时把要用的项都取出来，等于在这次渲染里钉住它们）。放进去之前调用方要先
/// `detachImage`（Skia 上 `toImageSync` 的图带着整条链的输入）。
///
/// 字节按 8 位 RGBA 的标称算；Android 上离屏图实际占标称的 2 倍（S3），预算由持有者按平台给
final class ImageLru {
  final int budgetBytes;

  ImageLru(this.budgetBytes);

  /// 插入顺序 = 最近用的在后面
  final _map = <Object, ui.Image>{}; // LinkedHashMap：保持插入顺序。键按 == 比较（record 逐字段）
  int _bytes = 0;

  int get bytes => _bytes;
  int get length => _map.length;

  bool contains(Object key) => _map.containsKey(key);

  /// 命中时返回一份 clone（调用方释放），并记为最近用过
  ui.Image? get(Object key) {
    final img = _map.remove(key);
    if (img == null) return null;
    _map[key] = img;
    return img.clone();
  }

  /// 放进 [image]（归缓存所有）；同一个键原来的图被替换。超过预算时从最久没用的开始丢，至少留下刚放进去的
  void put(Object key, ui.Image image) {
    final old = _map.remove(key);
    if (old != null) {
      _bytes -= _sizeOf(old);
      old.dispose();
    }
    _map[key] = image;
    _bytes += _sizeOf(image);
    while (_bytes > budgetBytes && _map.length > 1) {
      final k = _map.keys.first;
      final img = _map.remove(k)!;
      _bytes -= _sizeOf(img);
      img.dispose();
    }
  }

  void clear() {
    for (final img in _map.values) {
      img.dispose();
    }
    _map.clear();
    _bytes = 0;
  }

  static int _sizeOf(ui.Image img) => img.width * img.height * 4;
}
