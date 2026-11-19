import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import '../tiles/tile_id.dart';

/// 导出阶段的一整幅图：8 位 RGBA（行优先，预乘 alpha），放在 Dart 堆外（阶段 6 子步骤 f）。
///
/// 为什么不是 `ui.Image`：整幅输出可以超过 GPU 的最大纹理边长（超分、水印边框，或者最大纹理较小的设备），
/// 而且一张 61MP 的纹理在 Android 上实际占约 0.5 GB（S3）。导出逐块渲染，每一块读回后拷进这里，显存里
/// 只有一块的中间结果。
///
/// 为什么在堆外：编码在后台 isolate 里做，Dart 的 typed data 发给 isolate 要整份拷贝（61MP 是 244 MB）；
/// 堆外内存只传地址（[address]），isolate 里用 [ExportPixels.view] 直接读。持有者负责 [dispose]，
/// isolate 用完之前不能释放；忘了释放时由 finalizer 兜底
final class ExportPixels implements Finalizable {
  final int width;
  final int height;
  final Pointer<Uint8> _ptr;
  final bool _owned;
  bool _disposed = false;

  static final _finalizer = NativeFinalizer(malloc.nativeFree);

  /// 分配了、还没有 [dispose] 的缓冲个数（测试用：导出取消、失败之后应当回到原来的值）
  @visibleForTesting
  static int debugLiveCount = 0;

  ExportPixels._(this.width, this.height, this._ptr, this._owned);

  /// 分配 [width]×[height]（内容未初始化：调用方要写满）
  factory ExportPixels.allocate(int width, int height) {
    if (width <= 0 || height <= 0) throw ArgumentError('尺寸无效：$width×$height');
    final bytes = width * height * 4;
    final ptr = malloc<Uint8>(bytes);
    if (ptr == nullptr) throw const OutOfMemoryError();
    final px = ExportPixels._(width, height, ptr, true);
    _finalizer.attach(px, ptr.cast(), detach: px, externalSize: bytes);
    debugLiveCount++;
    return px;
  }

  /// 把 [rgba]（[width]×[height]）拷进一块新分配的缓冲
  factory ExportPixels.copyOf(Uint8List rgba, int width, int height) {
    if (rgba.length != width * height * 4) {
      throw ArgumentError('像素数 ${rgba.length} 与 $width×$height 不符');
    }
    return ExportPixels.allocate(width, height)..bytes.setAll(0, rgba);
  }

  /// 另一个 isolate 分配的缓冲（[address]），只读写、不负责释放。持有者要保证这期间不释放它
  factory ExportPixels.view(int address, int width, int height) =>
      ExportPixels._(width, height, Pointer<Uint8>.fromAddress(address), false);

  /// 缓冲的地址：可以发给另一个 isolate（[ExportPixels.view]）
  int get address => _ptr.address;

  int get lengthInBytes => width * height * 4;

  /// 像素（直接指向堆外内存，不拷贝）。[dispose] 之后不能再用
  Uint8List get bytes {
    if (_disposed) throw StateError('ExportPixels 已释放');
    return _ptr.asTypedList(lengthInBytes);
  }

  /// 把图里 [rect] 那一块（[rgba]，[rect] 那么大，行优先）写进来
  void writeRect(TileRect rect, Uint8List rgba) {
    if (rect.left < 0 || rect.top < 0 || rect.right > width || rect.bottom > height) {
      throw ArgumentError('$rect 不在 $width×$height 之内');
    }
    final rowBytes = rect.width * 4;
    if (rgba.length != rowBytes * rect.height) {
      throw ArgumentError('像素数 ${rgba.length} 与 $rect 不符');
    }
    final dst = bytes;
    for (var y = 0; y < rect.height; y++) {
      final d = ((rect.top + y) * width + rect.left) * 4;
      dst.setRange(d, d + rowBytes, rgba, y * rowBytes);
    }
  }

  /// 图里 [rect] 那一块的一份拷贝（行优先）
  Uint8List readRect(TileRect rect) {
    if (rect.left < 0 || rect.top < 0 || rect.right > width || rect.bottom > height) {
      throw ArgumentError('$rect 不在 $width×$height 之内');
    }
    final rowBytes = rect.width * 4;
    final out = Uint8List(rowBytes * rect.height);
    final src = bytes;
    for (var y = 0; y < rect.height; y++) {
      final s = ((rect.top + y) * width + rect.left) * 4;
      out.setRange(y * rowBytes, (y + 1) * rowBytes, src, s);
    }
    return out;
  }

  bool get isDisposed => _disposed;

  /// 释放缓冲（可以重复调用）。[ExportPixels.view] 得到的不释放内存
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    if (_owned) {
      _finalizer.detach(this);
      malloc.free(_ptr);
      debugLiveCount--;
    }
  }
}
