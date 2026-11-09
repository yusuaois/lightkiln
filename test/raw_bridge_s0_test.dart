// e4pix_read_metadata 的 S0 宽高（阶段 5a，spike S4 ③）：与非 half-size 解码的输出尺寸相同。
//
// 需要编译好的 native 库和样张，所以按环境变量开启，没有就跳过：
//   E4PIX_RAW_LIB      e4pix_raw 动态库的路径（Windows：build/windows/x64/runner/<配置>/e4pix_raw.dll）
//   E4PIX_RAW_SAMPLES  放 RAW 样张的目录（至少包括竖拍 flip 5 / 6、像素非方形的 D1X、Fuji SuperCCD）
// 直接用 dart:ffi 绑定调库（RawBridge 按平台名字找库，测试里找不到）。
//
// Android 真机（§3.5.11 决定 6）：环境变量传不进去，同名的 --dart-define 也可以，库名用
// libe4pix_raw.so（随 app 打包）：
//   flutter run test/raw_bridge_s0_test.dart -d <设备> --dart-define=E4PIX_RAW_LIB=libe4pix_raw.so //     --dart-define=E4PIX_RAW_SAMPLES=/sdcard/Android/data/com.yusuaois.e4pix.debug/files/s0

import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:e4pix/native/raw_bridge_bindings.dart';

void main() {
  String? env(String name, String defined) =>
      Platform.environment[name] ?? (defined.isEmpty ? null : defined);
  final lib = env('E4PIX_RAW_LIB', const String.fromEnvironment('E4PIX_RAW_LIB'));
  final samples = env(
    'E4PIX_RAW_SAMPLES',
    const String.fromEnvironment('E4PIX_RAW_SAMPLES'),
  );
  final skip = lib == null || samples == null
      ? '设置 E4PIX_RAW_LIB 和 E4PIX_RAW_SAMPLES 才运行（需要 native 库和样张）'
      : null;

  const rawExt = {'.rw2', '.arw', '.cr2', '.cr3', '.nef', '.dng', '.orf', '.raf', '.rwl', '.pef'};

  test('每张样张：read_metadata 的 S0 = 解码输出的宽高；flip 是 LibRaw 位域（0 / 3 / 5 / 6）', () {
    final b = RawBridgeBindings(DynamicLibrary.open(lib!));
    final files = Directory(samples!)
        .listSync()
        .whereType<File>()
        .where((f) => rawExt.contains(p.extension(f.path).toLowerCase()))
        .toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    expect(files, isNotEmpty);
    final report = <String>[];
    for (final f in files) {
      final path = f.path.toNativeUtf8();
      try {
        final m = b.readMetadata(path);
        final d = b.decodePreview(path);
        try {
          expect(m.ref.errorCode, 0, reason: f.path);
          expect(d.ref.errorCode, 0, reason: f.path);
          final name = p.basename(f.path);
          report.add(
            '$name：sizes ${m.ref.width}×${m.ref.height}，flip ${m.ref.orientation}，'
            'S0 ${m.ref.s0Width}×${m.ref.s0Height}，解码 ${d.ref.width}×${d.ref.height}',
          );
          expect((m.ref.s0Width, m.ref.s0Height), (d.ref.width, d.ref.height), reason: name);
          // 解码结果里也带同样的 S0
          expect((d.ref.s0Width, d.ref.s0Height), (d.ref.width, d.ref.height), reason: name);
          expect(const {0, 3, 5, 6}, contains(m.ref.orientation), reason: name);
          // flip 含转置（bit2）时 S0 的宽高与传感器可见区互换（像素非方形 / Fuji 另算）
          if (m.ref.orientation & 4 != 0) {
            expect(m.ref.s0Width < m.ref.s0Height, m.ref.width > m.ref.height, reason: name);
          }
        } finally {
          b.freeResult(m);
          b.freeResult(d);
        }
      } finally {
        malloc.free(path);
      }
    }
    // ignore: avoid_print
    print(report.join('\n'));
  }, skip: skip, timeout: const Timeout(Duration(minutes: 10)));
}
