import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import '../tiles/tile_id.dart';

/// A whole exported image: 8-bit RGBA, row-major, premultiplied, outside the Dart heap.
///
/// It is not a `ui.Image` because the output may exceed the maximum texture size, and it is
/// off-heap because encoding runs in another isolate, which gets only the [address] instead of a
/// copy.
///
/// The holder must call [dispose], but not before an isolate that uses the buffer through
/// [ExportPixels.view] has finished. A finalizer is a safety net.
final class ExportPixels implements Finalizable {
  final int width;
  final int height;
  final Pointer<Uint8> _ptr;
  final bool _owned;
  bool _disposed = false;

  static final _finalizer = NativeFinalizer(malloc.nativeFree);

  /// Number of buffers allocated and not yet disposed.
  @visibleForTesting
  static int debugLiveCount = 0;

  ExportPixels._(this.width, this.height, this._ptr, this._owned);

  /// Allocates an uninitialized [width]×[height] buffer. The caller must fill it.
  factory ExportPixels.allocate(int width, int height) {
    if (width <= 0 || height <= 0) throw ArgumentError('invalid size: $width×$height');
    final bytes = width * height * 4;
    final ptr = malloc<Uint8>(bytes);
    if (ptr == nullptr) throw const OutOfMemoryError();
    final px = ExportPixels._(width, height, ptr, true);
    _finalizer.attach(px, ptr.cast(), detach: px, externalSize: bytes);
    debugLiveCount++;
    return px;
  }

  /// Copies [rgba], [width]×[height] pixels, into a new buffer.
  factory ExportPixels.copyOf(Uint8List rgba, int width, int height) {
    if (rgba.length != width * height * 4) {
      throw ArgumentError('${rgba.length} bytes do not match $width×$height');
    }
    return ExportPixels.allocate(width, height)..bytes.setAll(0, rgba);
  }

  /// Wraps a buffer that another isolate allocated, without owning it. The holder must keep it
  /// alive.
  factory ExportPixels.view(int address, int width, int height) =>
      ExportPixels._(width, height, Pointer<Uint8>.fromAddress(address), false);

  /// Address of the buffer, to pass to another isolate for [ExportPixels.view].
  int get address => _ptr.address;

  int get lengthInBytes => width * height * 4;

  /// The pixels in native memory, not copied. Must not be used after [dispose].
  Uint8List get bytes {
    if (_disposed) throw StateError('ExportPixels is disposed');
    return _ptr.asTypedList(lengthInBytes);
  }

  /// Writes [rgba] to [rect]. It must have the size of [rect], row-major.
  void writeRect(TileRect rect, Uint8List rgba) {
    if (rect.left < 0 || rect.top < 0 || rect.right > width || rect.bottom > height) {
      throw ArgumentError('$rect is outside $width×$height');
    }
    final rowBytes = rect.width * 4;
    if (rgba.length != rowBytes * rect.height) {
      throw ArgumentError('${rgba.length} bytes do not match $rect');
    }
    final dst = bytes;
    for (var y = 0; y < rect.height; y++) {
      final d = ((rect.top + y) * width + rect.left) * 4;
      dst.setRange(d, d + rowBytes, rgba, y * rowBytes);
    }
  }

  /// Returns a row-major copy of the pixels in [rect].
  Uint8List readRect(TileRect rect) {
    if (rect.left < 0 || rect.top < 0 || rect.right > width || rect.bottom > height) {
      throw ArgumentError('$rect is outside $width×$height');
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

  /// Frees the buffer, unless it is a view. May be called more than once.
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
