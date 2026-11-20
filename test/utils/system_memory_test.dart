// 系统可用内存（全图超分开始之前用它判断内存够不够）。设备上也跑（设备套件的 sr 组）：Android 上读的是
// /proc/meminfo，要在真机上确认读得到。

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
    // 1 GB – 1 TB，并且不小于此刻的可用内存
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
    // 64 MB – 1 TB：单位弄错（kB / 页）或者读到别的字段时会落在这个范围之外
    expect(bytes!, greaterThan(64 << 20));
    expect(bytes, lessThan(1 << 40));
    // 连读两次差不了多少（不是随机内存里的值）
    final again = SystemMemory.availableBytes()!;
    expect((again - bytes).abs(), lessThan(2 << 30));
  });
}
