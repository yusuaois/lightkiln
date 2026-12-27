import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../render/cache/decoded_image_cache.dart';
import '../stored_setting.dart';

/// Capacity of the preview decode cache in photos, 0 = no cache.
class ImageCacheCapacity extends StoredSetting<int> {
  ImageCacheCapacity() : super('image_cache_capacity', _defaultForPlatform());

  static const _desktopDefault = 6;
  static const _mobileDefault = 3;

  static int _defaultForPlatform() {
    if (kIsWeb) return _mobileDefault;
    try {
      // Adapt to the memory of the system, or use the platform default when it is unknown.
      final totalMem = _estimateTotalMemoryGB();
      if (totalMem <= 0) {
        return (Platform.isAndroid || Platform.isIOS)
            ? _mobileDefault
            : _desktopDefault;
      }
      if (totalMem <= 4) return 2; // low
      if (totalMem <= 8) return 4; // medium
      if (totalMem <= 16) return 8; // common for desktops
      return 12; // workstations
    } catch (_) {
      return _desktopDefault;
    }
  }

  static int _estimateTotalMemoryGB() {
    try {
      if (Platform.isAndroid || Platform.isIOS) {
        return 0;
      }
      if (Platform.isLinux) {
        final meminfo = File('/proc/meminfo').readAsStringSync();
        final match = RegExp(r'MemTotal:\s+(\d+)').firstMatch(meminfo);
        if (match != null) {
          return (int.parse(match.group(1)!) / 1024 / 1024).round();
        }
      } else if (Platform.isMacOS) {
        final result = Process.runSync('sysctl', ['-n', 'hw.memsize']);
        if (result.exitCode == 0) {
          return (int.parse(result.stdout.toString().trim()) /
                  1024 /
                  1024 /
                  1024)
              .round();
        }
      } else if (Platform.isWindows) {
        return 16;
      }
    } catch (_) {}
    return 0;
  }

  @override
  int build() {
    listenSelf((_, v) => DecodedImageCache.instance.setCapacity(v));
    return super.build();
  }
}

final imageCacheCapacityProvider = NotifierProvider<ImageCacheCapacity, int>(ImageCacheCapacity.new);
