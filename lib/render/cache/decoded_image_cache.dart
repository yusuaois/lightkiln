import 'dart:ui' as ui;

import '../../native/raw_bridge.dart';

/// A cached decode: preview-sized image, metadata and dimensions.
///
/// [DecodedImageCache] owns [image] and disposes it on eviction. Callers must not dispose it.
class CachedDecode {
  final ui.Image image;
  final RawMetadata metadata;
  final int width;
  final int height;
  final int bitsPerChannel;

  /// Demosaic behind this image of a RAW (`Demosaic.ppg` or `Demosaic.ahd`), or null for a standard
  /// photo.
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

/// LRU cache of preview-sized source images, by file path.
///
/// An image belongs either to this cache or to `ImageNotifier`, and is released exactly once:
/// - [put] returned true: the cache owns it ([ownsImage]) and disposes it on eviction.
/// - Otherwise `ImageNotifier` owns it and disposes it when it switches images.
/// - The image on screen ([setInUse]) is never disposed here. Removing it from the cache hands it
///   back to `ImageNotifier`.
class DecodedImageCache {
  DecodedImageCache._();
  static final instance = DecodedImageCache._();

  final _map = <String, CachedDecode>{};
  int _capacity = 3;

  int get capacity => _capacity;

  /// Image that `ImageNotifier` holds and shows, or null.
  ui.Image? _inUse;

  /// Tells the cache which image `ImageNotifier` holds now.
  void setInUse(ui.Image? image) => _inUse = image;

  /// Sets the capacity and evicts what no longer fits. 0 disables and clears the cache.
  void setCapacity(int n) {
    _capacity = n < 0 ? 0 : n;
    _evictToCapacity();
  }

  /// Returns the entry for [path] and marks it as most recently used.
  CachedDecode? get(String path) {
    final hit = _map.remove(path);
    if (hit != null) _map[path] = hit;
    return hit;
  }

  bool containsPath(String path) => _map.containsKey(path);

  /// Whether the cache owns [image].
  bool ownsImage(ui.Image image) =>
      _map.values.any((c) => identical(c.image, image));

  /// Stores [entry] and returns whether the cache took ownership of its image.
  ///
  /// With a capacity of 0 it returns false and the image stays with the caller. An older image
  /// under the same path is disposed.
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

  /// Removes and disposes the entry for [path], when the file was deleted or changed.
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

  /// Releases an image that leaves the cache, unless it is on screen.
  void _release(ui.Image img) {
    if (identical(img, _inUse)) return;
    _disposeLater(img);
  }

  // Disposes later, so that asynchronous renders can drop their references first.
  void _disposeLater(ui.Image img) {
    Future.delayed(const Duration(milliseconds: 100), () {
      try {
        img.dispose();
      } catch (_) {}
    });
  }
}
