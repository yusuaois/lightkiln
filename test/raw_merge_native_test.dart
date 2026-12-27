// RAW 合成从头到尾走一遍真的原生库：绑定的结构体大小对得上，解码、对齐、合成、改名、清理都走通。
//
// 需要编译好的原生库和一组包围曝光的 RAW，所以按环境变量开启，没有就跳过：
//   E4PIX_RAW_LIB        e4pix_raw 动态库的路径
//   E4PIX_MERGE_SAMPLES  放一组包围曝光的文件夹（里面的 RAW / DNG 全部拿来合）。没有真的照片时可以造一组：
//                        native/raw_bridge 的测试程序 `merge_job_test write <文件夹>`
//   E4PIX_MERGE_KEEP     （可以不给）把合出来的文件另存到这个路径。造出来的那一组可以接着用
//                        `merge_job_test verify <这个路径>` 核对结果对不对得上真值（对齐的矩阵用对了才对得上）
// Android 真机上环境变量传不进去，用同名的 --dart-define

import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:e4pix/core/geometry/source_info.dart';
import 'package:e4pix/native/raw_bridge.dart';
import 'package:e4pix/native/raw_bridge_bindings.dart';
import 'package:e4pix/native/raw_merge.dart';
import 'package:e4pix/native/raw_merge_bindings.dart';
import 'package:e4pix/services/hdr/raw_merge_job.dart';

void main() {
  String? env(String name, String defined) => Platform.environment[name] ?? (defined.isEmpty ? null : defined);
  final lib = env('E4PIX_RAW_LIB', const String.fromEnvironment('E4PIX_RAW_LIB'));
  final samples = env('E4PIX_MERGE_SAMPLES', const String.fromEnvironment('E4PIX_MERGE_SAMPLES'));
  final keep = env('E4PIX_MERGE_KEEP', const String.fromEnvironment('E4PIX_MERGE_KEEP'));
  final skip = lib == null || samples == null ? '设置 E4PIX_RAW_LIB 和 E4PIX_MERGE_SAMPLES 才运行（需要原生库和一组照片）' : null;

  const rawExt = {'.rw2', '.arw', '.cr2', '.cr3', '.nef', '.dng', '.orf', '.raf', '.rwl', '.pef'};
  late Directory dir;
  late List<String> paths;

  setUp(() {
    if (skip != null) return;
    // 拷到一个临时的文件夹里合：结果存在第一张旁边
    dir = Directory.systemTemp.createTempSync('e4pix_raw_merge_native_');
    final photos = Directory(p.join(dir.path, 'photos'))..createSync();
    paths = [
      for (final f in Directory(samples!).listSync().whereType<File>())
        if (rawExt.contains(p.extension(f.path).toLowerCase()))
          f.copySync(p.join(photos.path, p.basename(f.path))).path,
    ]..sort();
  });
  tearDown(() {
    if (skip == null) dir.deleteSync(recursive: true);
  });

  List<String> temps() {
    final temp = Directory(p.join(dir.path, 'tmp', RawMergeJob.kTempFolder));
    return temp.existsSync() ? [for (final e in temp.listSync()) p.basename(e.path)] : [];
  }

  RawMergeJob job() => RawMergeJob(
    paths,
    native: RawMergeFfi(libraryPath: lib),
    availableMemory: () => null,
    tempDir: () async => Directory(p.join(dir.path, 'tmp')),
  );

  test('结构体的大小和库里的一样', () {
    // 不一样时构造就抛
    RawMergeBindings(DynamicLibrary.open(lib!));
  }, skip: skip);

  test(
    '合成一组：结果在第一张旁边，临时文件都删了',
    () async {
      expect(paths.length, inInclusiveRange(2, kRawMergeMaxFrames));
      final native = RawMergeFfi(libraryPath: lib);
      final first = await native.probe(paths.first);
      expect(native.freeSpace(dir.path), greaterThan(0));

      final j = job();
      var asked = false;
      final values = <double>[];
      j.progress.addListener(() {
        values.add(j.progress.value.value);
        // 造出来的那一组没有多少能配的角点：对不上就照原样合
        if (j.progress.value.asks && !asked) {
          asked = true;
          j.goOn();
        }
      });
      final output = await j.run();
      expect(output, isNotNull);
      final result = output!.result;
      expect(p.basename(output.file.path), '${p.basenameWithoutExtension(paths.first)}_HDR.dng');
      expect(output.file.lengthSync(), greaterThan(first.width * first.height ~/ 4));
      expect(result.reference, inInclusiveRange(0, paths.length - 1));
      expect(result.exposure[result.reference], 1);
      expect(result.exposure.every((t) => t > 0 && t.isFinite), isTrue);
      expect(result.histogram.fold<int>(0, (a, b) => a + b), greaterThan(0));
      expect(result.baselineExposure, greaterThanOrEqualTo(0));
      expect(values.last, 1);
      expect(temps(), isEmpty);
      expect(Directory(p.dirname(paths.first)).listSync().where((e) => e.path.contains('.part.')), isEmpty);
      if (keep != null) output.file.copySync(keep);
      // 读回来是宽图：一个像素 8 字节，尺寸是摆正后的画面
      final raw = RawBridgeBindings(DynamicLibrary.open(lib!));
      final path = output.file.path.toNativeUtf8();
      final table = malloc<Uint8>(65536);
      final decoded = raw.decodeRgba8(path, 0, table, nullptr);
      try {
        final meta = RawBridge.debugConvertResult(decoded.ref).metadata;
        expect(meta.wide, isTrue);
        final source = meta.rawSourceInfo(librawVersion: '1', demosaic: Demosaic.ahd)!;
        expect(source.wide, isTrue);
        expect((source.width, source.height), (decoded.ref.width, decoded.ref.height));
        expect(decoded.ref.pixelsSize, source.width * source.height * 8);
      } finally {
        raw.freeResult(decoded);
        malloc.free(table);
        malloc.free(path);
      }
      // 合出来的是浮点的 DNG：自己不再收它
      await expectLater(
        native.probe(output.file.path),
        throwsA(isA<RawMergeUnsupportedException>().having((e) => e.kind, 'kind', RawMergeKind.float)),
      );
      // ignore: avoid_print
      print(
        '${paths.length} frames ${first.width}x${first.height}: reference ${result.reference}, exposures ${result.exposure}, '
        'measured ${result.measured}, asked $asked, moved ${result.movedShare}, ${output.file.lengthSync()} bytes',
      );
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 10)),
  );

  test('一开始就取消：什么都不留', () async {
    final j = job();
    final result = j.run();
    expect(j.cancel(), isTrue);
    expect(await result, isNull);
    expect(temps(), isEmpty);
    expect(Directory(p.dirname(paths.first)).listSync().length, paths.length);
  }, skip: skip);
}
