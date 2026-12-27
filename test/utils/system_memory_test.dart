// Available system memory, checked before a full-image super-resolution starts. Also runs on
// devices, in the sr group of the device suite, since Android reads /proc/meminfo, which has to be
// confirmed on a real device.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/utils/system_memory.dart';

void main() {
  test('parseMemAvailable：取 MemAvailable 那一行（kB → 字节）；没有这一行时为 null', () {
    const meminfo =
        'MemTotal:       11554244 kB\n'
        'MemFree:          233780 kB\n'
        'MemAvailable:    5173032 kB\n'
        'Buffers:            6808 kB\n';
    expect(SystemMemory.parseMemAvailable(meminfo), 5173032 * 1024);
    expect(SystemMemory.parseMemAvailable('MemTotal: 1 kB\nMemFree: 1 kB\n'), isNull);
    expect(SystemMemory.parseMemAvailable(''), isNull);
  });

  test('parseMemTotal / totalBytes：物理内存（Android 的缓存预算按它分档）', () {
    const meminfo =
        'MemTotal:       11554244 kB\n'
        'MemFree:          233780 kB\n'
        'MemAvailable:    5173032 kB\n';
    expect(SystemMemory.parseMemTotal(meminfo), 11554244 * 1024);
    expect(SystemMemory.parseMemTotal('MemFree: 1 kB\n'), isNull);
    final total = SystemMemory.totalBytes();
    if (!(Platform.isAndroid || Platform.isLinux)) {
      expect(total, isNull, reason: '别的平台没有实现（用不到）');
      return;
    }
    // 1 GB – 1 TB, and at least the memory available now.
    expect(total, isNotNull);
    expect(total!, greaterThan(1 << 30));
    expect(total, lessThan(1 << 40));
    expect(total, greaterThanOrEqualTo(SystemMemory.availableBytes()!));
  });

  test('availableBytes：这台设备上读得到，数值合理', () {
    final bytes = SystemMemory.availableBytes();
    if (!(Platform.isAndroid || Platform.isLinux || Platform.isWindows)) {
      expect(bytes, isNull, reason: '没有实现的平台按「不知道」处理');
      return;
    }
    expect(bytes, isNotNull);
    // 64 MB – 1 TB: a wrong unit (kB, pages) or another field would be outside.
    expect(bytes!, greaterThan(64 << 20));
    expect(bytes, lessThan(1 << 40));
    // Two reads in a row are close, so it is not a value from random memory.
    final again = SystemMemory.availableBytes()!;
    expect((again - bytes).abs(), lessThan(2 << 30));
  });
}
