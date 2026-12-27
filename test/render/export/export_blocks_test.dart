// 导出逐块渲染（阶段 6 子步骤 f）。设备上也跑（设备套件的 export 组）：
//   flutter run test/render/export/export_blocks_test.dart -d windows
//   flutter run test/device/render_v2_device_suite.dart -d <android 设备> --dart-define=SUITE=export
//
// ① 逐块 ≡ 整图（逐位）：`Exporter.renderPixels`（输出层分块、每块一批、读回拷进 CPU 缓冲）对
//    `DocRenderExecutor.render`（整层一次渲染，测试里保留的整图入口）。块怎么分结果都一样。
// ② 导出 ≡ 预览（同一 LOD，逐位）：对整图预览（render，viewport）和超清预览的 tile（renderTiles）。
// ③ 分批不重复计算：每笔修饰只算一次补丁、每笔修复只算一次膜；画笔覆盖率每个组件每批最多光栅化一次。只有一块时
//    也只上传它要读的那一片。
// ④ 取消、失败：抛出对应的异常，CPU 缓冲和这次导出建的图都已释放；不写出文件。
// ⑤ 输出超过最大纹理边长：整图渲染失败（TextureTooLarge），逐块导出成功、结果与不设上限时相同。
// ⑥ 走真实的 `Exporter.exportDocument`：PNG 解码出来与整图渲染逐位相同；JPEG 与原来的编码方式逐字节相同。
//
// 测试里把块调小（钩子 Exporter.debugBlockEdge），768×512 的图也分成十几块。

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img_pkg;
import 'package:path/path.dart' as p;

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/render/export/export_pixels.dart';
import 'package:e4pix/render/export/exporter.dart';
import 'package:e4pix/render/gpu_limits.dart';
import 'package:e4pix/render/graph/intermediate_format.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_graph.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/raster/stroke_rasterizer.dart';
import 'package:e4pix/render/source_pixels.dart';
import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/render/tiles/tile_id.dart';
import 'package:e4pix/services/image/image_loader.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';
import '../v2/retouch_region_test.dart' show hardRetouch, withLongClone;

const int _w = 768, _h = 512;

Future<Uint8List> _bytes(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

/// 两份同样大的 RGBA：不同的像素数、最大差、第一处
String? _diff(Uint8List a, Uint8List b, int width) {
  if (a.length != b.length) return '长度不同：${a.length} / ${b.length}';
  var n = 0, max = 0;
  String? first;
  for (var i = 0; i < a.length; i += 4) {
    var m = 0;
    for (var c = 0; c < 4; c++) {
      m = math.max(m, (a[i + c] - b[i + c]).abs());
    }
    if (m == 0) continue;
    n++;
    max = math.max(max, m);
    first ??= '(${(i ~/ 4) % width}, ${(i ~/ 4) ~/ width})：${a.sublist(i, i + 4)} / ${b.sublist(i, i + 4)}';
  }
  return n == 0 ? null : '$n 个像素不同，最大差 $max 级；第一处 $first';
}

/// 这段时间里建了、还没有释放的图（`ui.Image` 的每个句柄，clone 也算）
class _LiveImages {
  final _live = Set<ui.Image>.identity();
  final _prevCreate = ui.Image.onCreate, _prevDispose = ui.Image.onDispose;

  /// 这段时间里建过多少个句柄（确认回调确实在计数）
  int created = 0;

  _LiveImages() {
    ui.Image.onCreate = (image) {
      created++;
      _live.add(image);
    };
    ui.Image.onDispose = _live.remove;
  }

  int get count => _live.length;

  /// 还活着的句柄各是多大的图（按帧限量的标记读回的那一张是 1×1）
  String describe() => [for (final i in _live) '${i.width}×${i.height}'].join('、');

  /// 等到没有活着的句柄，最多 [ms] 毫秒。按帧限量的标记各拿着一张 1×1 的图去读回，读回是不等的：渲染返回（取消、
  /// 出错的那几条路尤其）时最后一两个标记的读回可能还没回来，真机上碰得到（手机上撞到过一次）。真的泄漏等多久都
  /// 不会归零
  Future<void> settle({int ms = 2000}) async {
    for (var i = 0; i < ms ~/ 5 && _live.isNotEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  void stop() {
    ui.Image.onCreate = _prevCreate;
    ui.Image.onDispose = _prevDispose;
  }
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image image;
  late CanonicalSource source;
  final docs = {
    ...sampleDocs(_w, _h),
    'hard': hardRetouch(),
    'hard+denoise': hardRetouch(denoise: 40),
    'hard+long': withLongClone(hardRetouch()),
  };

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(_w, _h, sensorNoise: 4);
    source = CanonicalSource(image, sourceOf(_w, _h));
    // 样例文档里带 refine 的那一份按打开的边缘感知来测（产品里关着）
    DocGraphBuilder.debugEdgeRefine = true;
  });

  setUp(() => Exporter.debugBlockEdge = 200);

  tearDown(() {
    Exporter.debugBlockEdge = null;
    GpuLimits.debugMaxTextureSize = null;
  });

  tearDownAll(() {
    image.dispose();
    DocGraphBuilder.debugEdgeRefine = false;
  });

  /// 整层一次渲染（整图入口）
  Future<(Uint8List, int, int)> whole(EditDocument doc, DocPurpose purpose, {int? lod, int? debugLod}) async {
    final r = await DocRenderExecutor(shaders).render(
      DocRenderRequest(document: doc, purpose: purpose, source: source, outputLod: lod, debugOutputLod: debugLod),
    );
    try {
      return (await _bytes(r.image), r.image.width, r.image.height);
    } finally {
      r.dispose();
    }
  }

  /// 逐块导出渲染，返回像素的一份拷贝（缓冲已释放）
  Future<(Uint8List, int, int)> blocks(EditDocument doc, {int? debugLod}) async {
    final r = await Exporter.renderPixels(shaders: shaders, document: doc, source: source, debugOutputLod: debugLod);
    try {
      expect(r.manifest.region, 'rects:${Exporter.debugLastBlocks}');
      return (Uint8List.fromList(r.pixels.bytes), r.pixels.width, r.pixels.height);
    } finally {
      r.pixels.dispose();
    }
  }

  group('① 逐块 ≡ 整图（逐位）', () {
    for (final name in docs.keys) {
      test('$name：LOD 0 / 1', () async {
        final doc = docs[name]!;
        for (final lod in [0, 1]) {
          Exporter.debugBlockEdge = lod == 0 ? 200 : 120;
          final (wb, ww, wh) = await whole(doc, DocPurpose.export, debugLod: lod);
          final (bb, bw, bh) = await blocks(doc, debugLod: lod);
          expect((bw, bh), (ww, wh));
          expect(Exporter.debugLastBlocks, greaterThan(3), reason: '没有分成多块');
          expect(_diff(wb, bb, ww), isNull, reason: '$name LOD $lod');
        }
      }, timeout: const Timeout(Duration(minutes: 2)));
    }

    test('块怎么分结果都相同（边长 130 / 333 / 整层一块）', () async {
      for (final name in ['everything', 'hard+denoise', 'sharpen']) {
        final doc = docs[name]!;
        Uint8List? ref;
        for (final edge in [130, 333, 4096]) {
          Exporter.debugBlockEdge = edge;
          final (b, w, _) = await blocks(doc);
          ref ??= b;
          expect(_diff(ref, b, w), isNull, reason: '$name 边长 $edge');
        }
        expect(Exporter.debugLastBlocks, 1);
      }
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('TileLayer.blocks：盖满整层、互不重叠、不超过边长、大小最多差 1', () {
      for (final (w, h, edge) in [(6024, 4016, 2048), (8256, 5504, 2048), (9504, 6336, 2048), (768, 512, 200), (5, 3, 2048), (2048, 2049, 2048)]) {
        final layer = TileLayer(TileSpace.output, 0, TileRect(0, 0, w, h));
        final bs = layer.blocks(edge);
        var area = 0;
        for (final b in bs) {
          expect(b.width, inInclusiveRange(1, edge));
          expect(b.height, inInclusiveRange(1, edge));
          expect(layer.bounds.contains(b), isTrue);
          area += b.area;
          for (final o in bs) {
            if (!identical(o, b)) expect(o.overlaps(b), isFalse);
          }
        }
        expect(area, w * h);
        expect(bs.length, ((w + edge - 1) ~/ edge) * ((h + edge - 1) ~/ edge));
        final widths = {for (final b in bs) b.width}, heights = {for (final b in bs) b.height};
        expect(widths.reduce(math.max) - widths.reduce(math.min), lessThanOrEqualTo(1));
        expect(heights.reduce(math.max) - heights.reduce(math.min), lessThanOrEqualTo(1));
      }
    });
  });

  group('② 导出 ≡ 预览（同一 LOD，逐位）', () {
    test('对整图预览（render，viewport）', () async {
      for (final name in docs.keys) {
        final doc = docs[name]!;
        for (final lod in [1, 2]) {
          Exporter.debugBlockEdge = 150 >> (lod - 1);
          final (vb, vw, vh) = await whole(doc, DocPurpose.viewport, lod: lod);
          final (eb, ew, eh) = await blocks(doc, debugLod: lod);
          expect((ew, eh), (vw, vh));
          expect(_diff(vb, eb, vw), isNull, reason: '$name LOD $lod');
        }
      }
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('对超清预览的 tile（renderTiles）', () async {
      TileLayer.debugTileEdge = 160;
      TileLayer.debugSingleTileMaxEdge = 256;
      addTearDown(() {
        TileLayer.debugTileEdge = null;
        TileLayer.debugSingleTileMaxEdge = null;
      });
      for (final name in ['everything', 'hard+denoise', 'locals', 'sharpen', 'grain']) {
        final doc = docs[name]!;
        final (eb, ew, _) = await blocks(doc, debugLod: 0);
        final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
        final tiles = <TileId, ui.Image>{};
        try {
          await DocRenderExecutor(shaders, cache: TileCache()).renderTiles(
            DocRenderRequest(document: doc, purpose: DocPurpose.viewport, source: source, outputLod: 0),
            layer.tiles,
            (id, img) => tiles[id] = img,
          );
          expect(tiles.length, greaterThan(3));
          for (final e in tiles.entries) {
            final r = layer.rectOf(e.key);
            final tb = await _bytes(e.value);
            final part = Uint8List(r.area * 4);
            for (var y = 0; y < r.height; y++) {
              part.setRange(y * r.width * 4, (y + 1) * r.width * 4, eb, ((r.top + y) * ew + r.left) * 4);
            }
            expect(_diff(part, tb, r.width), isNull, reason: '$name ${e.key}');
          }
        } finally {
          for (final img in tiles.values) {
            img.dispose();
          }
        }
      }
    }, timeout: const Timeout(Duration(minutes: 3)));
  });

  group('③ 分批不重复计算', () {
    test('修饰层：补丁、膜各算一次（与一批画完相同）；批与批之间从缓存取', () async {
      final doc = docs['hard']!;
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.export, 0);
      final req = DocRenderRequest(document: doc, purpose: DocPurpose.export, source: source);
      Future<DocRenderExecutor> run(List<List<TileRect>> batches) async {
        final ex = DocRenderExecutor(shaders);
        await ex.renderRegions(req, batches, (_, _) async {});
        return ex;
      }

      final one = await run([layer.blocks(200)]);
      final many = await run([for (final b in layer.blocks(200)) [b]]);
      expect(one.debugPatchesComputed, greaterThan(14));
      expect(many.debugPatchesComputed, one.debugPatchesComputed);
      expect(many.debugMembranesComputed, one.debugMembranesComputed);
      expect(many.debugPatchHits, greaterThan(0));
      // 不是跨次缓存的执行器：请求结束后补丁、膜都放掉了，再来一次要重算
      await many.renderRegions(req, [layer.blocks(200)], (_, _) async {});
      expect(many.debugPatchesComputed, 2 * one.debugPatchesComputed);
    });

    test('画笔覆盖率：每个画笔组件每批最多光栅化一次，不经过跨次缓存', () async {
      final doc = docs['locals']!; // 1 个画笔组件、3 笔
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.export, 0);
      final req = DocRenderRequest(document: doc, purpose: DocPurpose.export, source: source);
      final ex = DocRenderExecutor(shaders);
      final n = layer.blocks(200).length;

      var r0 = StrokeRasterizer.debugTotalRasterizations, d0 = StrokeRasterizer.debugTotalDraws;
      await ex.renderRegions(req, [for (final b in layer.blocks(200)) [b]], (_, _) async {});
      final perBlock = StrokeRasterizer.debugTotalRasterizations - r0;
      final perBlockDraws = StrokeRasterizer.debugTotalDraws - d0;
      expect(perBlock, inInclusiveRange(1, n));
      expect(perBlockDraws, lessThanOrEqualTo(3 * n));
      expect(ex.cache, isNull, reason: '导出的执行器没有跨次缓存：覆盖率不留');

      // 一行的块放在一批里：这一行合用一块覆盖率
      final rows = <int, List<TileRect>>{};
      for (final b in layer.blocks(200)) {
        rows.putIfAbsent(b.top, () => []).add(b);
      }
      r0 = StrokeRasterizer.debugTotalRasterizations;
      await ex.renderRegions(req, rows.values, (_, _) async {});
      expect(StrokeRasterizer.debugTotalRasterizations - r0, inInclusiveRange(1, rows.length));
    });

    test('裁得很小、只有一块：只上传裁出来的那一片', () async {
      final pixels = SourcePixels.copyOf(await _bytes(image), _w, _h);
      Future<Uint8List> export(int edge) async {
        Exporter.debugBlockEdge = edge;
        final r = await Exporter.renderPixels(
          shaders: shaders,
          document: EditDocument(
            source: sourceOf(_w, _h),
            geometry: const DocumentGeometry(crop: CropBox(x: 0.1, y: 0.2, width: 0.3, height: 0.3)),
          ),
          source: CanonicalSource.fromPixels(pixels, sourceOf(_w, _h)),
        );
        final out = Uint8List.fromList(r.pixels.bytes);
        r.pixels.dispose();
        return out;
      }

      final want = await export(100);
      expect(Exporter.debugLastBlocks, greaterThan(1));
      final before = SourcePixels.debugUploadedPixels;
      final got = await export(400);
      expect(Exporter.debugLastBlocks, 1);
      expect(SourcePixels.debugUploadedPixels - before, lessThan(_w * _h));
      expect(_diff(got, want, (_w * 0.3).round()), isNull);
      pixels.release();
    });
  });

  group('④ 取消、失败时释放所有中间资源', () {
    test('渲染到一半取消：ExportCancelledException，缓冲和图都已释放', () async {
      final doc = docs['everything']!;
      // 先完整跑一次：进程里只建一次的东西（占位图等）不算在后面的计数里
      (await Exporter.renderPixels(shaders: shaders, document: doc, source: source)).pixels.dispose();
      final buffers = ExportPixels.debugLiveCount;
      final live = _LiveImages();
      addTearDown(live.stop);
      var done = 0;
      await expectLater(
        Exporter.renderPixels(
          shaders: shaders,
          document: doc,
          source: source,
          isCancelled: () => done >= 3,
          onBlock: (d, _) => done = d,
        ),
        throwsA(isA<ExportCancelledException>()),
      );
      expect(done, 3);
      expect(ExportPixels.debugLiveCount, buffers);
      expect(live.created, greaterThan(20), reason: '图的创建回调没有在计数');
      final early = live.count == 0 ? null : live.describe();
      await live.settle();
      // ignore: avoid_print
      if (early != null) print('取消的那一刻还有没回来的读回：$early');
      expect(live.count, 0, reason: '取消之后还有没释放的图');
    });

    test('某一块失败：异常原样抛出（strict），缓冲和图都已释放', () async {
      for (final name in ['everything', 'hard+denoise']) {
        final doc = docs[name]!;
        (await Exporter.renderPixels(shaders: shaders, document: doc, source: source)).pixels.dispose();
        final buffers = ExportPixels.debugLiveCount;
        final live = _LiveImages();
        try {
          await expectLater(
            Exporter.renderPixels(
              shaders: shaders,
              document: doc,
              source: source,
              // 第 2 块画完之后，任何渲染目标都超过「最大纹理边长」
              onBlock: (d, _) {
                if (d == 2) GpuLimits.debugMaxTextureSize = 4;
              },
            ),
            throwsA(isA<TextureTooLarge>()),
            reason: name,
          );
          expect(ExportPixels.debugLiveCount, buffers, reason: name);
          await live.settle();
          expect(live.count, 0, reason: '$name：失败之后还有没释放的图');
        } finally {
          live.stop();
          GpuLimits.debugMaxTextureSize = null;
        }
      }
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('成功的导出也不留下图（除了交给调用方的缓冲）', () async {
      final doc = docs['hard+denoise']!;
      (await Exporter.renderPixels(shaders: shaders, document: doc, source: source)).pixels.dispose();
      final buffers = ExportPixels.debugLiveCount;
      final live = _LiveImages();
      addTearDown(live.stop);
      final r = await Exporter.renderPixels(shaders: shaders, document: doc, source: source);
      expect(live.created, greaterThan(50));
      await live.settle();
      expect(live.count, 0);
      expect(ExportPixels.debugLiveCount, buffers + 1);
      r.pixels.dispose();
      expect(ExportPixels.debugLiveCount, buffers);
    });
  });

  group('⑤ 输出超过最大纹理边长', () {
    test('整图渲染失败，逐块导出成功，结果与不设上限时相同', () async {
      for (final name in ['everything', 'locals', 'sharpen', 'denoise', 'retouch']) {
        final doc = docs[name]!;
        Exporter.debugBlockEdge = 4096;
        final (ref, rw, rh) = await blocks(doc);
        // 上限 400：768×512 的输出层放不进一张纹理；块的边长按上限的一半取
        Exporter.debugBlockEdge = null;
        GpuLimits.debugMaxTextureSize = 400;
        await expectLater(whole(doc, DocPurpose.export), throwsA(isA<TextureTooLarge>()), reason: name);
        final (b, w, h) = await blocks(doc);
        GpuLimits.debugMaxTextureSize = null;
        expect(math.max(rw, rh), greaterThan(400));
        expect((w, h), (rw, rh));
        expect(Exporter.debugLastBlocks, greaterThan(3));
        expect(_diff(ref, b, w), isNull, reason: name);
      }
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('探测到的上限决定块的边长（不超过上限的一半，也不超过 kExportBlockEdge）', () async {
      final doc = docs['neutral']!;
      Exporter.debugBlockEdge = null;
      GpuLimits.debugMaxTextureSize = 600;
      (await Exporter.renderPixels(shaders: shaders, document: doc, source: source)).pixels.dispose();
      expect(Exporter.debugLastBlocks, 3 * 2); // 边长 300：768×512 → 3×2
      GpuLimits.debugMaxTextureSize = 16384;
      (await Exporter.renderPixels(shaders: shaders, document: doc, source: source)).pixels.dispose();
      expect(Exporter.debugLastBlocks, 1); // 边长 2048
    });
  });

  group('⑥ Exporter.exportDocument', () {
    late Directory tmp;
    late String input;
    const iw = 600, ih = 400;
    const doc = EditDocument(
      source: SourceInfo(iw, ih),
      develop: DevelopParams(exposure: 0.3, contrast: 20, sharpenAmount: 50, sharpenRadius: 1.2),
      geometry: DocumentGeometry(orient: OrientGeometry(straighten: 2)),
    );

    setUpAll(() async {
      tmp = Directory.systemTemp.createTempSync('e4pix_export_blocks_');
      input = p.join(tmp.path, 'in.png');
      final src = await photoLikeSource(iw, ih, sensorNoise: 3);
      final png = await src.toByteData(format: ui.ImageByteFormat.png);
      File(input).writeAsBytesSync(png!.buffer.asUint8List());
      src.dispose();
    });

    tearDownAll(() => tmp.deleteSync(recursive: true));

    /// 与导出同样解码出来的源图上的整图渲染
    Future<(Uint8List, int, int)> reference() async {
      final (src, _) = await ImageLoader.decodeFull(input);
      try {
        final r = await DocRenderExecutor(shaders).render(
          DocRenderRequest(
            document: doc,
            purpose: DocPurpose.export,
            source: CanonicalSource(src, doc.source),
          ),
        );
        try {
          return (await _bytes(r.image), r.image.width, r.image.height);
        } finally {
          r.dispose();
        }
      } finally {
        src.dispose();
      }
    }

    Future<File> export(
      String name,
      ExportFormat format, {
      CancelCheck? isCancelled,
      ExportProgress? onProgress,
      void Function(DocManifest)? onManifest,
    }) => Exporter.exportDocument(
      inputPath: input,
      outputDir: tmp.path,
      filenameTemplate: name,
      seq: 0,
      format: format,
      shaders: shaders,
      document: doc,
      writeExif: false,
      isCancelled: isCancelled,
      onProgress: onProgress,
      onManifest: onManifest,
    );

    test('PNG：解码出来与整图渲染逐位相同；清单写明按块、带编码阶段；进度不回退', () async {
      Exporter.debugBlockEdge = 150;
      final (ref, rw, rh) = await reference();
      DocManifest? manifest;
      final progress = <double>[];
      final f = await export('png_out', ExportFormat.png, onManifest: (m) => manifest = m, onProgress: (v, _) => progress.add(v));
      final codec = await ui.instantiateImageCodec(f.readAsBytesSync());
      final out = (await codec.getNextFrame()).image;
      addTearDown(out.dispose);
      expect((out.width, out.height), (rw, rh));
      expect(_diff(ref, await _bytes(out), rw), isNull);
      expect(manifest!.region, startsWith('rects:'));
      expect(Exporter.debugLastBlocks, greaterThan(3));
      expect(manifest!.outputStages, ['encode:png']);
      expect(manifest!.sameGraphAs(DocRenderExecutor.plan(doc, DocPurpose.viewport)), isTrue);
      for (var i = 1; i < progress.length; i++) {
        expect(progress[i], greaterThanOrEqualTo(progress[i - 1]));
      }
      expect(progress.last, 1.0);
    });

    test('JPEG：与原来的编码方式（整幅 RGBA 交给 image 包）逐字节相同', () async {
      Exporter.debugBlockEdge = 150;
      final (ref, rw, rh) = await reference();
      final f = await export('jpg_out', ExportFormat.jpeg);
      final legacy = img_pkg.encodeJpg(
        img_pkg.Image.fromBytes(width: rw, height: rh, bytes: ref.buffer, order: img_pkg.ChannelOrder.rgba),
        quality: 95,
      );
      expect(f.readAsBytesSync(), legacy);
    });

    test('渲染中取消：不写文件，缓冲已释放；之后再导出照常', () async {
      Exporter.debugBlockEdge = 150;
      final buffers = ExportPixels.debugLiveCount;
      var cancel = false;
      await expectLater(
        export(
          'cancelled',
          ExportFormat.png,
          isCancelled: () => cancel,
          // 渲染阶段的进度走到一半时取消
          onProgress: (v, _) {
            if (v > 0.6 && v < 0.8) cancel = true;
          },
        ),
        throwsA(isA<ExportCancelledException>()),
      );
      expect(File(p.join(tmp.path, 'cancelled.png')).existsSync(), isFalse);
      expect(ExportPixels.debugLiveCount, buffers);
      expect((await export('after_cancel', ExportFormat.png)).existsSync(), isTrue);
      expect(ExportPixels.debugLiveCount, buffers);
    });

    test('某一块失败：整个导出失败，不写出拼了一半的图', () async {
      Exporter.debugBlockEdge = 150;
      final buffers = ExportPixels.debugLiveCount;
      await expectLater(
        export(
          'failed',
          ExportFormat.png,
          onProgress: (v, _) {
            if (v > 0.6 && v < 0.8) GpuLimits.debugMaxTextureSize = 4;
          },
        ),
        throwsA(isA<TextureTooLarge>()),
      );
      GpuLimits.debugMaxTextureSize = null;
      expect(File(p.join(tmp.path, 'failed.png')).existsSync(), isFalse);
      expect(ExportPixels.debugLiveCount, buffers);
    });

    test('输出超过最大纹理边长也能导出（PNG / JPEG）', () async {
      Exporter.debugBlockEdge = 4096;
      final (ref, rw, rh) = await reference();
      Exporter.debugBlockEdge = null;
      // 源图解出来之后才调小：照片自己比上限大时，解码就把它缩小了
      Future<File> limited(ExportFormat format) async {
        final file = await export(
          'small_limit',
          format,
          onProgress: (v, _) {
            if (v > 0.05) GpuLimits.debugMaxTextureSize = 300;
          },
        );
        GpuLimits.debugMaxTextureSize = null;
        return file;
      }

      final f = await limited(ExportFormat.png);
      expect(Exporter.debugLastBlocks, greaterThan(3));
      final j = await limited(ExportFormat.jpeg);
      expect(math.max(rw, rh), greaterThan(300));
      final codec = await ui.instantiateImageCodec(f.readAsBytesSync());
      final out = (await codec.getNextFrame()).image;
      addTearDown(out.dispose);
      expect((out.width, out.height), (rw, rh));
      expect(_diff(ref, await _bytes(out), rw), isNull);
      final decoded = img_pkg.decodeJpg(j.readAsBytesSync())!;
      expect((decoded.width, decoded.height), (rw, rh));
    });
  });

  test('渲染之后没有残留的 pass 计数异常：逐块的 pass 数 = 块数 × 每块的 pass 数', () async {
    // sharpen：每块 warp + 模糊 + 锐化 = 3 个 pass（调色的参数全是中性的，这个 pass 不跑：
    // DocDevelopNode.isNeutral，阶段 6 子步骤 i）；另存不算 pass
    final doc = docs['sharpen']!;
    Exporter.debugBlockEdge = 200;
    final before = debugPassCount;
    (await Exporter.renderPixels(shaders: shaders, document: doc, source: source)).pixels.dispose();
    expect(debugPassCount - before, Exporter.debugLastBlocks * 3);
  });
}
