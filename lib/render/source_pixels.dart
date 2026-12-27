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

/// Pixels of the full-size source outside the Dart heap: 8-bit sRGB RGBA, row by row, with alpha
/// always 255.
///
/// Not a `ui.Image`, because the full-size source would be the largest item in GPU memory and one
/// edge can exceed the texture size limit. Renders upload only the blocks they need ([upload]). RAW
/// decoding writes directly into this memory, and isolates for export or a second decode receive
/// only its address.
///
/// Reference counted. The creator holds one reference, and each running render calls [retain] and
/// [release], so that replacing the source frees the old pixels only after the renders that use
/// them. A finalizer covers forgotten releases.
final class SourcePixels implements Finalizable {
  final int width;
  final int height;

  /// Whether these are wide pixels ([isWide]): each takes two texels side by side, so rows have
  /// twice the bytes. [width] still counts pixels.
  final bool wide;

  /// For wide pixels: the level whose long edge is within `kPreviewMaxEdge`, also a wide image.
  /// Owned by this object and released with it.
  ui.Image? level;
  final Pointer<Uint8> _ptr;
  final Pointer<NativeFinalizerFunction> _free;
  int _refs = 1;
  bool _freed = false;

  static final _finalizers = <int, NativeFinalizer>{};

  /// For tests: number of instances not yet freed.
  @visibleForTesting
  static int debugLiveCount = 0;

  /// For tests: total number of pixels uploaded to textures. Tiled renders should not upload the
  /// whole source.
  @visibleForTesting
  static int debugUploadedPixels = 0;

  SourcePixels._(this._ptr, this.width, this.height, this._free, this.wide) {
    final f = _finalizers[_free.address] ??= NativeFinalizer(_free);
    f.attach(this, _ptr.cast(), detach: this, externalSize: lengthInBytes);
    debugLiveCount++;
  }

  /// Takes ownership of memory at [address] of `width·height·4` bytes, twice that with [wide].
  /// [free] must belong to the library that allocated it.
  factory SourcePixels.adopt(
    int address,
    int width,
    int height, {
    required Pointer<NativeFinalizerFunction> free,
    bool wide = false,
  }) {
    if (width <= 0 || height <= 0 || address == 0) throw ArgumentError('invalid source pixels: $width×$height @ $address');
    return SourcePixels._(Pointer<Uint8>.fromAddress(address), width, height, free, wide);
  }

  /// Copies [rgba] of size [width]×[height] into newly allocated memory. For tests and ordinary
  /// images.
  factory SourcePixels.copyOf(Uint8List rgba, int width, int height, {bool wide = false}) {
    if (rgba.length != width * height * (wide ? 8 : 4)) {
      throw ArgumentError('${rgba.length} bytes do not match $width×$height');
    }
    final ptr = malloc<Uint8>(rgba.length);
    if (ptr == nullptr) throw const OutOfMemoryError();
    ptr.asTypedList(rgba.length).setAll(0, rgba);
    return SourcePixels._(ptr, width, height, malloc.nativeFree, wide);
  }

  static final _attached = Expando<SourcePixels>('sourcePixels');

  /// Attaches full-size pixels to a reduced [image], a level of their pyramid. Code that builds a
  /// `CanonicalSource` from the image can then use them for finer levels.
  ///
  /// Null [pixels] detaches. Does not add a reference: the creator still releases them, and [of]
  /// returns null afterwards.
  static void attach(ui.Image image, SourcePixels? pixels) => _attached[image] = pixels;

  /// Returns the pixels attached to [image], unless they are freed.
  static SourcePixels? of(ui.Image image) {
    final p = _attached[image];
    return p == null || p._freed ? null : p;
  }

  /// Address of the memory. Can be sent to another isolate for reading while the holder keeps a
  /// reference.
  int get address => _ptr.address;

  int get lengthInBytes => width * height * _pixelBytes;

  int get _pixelBytes => wide ? 8 : 4;

  bool get isFreed => _freed;

  /// The pixels as a direct view of the native memory. Do not use after the release.
  Uint8List get bytes {
    if (_freed) throw StateError('SourcePixels has been released');
    return _ptr.asTypedList(lengthInBytes);
  }

  /// Adds a user, such as a render, which must call [release] when done.
  void retain() {
    if (_freed) throw StateError('SourcePixels has been released');
    _refs++;
  }

  /// Removes a user. The last one frees the memory.
  void release() {
    if (_freed) return;
    if (--_refs > 0) return;
    _freed = true;
    _finalizers[_free.address]!.detach(this);
    _free.cast<NativeFunction<Void Function(Pointer<Void>)>>().asFunction<void Function(Pointer<Void>)>()(_ptr.cast());
    level?.dispose();
    debugLiveCount--;
  }

  /// Bytes that [upload] copies before it yields the UI thread.
  static const int kUploadSliceBytes = 8 << 20;

  /// Uploads the pixel rectangle [rect] of the source as an image, a wide one for [wide] pixels.
  /// The caller disposes it. Throws [TextureTooLarge] above the texture size limit.
  Future<ui.Image> upload(TileRect rect) async {
    if (rect.isEmpty || rect.left < 0 || rect.top < 0 || rect.right > width || rect.bottom > height) {
      throw ArgumentError('$rect is outside $width×$height');
    }
    final rowBytes = rect.width * _pixelBytes;
    final texels = rowBytes ~/ 4;
    await GpuLimits.ensureFits(texels, rect.height);
    debugUploadedPixels += rect.width * rect.height;
    final trace = debugPassTrace;
    final t0 = trace == null ? 0 : Timeline.now;
    // The engine copies these bytes when it creates the image. Copy whole rows, and yield the UI
    // thread between slices of large blocks: a document with many retouch strokes uploads tens of
    // megabytes at once, during which no frame could start.
    final block = Uint8List(rowBytes * rect.height);
    final rowsPerSlice = math.max(1, kUploadSliceBytes ~/ rowBytes);
    for (var y0 = 0; y0 < rect.height; y0 += rowsPerSlice) {
      if (y0 > 0) {
        await Future<void>.delayed(Duration.zero);
        if (_freed) throw StateError('SourcePixels was released during an upload');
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
    // Pacing: uploads take part of the GPU queue too.
    GpuPacer.submitted(image, GpuPacer.uploadCost(texels, rect.height));
    return image;
  }
}
