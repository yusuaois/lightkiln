import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;

/// 系统此刻的可用内存。
///
/// 用在「开始一件很吃内存的事之前先看够不够」（全图超分）：不够就以明确的错误结束，不等系统来杀进程。
/// Android 上可用内存被压到很低时系统不是让分配失败，而是直接杀进程（2304FPN6DC 上低于约 1 GB 时连
/// system_server 都会被重启），`didHaveMemoryPressure` 来不及
abstract final class SystemMemory {
  /// 系统此刻还能给出多少内存（字节）；读不到时为 null（调用方按「不知道」处理，不要当成 0）。
  ///
  /// - Android、Linux：`/proc/meminfo` 的 `MemAvailable`（内核对「不换页还能再分配多少」的估计，包含可以回收的
  ///   缓存）；
  /// - Windows：`GlobalMemoryStatusEx` 的可用物理内存和本进程还能提交的量，取较小的；
  /// - 其他平台（macOS）：null
  static int? availableBytes() {
    try {
      if (Platform.isAndroid || Platform.isLinux) {
        return parseMemAvailable(File('/proc/meminfo').readAsStringSync());
      }
      if (Platform.isWindows) return _windows();
    } catch (e) {
      debugPrint('[SystemMemory] 读不到可用内存：$e');
    }
    return null;
  }

  /// 设备的物理内存（字节）；读不到时为 null。Android、Linux：`/proc/meminfo` 的 `MemTotal`——内核、固件留了
  /// 一部分，比标称的少：标称 8 GB 的手机报 7.2–7.7 GB，12 GB 的报 11.0–11.6 GB。其他平台没有实现（用不到）
  static int? totalBytes() {
    try {
      if (Platform.isAndroid || Platform.isLinux) {
        return parseMemTotal(File('/proc/meminfo').readAsStringSync());
      }
    } catch (e) {
      debugPrint('[SystemMemory] 读不到物理内存：$e');
    }
    return null;
  }

  /// `/proc/meminfo` 的内容 → `MemTotal`（字节）；没有这一行时为 null
  @visibleForTesting
  static int? parseMemTotal(String meminfo) {
    final m = RegExp(r'^MemTotal:\s+(\d+)\s*kB', multiLine: true).firstMatch(meminfo);
    return m == null ? null : int.parse(m.group(1)!) * 1024;
  }

  /// `/proc/meminfo` 的内容 → `MemAvailable`（字节）；没有这一行时为 null
  @visibleForTesting
  static int? parseMemAvailable(String meminfo) {
    final m = RegExp(r'^MemAvailable:\s+(\d+)\s*kB', multiLine: true).firstMatch(meminfo);
    return m == null ? null : int.parse(m.group(1)!) * 1024;
  }

  static int? _windows() {
    final status = calloc<_MemoryStatusEx>();
    try {
      status.ref.dwLength = sizeOf<_MemoryStatusEx>();
      final query = DynamicLibrary.open('kernel32.dll').lookupFunction<
        Int32 Function(Pointer<_MemoryStatusEx>),
        int Function(Pointer<_MemoryStatusEx>)
      >('GlobalMemoryStatusEx');
      if (query(status) == 0) return null;
      // 可用物理内存：超过它就要换页；可提交量：超过它分配直接失败。两个都不能超
      return math.min(status.ref.ullAvailPhys, status.ref.ullAvailPageFile);
    } finally {
      calloc.free(status);
    }
  }
}

/// Win32 的 `MEMORYSTATUSEX`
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
