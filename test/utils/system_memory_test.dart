// Available system memory, checked before a full-image super-resolution starts. Also runs on
// devices, in the sr group of the device suite, since Android reads /proc/meminfo, which has to be
// confirmed on a real device.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/utils/system_memory.dart';

void main() {
  test('parseMemAvailable takes the MemAvailable line (kB → bytes), and gives null without it', () {
    const meminfo =
        'MemTotal:       11554244 kB\n'
        'MemFree:          233780 kB\n'
        'MemAvailable:    5173032 kB\n'
        'Buffers:            6808 kB\n';
    expect(SystemMemory.parseMemAvailable(meminfo), 5173032 * 1024);
    expect(SystemMemory.parseMemAvailable('MemTotal: 1 kB\nMemFree: 1 kB\n'), isNull);
    expect(SystemMemory.parseMemAvailable(''), isNull);
  });

  test('parseMemTotal / totalBytes: physical memory, which sets the cache budget on Android', () {
    const meminfo =
        'MemTotal:       11554244 kB\n'
        'MemFree:          233780 kB\n'
        'MemAvailable:    5173032 kB\n';
    expect(SystemMemory.parseMemTotal(meminfo), 11554244 * 1024);
    expect(SystemMemory.parseMemTotal('MemFree: 1 kB\n'), isNull);
    final total = SystemMemory.totalBytes();
    if (!(Platform.isAndroid || Platform.isLinux)) {
      expect(total, isNull, reason: 'not implemented on other platforms, which do not need it');
      return;
    }
    // 1 GB – 1 TB, and at least the memory available now.
    expect(total, isNotNull);
    expect(total!, greaterThan(1 << 30));
    expect(total, lessThan(1 << 40));
    expect(total, greaterThanOrEqualTo(SystemMemory.availableBytes()!));
  });

  test('availableBytes can be read on this device and is plausible', () {
    final bytes = SystemMemory.availableBytes();
    if (!(Platform.isAndroid || Platform.isLinux || Platform.isWindows)) {
      expect(bytes, isNull, reason: 'a platform without support counts as unknown');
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
