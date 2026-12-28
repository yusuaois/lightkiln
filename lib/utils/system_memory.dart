import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;

/// Memory available now, to check before starting something large such as super-resolution of a
/// whole image.
///
/// When memory runs low, Android and iOS do not fail allocations but kill the process, and
/// `didHaveMemoryPressure` comes too late.
abstract final class SystemMemory {
  /// Memory in bytes the system can still give, null when unknown. Do not treat that as 0.
  ///
  /// - Android, Linux: `MemAvailable` in `/proc/meminfo`, an estimate of what can be allocated
  ///   without swapping, including reclaimable caches.
  /// - Windows: the smaller of available physical memory and what this process can still commit
  ///   (`GlobalMemoryStatusEx`).
  /// - iOS: what this process can take before it is killed, which is much less than the free memory.
  ///   Null in the simulator, which has no such limit.
  /// - Others (macOS): null.
  static int? availableBytes() {
    try {
      if (Platform.isAndroid || Platform.isLinux) {
        return parseMemAvailable(File('/proc/meminfo').readAsStringSync());
      }
      if (Platform.isWindows) return _windows();
      if (Platform.isIOS) {
        final bytes = _iosAvailable();
        return bytes == 0 ? null : bytes;
      }
    } catch (e) {
      debugPrint('[SystemMemory] cannot read the available memory: $e');
    }
    return null;
  }

  /// Physical memory in bytes, null when unknown.
  ///
  /// Android and Linux: `MemTotal` in `/proc/meminfo`, a little less than advertised, because
  /// kernel and firmware reserve some. iOS: `hw.memsize`, a little less too. Not implemented
  /// elsewhere.
  static int? totalBytes() {
    try {
      if (Platform.isAndroid || Platform.isLinux) {
        return parseMemTotal(File('/proc/meminfo').readAsStringSync());
      }
      if (Platform.isIOS) return _iosTotal();
    } catch (e) {
      debugPrint('[SystemMemory] cannot read the physical memory: $e');
    }
    return null;
  }

  /// `MemTotal` in bytes from the content of `/proc/meminfo`, null without that line.
  @visibleForTesting
  static int? parseMemTotal(String meminfo) {
    final m = RegExp(r'^MemTotal:\s+(\d+)\s*kB', multiLine: true).firstMatch(meminfo);
    return m == null ? null : int.parse(m.group(1)!) * 1024;
  }

  /// `MemAvailable` in bytes from the content of `/proc/meminfo`, null without that line.
  @visibleForTesting
  static int? parseMemAvailable(String meminfo) {
    final m = RegExp(r'^MemAvailable:\s+(\d+)\s*kB', multiLine: true).firstMatch(meminfo);
    return m == null ? null : int.parse(m.group(1)!) * 1024;
  }

  static final _iosAvailable = DynamicLibrary.process().lookupFunction<Size Function(), int Function()>(
    'os_proc_available_memory',
  );

  static int? _iosTotal() => using((arena) {
    final query = DynamicLibrary.process().lookupFunction<
      Int32 Function(Pointer<Utf8>, Pointer<Uint64>, Pointer<Size>, Pointer<Void>, Size),
      int Function(Pointer<Utf8>, Pointer<Uint64>, Pointer<Size>, Pointer<Void>, int)
    >('sysctlbyname');
    final bytes = arena<Uint64>(), size = arena<Size>()..value = sizeOf<Uint64>();
    final failed = query('hw.memsize'.toNativeUtf8(allocator: arena), bytes, size, nullptr, 0) != 0;
    return failed ? null : bytes.value;
  });

  static int? _windows() {
    final status = calloc<_MemoryStatusEx>();
    try {
      status.ref.dwLength = sizeOf<_MemoryStatusEx>();
      final query = DynamicLibrary.open('kernel32.dll').lookupFunction<
        Int32 Function(Pointer<_MemoryStatusEx>),
        int Function(Pointer<_MemoryStatusEx>)
      >('GlobalMemoryStatusEx');
      if (query(status) == 0) return null;
      // Beyond the physical memory the system swaps, beyond the commit limit allocations fail: stay
      // below both.
      return math.min(status.ref.ullAvailPhys, status.ref.ullAvailPageFile);
    } finally {
      calloc.free(status);
    }
  }
}

/// Win32 `MEMORYSTATUSEX`.
final class _MemoryStatusEx extends Struct {
  @Uint32()
  external int dwLength;
  @Uint32()
  external int dwMemoryLoad;
  @Uint64()
  external int ullTotalPhys;
  @Uint64()
  external int ullAvailPhys;
  @Uint64()
  external int ullTotalPageFile;
  @Uint64()
  external int ullAvailPageFile;
  @Uint64()
  external int ullTotalVirtual;
  @Uint64()
  external int ullAvailVirtual;
  @Uint64()
  external int ullAvailExtendedVirtual;
}
