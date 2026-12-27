import 'dart:async';
import 'dart:developer' show Timeline;
import 'dart:ffi';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import 'gpu_limits.dart';
import 'graph/gpu_pacer.dart';
import 'graph/intermediate_format.dart' show debugPassTrace;
import 'tiles/tile_id.dart';

/// 全尺寸源图的像素：8 位 sRGB 的 RGBA（行优先，alpha 恒为 255），放在 Dart 堆外（阶段 6 子步骤 g「源图分块」）。
///
/// 为什么不是一张 `ui.Image`：全尺寸的源图是显存里最大的一块（6100 万像素 244 MB），而且某一边可以超过
/// GPU 的最大纹理边长。像素留在内存里，渲染要哪一块就把那一块上传成纹理（[upload]），整层的纹理不再存在。
/// RAW 解码的结果直接是这块内存（原生侧分配，地址传回来，不经过 Dart 堆）；导出、后台再解码一次（PPG → AHD）
/// 的 isolate 也只传地址。
///
/// 所有权：引用计数。创建者持有一份；正在进行的渲染各自 [retain]、结束时 [release]——换源图（PPG → AHD）时
/// 旧的像素要等用着它的渲染结束才释放。忘了释放时由 finalizer 兜底
final class SourcePixels implements Finalizable {
  final int width;
  final int height;

  /// 是宽图（[isWide]）：一个像素占左右两个纹素，每行的字节数是两倍；[width] 仍是像素数
  final bool wide;

  /// 宽图：长边不超过 `kPreviewMaxEdge` 的那一层，也是宽图。归这块像素，一起释放
  ui.Image? level;
  final Pointer<Uint8> _ptr;
  final Pointer<NativeFinalizerFunction> _free;
  int _refs = 1;
  bool _freed = false;

  static final _finalizers = <int, NativeFinalizer>{};

  /// 还没有释放的个数（测试用）
  @visibleForTesting
  static int debugLiveCount = 0;

  /// 累计上传成纹理的像素数（测试用：按 tile 渲染不应把整幅传上去）
  @visibleForTesting
  static int debugUploadedPixels = 0;

  SourcePixels._(this._ptr, this.width, this.height, this._free, this.wide) {
    final f = _finalizers[_free.address] ??= NativeFinalizer(_free);
    f.attach(this, _ptr.cast(), detach: this, externalSize: lengthInBytes);
    debugLiveCount++;
  }

  /// 接管一块已经分配好的内存（[address] 起 `width·height·4` 字节，[wide] 时两倍），用 [free] 释放（分配它的那个库的
  /// 释放函数：原生解码的结果要用原生库自己的 `free`）
  factory SourcePixels.adopt(
    int address,
    int width,
    int height, {
    required Pointer<NativeFinalizerFunction> free,
    bool wide = false,
  }) {
    if (width <= 0 || height <= 0 || address == 0) throw ArgumentError('无效的源图像素：$width×$height @ $address');
    return SourcePixels._(Pointer<Uint8>.fromAddress(address), width, height, free, wide);
  }

  /// 把 [rgba]（[width]×[height]）拷进一块新分配的内存（测试、标准图）
  factory SourcePixels.copyOf(Uint8List rgba, int width, int height, {bool wide = false}) {
    if (rgba.length != width * height * (wide ? 8 : 4)) {
      throw ArgumentError('像素数 ${rgba.length} 与 $width×$height 不符');
    }
    final ptr = malloc<Uint8>(rgba.length);
    if (ptr == nullptr) throw const OutOfMemoryError();
    ptr.asTypedList(rgba.length).setAll(0, rgba);
    return SourcePixels._(ptr, width, height, malloc.nativeFree, wide);
  }

  static final _attached = Expando<SourcePixels>('sourcePixels');

  /// 把全尺寸的像素挂在它的一张缩小图 [image]（金字塔的一层）上：拿这张图建 `CanonicalSource` 的地方
  /// （预览、直方图、蒙版显示、缩略图……）不用改，就能在需要更细的层级时用到全尺寸的像素。
  /// [pixels] 为 null = 摘掉。挂上不增加引用计数：谁创建谁释放，释放之后 [of] 给 null
  static void attach(ui.Image image, SourcePixels? pixels) => _attached[image] = pixels;

  /// 挂在 [image] 上、还没有释放的全尺寸像素
  static SourcePixels? of(ui.Image image) {
    final p = _attached[image];
    return p == null || p._freed ? null : p;
  }

  /// 内存的地址：可以发给另一个 isolate 只读（持有者保证这期间不释放）
  int get address => _ptr.address;

  int get lengthInBytes => width * height * _pixelBytes;

  int get _pixelBytes => wide ? 8 : 4;

  bool get isFreed => _freed;

  /// 像素（直接指向堆外内存，不拷贝）。释放之后不能再用
  Uint8List get bytes {
    if (_freed) throw StateError('SourcePixels 已释放');
    return _ptr.asTypedList(lengthInBytes);
  }

  /// 多一个使用者（一次渲染）；用完 [release]
  void retain() {
    if (_freed) throw StateError('SourcePixels 已释放');
    _refs++;
  }

  /// 少一个使用者；最后一个放手时释放内存
  void release() {
    if (_freed) return;
    if (--_refs > 0) return;
    _freed = true;
    _finalizers[_free.address]!.detach(this);
    _free.cast<NativeFunction<Void Function(Pointer<Void>)>>().asFunction<void Function(Pointer<Void>)>()(_ptr.cast());
    level?.dispose();
    debugLiveCount--;
  }

  /// [upload] 一次拷这么多字节就让出一次界面线程
  static const int kUploadSliceBytes = 8 << 20;

  /// 把 [rect]（源图的像素矩形）那一块上传成一张图（调用方释放；[wide] 时是宽图）。超过最大纹理边长时抛 [TextureTooLarge]
  Future<ui.Image> upload(TileRect rect) async {
    if (rect.isEmpty || rect.left < 0 || rect.top < 0 || rect.right > width || rect.bottom > height) {
      throw ArgumentError('$rect 不在 $width×$height 之内');
    }
    final rowBytes = rect.width * _pixelBytes;
    final texels = rowBytes ~/ 4;
    await GpuLimits.ensureFits(texels, rect.height);
    debugUploadedPixels += rect.width * rect.height;
    final trace = debugPassTrace;
    final t0 = trace == null ? 0 : Timeline.now;
    // 引擎建图时会把这份像素拷走；整行整行地拷（一块 2048² 是 16 MB）。大块分几次拷，中间让出界面线程：
    // 修饰笔画多的文档一次要上传 1500–2000 万像素（60–80 MB），一口气拷完界面线程要卡 100–200 ms
    // （帧的 build / raster 时间里看不出来，但这期间一帧也开始不了）
    final block = Uint8List(rowBytes * rect.height);
    final rowsPerSlice = math.max(1, kUploadSliceBytes ~/ rowBytes);
    for (var y0 = 0; y0 < rect.height; y0 += rowsPerSlice) {
      if (y0 > 0) {
        await Future<void>.delayed(Duration.zero);
        if (_freed) throw StateError('SourcePixels 在上传途中被释放了');
      }
      final src = bytes;
      final y1 = math.min(rect.height, y0 + rowsPerSlice);
      for (var y = y0; y < y1; y++) {
        final s = ((rect.top + y) * width + rect.left) * _pixelBytes;
        block.setRange(y * rowBytes, (y + 1) * rowBytes, src, s);
      }
    }
    final done = Completer<ui.Image>();
    ui.decodeImageFromPixels(block, texels, rect.height, ui.PixelFormat.rgba8888, done.complete);
    final image = checkDecodedSize(await done.future, texels, rect.height);
    trace?.call('upload', t0, Timeline.now, texels, rect.height);
    // 按帧限量：上传也占一点 GPU 的队列
    GpuPacer.submitted(image, GpuPacer.uploadCost(texels, rect.height));
    return image;
  }
}
