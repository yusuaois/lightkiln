import 'dart:async';
import 'dart:collection';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';

import '../../native/raw_bridge.dart';
import '../../render/source_pixels.dart';

/// Result of a full-size decode: 8-bit sRGB pixels in native memory, which the caller must
/// `release`, and the metadata.
typedef RawFullDecoded = ({SourcePixels pixels, RawMetadata metadata});

/// The slot for full-size decodes: on Android only one runs in the whole process at a time.
///
/// A full-size decode peaks at 16 bytes per pixel (about 1 GB for 61 megapixels). Opening a photo,
/// getting its pixels back, switching to AHD and exporting all come here through
/// [RawFullDecoder.decode].
/// - First come, first served. A request waits until the previous decode has returned on the native
///   side: finished, or cancelled with its memory freed.
/// - An idle decode ([idle]: pixels of a RAW taken from the decode cache, not needed yet) gives
///   way. It does not start while others decode or wait (the caller checks [busy] first), and an
///   export (`preemptsIdle`) cancels it through `onPreempt`. It then ends with
///   [RawDecodeCancelled], and the caller waits for idle time again.
/// - A decode the user needs (opening a photo, zooming in) neither gives way nor preempts.
///
/// On desktop there is no limit ([enabled] is false).
class RawDecodeSlot {
  RawDecodeSlot._();
  static final instance = RawDecodeSlot._();

  /// Limited on Android only. Uses `Platform.isAndroid`, because `defaultTargetPlatform` is android
  /// under flutter_test. Tests may change it.
  static bool enabled = Platform.isAndroid;

  _Waiter? _holder;
  final _queue = Queue<_Waiter>();

  /// Whether anyone is decoding or waiting, when [enabled]. An idle decode does not start then.
  bool get busy => enabled && (_holder != null || _queue.isNotEmpty);

  /// Runs [body] while holding the slot.
  ///
  /// [idle] tells whether this is an idle decode at the moment; it can change, for example when the
  /// user zooms in. [onPreempt] is called on an idle one when a request with [preemptsIdle]
  /// arrives, and must cancel the decode.
  Future<T> run<T>(
    Future<T> Function() body, {
    bool Function()? idle,
    void Function()? onPreempt,
    bool preemptsIdle = false,
  }) async {
    if (!enabled) return body();
    final me = _Waiter(idle, onPreempt);
    if (_holder == null) {
      _holder = me;
    } else {
      if (preemptsIdle) {
        final h = _holder!;
        if (h.idle?.call() ?? false) h.onPreempt?.call();
      }
      _queue.add(me);
      await me.turn.future;
      assert(identical(_holder, me));
    }
    try {
      // The turn of an idle decode while others wait: let them go first.
      if ((idle?.call() ?? false) && _queue.isNotEmpty) throw const RawDecodeCancelled();
      return await body();
    } finally {
      // Hand over directly: with a gap in between, a new request would find the slot free.
      if (_queue.isEmpty) {
        _holder = null;
      } else {
        final next = _queue.removeFirst();
        _holder = next;
        next.turn.complete();
      }
    }
  }
}

class _Waiter {
  final bool Function()? idle;
  final void Function()? onPreempt;
  final turn = Completer<void>();
  _Waiter(this.idle, this.onPreempt);
}

/// A full-size decode, waiting or running.
final class RawFullDecodeJob {
  RawFullDecodeJob._();

  /// The pixels and metadata. Ends with [RawDecodeCancelled] after [cancel] or when an export
  /// preempts it.
  late final Future<RawFullDecoded> result;

  bool _cancelled = false;
  void Function()? _cancelRunning;

  bool get isCancelled => _cancelled;

  /// Cancels: a waiting decode does not start, a running one ends at its next native checkpoint
  /// with its memory freed. May be called repeatedly.
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    _cancelRunning?.call();
  }
}

/// The only entry point for full-size RAW decodes (8-bit sRGB in native memory), which go through
/// [RawDecodeSlot].
abstract final class RawFullDecoder {
  /// Test hook: replaces the native decode, which host tests lack.
  ///
  /// Returns the result and a function that requests a cancel, after which the result ends with
  /// [RawDecodeCancelled].
  @visibleForTesting
  static ({Future<RawFullDecoded> result, void Function() cancel}) Function(String path, {required bool ahd})?
  debugDecode;

  /// Decodes [path], with AHD demosaicing when [ahd] is set, otherwise PPG. For [idle] and
  /// [preemptsIdle] see [RawDecodeSlot].
  static RawFullDecodeJob decode(
    String path, {
    required bool ahd,
    bool Function()? idle,
    bool preemptsIdle = false,
  }) {
    final job = RawFullDecodeJob._();
    job.result = RawDecodeSlot.instance.run(
      () async {
        // Cancelled while waiting: do not start.
        if (job._cancelled) throw const RawDecodeCancelled();
        final RawFullDecoded r;
        try {
          r = await _decode(job, path, ahd);
        } finally {
          job._cancelRunning = null;
        }
        if (job._cancelled) {
          // Cancelled too late to stop the decode: nobody uses the result.
          r.pixels.release();
          throw const RawDecodeCancelled();
        }
        return r;
      },
      idle: idle,
      onPreempt: job.cancel,
      preemptsIdle: preemptsIdle,
    );
    return job;
  }

  static Future<RawFullDecoded> _decode(RawFullDecodeJob job, String path, bool ahd) async {
    final fake = debugDecode;
    if (fake != null) {
      final f = fake(path, ahd: ahd);
      job._cancelRunning = f.cancel;
      return f.result;
    }
    final cancel = RawDecodeCancel();
    job._cancelRunning = cancel.cancel;
    final RawNativeRgba8 raw;
    try {
      raw = await RawBridge.decodeRgba8(path, ahd: ahd, cancel: cancel);
    } finally {
      // The native side has returned (finished, failed or cancelled), so the token can go.
      job._cancelRunning = null;
      cancel.dispose();
    }
    return (
      pixels: SourcePixels.adopt(
        raw.address,
        raw.width,
        raw.height,
        free: RawBridge.freePixels,
        wide: raw.metadata.wide,
      ),
      metadata: raw.metadata,
    );
  }
}
