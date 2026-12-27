import 'dart:ui';

import 'package:flutter/foundation.dart' show debugPrint;

import '../../core/document/document.dart';
import '../../utils/monotonic.dart';
import 'document_facts.dart';

/// Logs when the app does not keep up: how many frames took long, and where the longest one lost its time.
///
/// * `wait`: the main isolate was busy with something else.
/// * `build`: it built the interface.
/// * `queue`: the raster thread was still drawing something else, such as a picture that is being edited.
/// * `raster`: it drew this frame.
class SlowFrames {
  static const _slow = Duration(milliseconds: 100), _frozen = Duration(milliseconds: 700);

  /// A few slow frames are normal, for example when a photo opens.
  static const _many = 10;
  static const _period = Duration(seconds: 30), _betweenFrozen = Duration(seconds: 10);

  int _count = 0;
  FrameTiming? _longest;
  Duration? _first, _last, _reported;

  void add(List<FrameTiming> timings) {
    final now = monotonicNow();
    for (final timing in timings) {
      if (timing.totalSpan < _slow) continue;
      _count++;
      _first ??= now;
      _last = now;
      if (_longest == null || timing.totalSpan > _longest!.totalSpan) _longest = timing;
    }
    final first = _first, last = _last, longest = _longest, reported = _reported;
    if (first == null || last == null || longest == null) return;
    final frozen = longest.totalSpan >= _frozen;
    if (now - first < _period && !(frozen && (reported == null || now - reported >= _betweenFrozen))) return;
    if (frozen || _count >= _many) {
      final time = '${longest.totalSpan.inMilliseconds} ms: ${_parts(longest)}';
      debugPrint(
        _count == 1
            ? '[Frames] a frame took $time'
            : '[Frames] $_count frames took more than ${_slow.inMilliseconds} ms within '
                  '${((last - first).inMilliseconds / 1000).toStringAsFixed(1)} s, the longest $time',
      );
      _reported = now;
    }
    _count = 0;
    _longest = _first = _last = null;
  }

  static String _parts(FrameTiming timing) {
    final queue =
        timing.timestampInMicroseconds(FramePhase.rasterStart) - timing.timestampInMicroseconds(FramePhase.buildFinish);
    return 'wait ${timing.vsyncOverhead.inMilliseconds} ms, build ${timing.buildDuration.inMilliseconds} ms, '
        'queue ${queue ~/ 1000} ms, raster ${timing.rasterDuration.inMilliseconds} ms';
  }
}

/// Logs when the finished picture came long after the last change to the photo.
class SlowPicture {
  static const _slow = Duration(seconds: 2);

  Duration? _changed;

  void change() => _changed = monotonicNow();

  /// The preview is on the screen again. While it was hidden, nothing was rendered, so the time of a change that still
  /// waits for its picture starts now.
  void shown() {
    if (_changed != null) change();
  }

  /// The picture on the screen now has all changes. [document] is what it shows.
  void done(EditDocument document) {
    final changed = _changed;
    _changed = null;
    if (changed == null) return;
    final time = monotonicNow() - changed;
    if (time < _slow) return;
    debugPrint(
      '[ViewportRender] the picture was finished ${(time.inMilliseconds / 1000).toStringAsFixed(1)} s after the last '
      'change, edits: ${describeEdits(document)}',
    );
  }
}
