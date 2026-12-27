import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import '../../core/lut/cube_lut.dart';
import '../../services/lut/lut_library.dart';

/// A loaded LUT texture (HALD strip) and its size.
class LutTexture {
  final ui.Image texture;
  final int size;

  /// Load number, increasing within the process.
  ///
  /// Render cache keys use it instead of the name, so a LUT file reloaded with other content after
  /// [LutTextureCache.invalidate] never hits old results.
  final int serial;

  LutTexture(this.texture, this.size) : serial = _nextSerial++;

  static int _nextSerial = 1;
}

/// LRU cache of LUT textures by name.
class LutTextureCache {
  LutTextureCache._();
  static final instance = LutTextureCache._();

  final _map = <String, LutTexture>{};

  /// The LUTs being read, by name.
  final _loading = <String, Completer<LutTexture?>>{};
  final int _capacity = 8;
  final Set<String> _activeLuts = {}; // Never evicted

  /// Names of LUTs that were not in the library, to log each only once.
  final _missing = <String>{};

  /// Protects the LUTs in use from eviction.
  void protect(String? lutA, String? lutB) {
    _activeLuts.clear();
    if (lutA != null && lutA.isNotEmpty) _activeLuts.add(lutA);
    if (lutB != null && lutB.isNotEmpty) _activeLuts.add(lutB);
  }

  LutTexture? peek(String name) {
    final hit = _map.remove(name);
    if (hit != null) _map[name] = hit;
    return hit;
  }

  /// Callers that ask for a LUT while it is being read share that read.
  Future<LutTexture?> load(String name) {
    final cached = peek(name);
    if (cached != null) return Future.value(cached);
    final running = _loading[name];
    if (running != null) return running.future;
    final reading = _loading[name] = Completer<LutTexture?>();
    reading.complete(_read(name, reading));
    return reading.future;
  }

  /// Reads the LUT from its file. When [invalidate] or [clear] dropped [reading] meanwhile, the
  /// texture is for the callers already waiting only and stays out of the cache.
  Future<LutTexture?> _read(String name, Completer<LutTexture?> reading) async {
    try {
      final library = await LutLibrary.listAll();
      LutEntry? entry;
      final target = name.toLowerCase();
      for (final e in library) {
        if (e.name.toLowerCase() == target) {
          entry = e;
          break;
        }
      }
      if (entry == null) {
        if (_missing.add(target)) debugPrint('[LutTextureCache] a LUT that the edits use is not installed');
        return null;
      }

      try {
        final lut = await CubeLut.fromFile(entry.filePath);
        final tex = await lut.toHaldStrip();
        final entry2 = LutTexture(tex, lut.size);
        if (identical(_loading[name], reading)) {
          _put(name, entry2);
        } else {
          _disposeLater(tex);
        }
        return entry2;
      } catch (e) {
        debugPrint('[LutTextureCache] Failed to load LUT "${p.basename(entry.filePath)}": $e');
        return null;
      }
    } finally {
      if (identical(_loading[name], reading)) _loading.remove(name);
    }
  }

  void _put(String name, LutTexture entry) {
    final existing = _map.remove(name);
    if (existing != null && !identical(existing.texture, entry.texture)) {
      _disposeLater(existing.texture);
    }
    _map[name] = entry;

    while (_map.length > _capacity) {
      // The oldest entry that is not protected.
      final keyToEvict = _map.keys.cast<String?>().firstWhere(
        (k) => !_activeLuts.contains(k),
        orElse: () => null,
      );

      if (keyToEvict != null) {
        final old = _map.remove(keyToEvict);
        if (old != null) _disposeLater(old.texture);
      } else {
        break;
      }
    }
  }

  bool ownsTexture(ui.Image tex) =>
      _map.values.any((t) => identical(t.texture, tex));

  void invalidate(String name) {
    _loading.remove(name);
    final old = _map.remove(name);
    if (old != null) _disposeLater(old.texture);
  }

  void clear() {
    for (final t in _map.values) {
      _disposeLater(t.texture);
    }
    _map.clear();
    _loading.clear();
  }

  void _disposeLater(ui.Image img) {
    // Disposes later, like DecodedImageCache.
    Future.delayed(const Duration(milliseconds: 100), () {
      try {
        img.dispose();
      } catch (_) {}
    });
  }
}
