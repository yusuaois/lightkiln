import 'dart:ui' as ui;

import '../../native/raw_bridge.dart';

/// 缓存的解码结果：preview 级 ui.Image + 元数据 + 尺寸信息
///
/// image 的生命周期由 [DecodedImageCache] 接管——淘汰时 dispose
/// 调用方拿到后只读不 dispose
class CachedDecode {
  final ui.Image image;
  final RawMetadata metadata;
  final int width;
  final int height;
  final int bitsPerChannel;

  /// RAW：这张缩小图是哪种去马赛克的结果（`Demosaic.ppg` / `Demosaic.ahd`）；标准图为 null
  final String? demosaic;

  const CachedDecode({
    required this.image,
    required this.metadata,
    required this.width,
    required this.height,
    required this.bitsPerChannel,
    this.demosaic,
  });
}

/// 解码后 preview 的 LRU 缓存（按图片路径）
///
/// 缓存 develop 之前的源图。
///
/// **一张图要么归缓存，要么归 `ImageNotifier`，恰好释放一次**（阶段 6 审查的收尾，第 5 项）：
/// - 在缓存里的（[put] 返回 true、[ownsImage]）归缓存：淘汰 / 失效时由缓存释放，调用方不要 dispose；
/// - 不在缓存里的（容量为 0 时 [put] 不接管；被淘汰时正在显示）归 `ImageNotifier`：它换图时释放；
/// - **正在显示的那一张（[setInUse]）缓存不释放**：淘汰、清空、被同一路径的新图替换时，只是把它从缓存里拿掉、
///   交还给 `ImageNotifier`。原来容量为 0 时 `put` 把传进来的图 100 ms 后释放（它正显示着），运行中把容量
///   调到 0 时缓存清空也把它一起释放
class DecodedImageCache {
  DecodedImageCache._();
  static final instance = DecodedImageCache._();

  final _map = <String, CachedDecode>{};
  int _capacity = 3;

  int get capacity => _capacity;

  /// `ImageNotifier` 手里正拿着、屏幕上正显示的那张图（没有时为 null）
  ui.Image? _inUse;

  /// `ImageNotifier` 换了手里的图时告诉缓存
  void setInUse(ui.Image? image) => _inUse = image;

  /// 设置容量 变小立即淘汰多余项；0 = 禁用并清空
  void setCapacity(int n) {
    _capacity = n < 0 ? 0 : n;
    _evictToCapacity();
  }

  /// 取缓存，命中则提升为最近使用
  CachedDecode? get(String path) {
    final hit = _map.remove(path);
    if (hit != null) _map[path] = hit;
    return hit;
  }

  bool containsPath(String path) => _map.containsKey(path);

  /// 该 image 是否由缓存持有
  bool ownsImage(ui.Image image) =>
      _map.values.any((c) => identical(c.image, image));

  /// 存入缓存，返回**缓存有没有接管这张图**。接管了（true）：淘汰时由缓存释放。没接管（false，容量为 0）：
  /// 图仍归调用方，缓存不碰它。已有同 path 的旧项且 image 不同时，旧 image 由缓存释放
  bool put(String path, CachedDecode entry) {
    if (_capacity <= 0) return false;
    final existing = _map.remove(path);
    if (existing != null && !identical(existing.image, entry.image)) {
      _release(existing.image);
    }
    _map[path] = entry;
    _evictToCapacity();
    return true;
  }

  /// 移除并 dispose 指定 path（文件被删/改时）
  void invalidate(String path) {
    final c = _map.remove(path);
    if (c != null) _release(c.image);
  }

  void clear() {
    for (final c in _map.values) {
      _release(c.image);
    }
    _map.clear();
  }

  void _evictToCapacity() {
    while (_map.length > _capacity) {
      final oldestKey = _map.keys.first;
      final c = _map.remove(oldestKey);
      if (c != null) _release(c.image);
    }
  }

  /// 一张图离开缓存：正在显示的交还给 `ImageNotifier`（不释放），别的释放
  void _release(ui.Image img) {
    if (identical(img, _inUse)) return;
    _disposeLater(img);
  }

  // 延迟 dispose：确保异步渲染引用已释放后再清理 GPU 资源
  void _disposeLater(ui.Image img) {
    Future.delayed(const Duration(milliseconds: 100), () {
      try {
        img.dispose();
      } catch (_) {}
    });
  }
}
