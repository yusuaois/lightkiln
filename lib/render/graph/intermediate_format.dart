import 'dart:async';
import 'dart:developer' show Timeline;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../gpu_limits.dart';
import 'gpu_pacer.dart';

/// Format of the intermediate textures. Switch it only here.
///
/// `rgbaFloat32` works only on Impeller; Skia silently falls back to 8 bits.
enum IntermediateFormat { rgba8 }

const kIntermediateFormat = IntermediateFormat.rgba8;

/// Passes with at least this many pixels are awaited one by one ([settlePass]), smaller ones every
/// [kSettleEveryPasses]. Only for `toImageSync`.
const int kSettleMinPixels = 256 * 256;

/// Number of small passes after which one is awaited.
const int kSettleEveryPasses = 4;

/// Size of a chain of textures at which the current result is detached ([detachImage]). See
/// [rasterizePass].
const int kChainBudgetBytes = 256 << 20;

/// Bytes of cut chains that trigger a frame request. Smaller ones are reclaimed with the next
/// regular frame.
const int _kFrameRequestBytes = 64 << 20;

/// Whether intermediates use `Picture.toImageSync` (Skia) instead of `Picture.toImage` (Impeller).
///
/// `ImageFilter.isShaderFilterSupported` tells whether Impeller is on. On Skia `toImage` reads
/// every result back to the CPU, which costs more than the shader. On Impeller both stay on the
/// GPU, but `toImageSync` does not wait, so its tasks would queue up in front of frames.
bool get _useSyncRaster => debugUseSyncRaster ?? !ui.ImageFilter.isShaderFilterSupported;

/// Forces `toImageSync` (true) or `toImage` (false) in tests. Null follows the backend.
@visibleForTesting
bool? debugUseSyncRaster;

/// Requests a frame. Set at startup to `SchedulerBinding.instance.scheduleFrame`, unset in tests.
///
/// Skia reclaims released `toImageSync` textures only when it rasterizes the next frame, and
/// rendering often happens while the picture is still.
void Function()? requestFrameForGpuCleanup;

int _unsettledPasses = 0;
int _chainBytes = 0;
int _releasedSinceFrame = 0;

/// Bytes of the intermediates not yet cut off.
@visibleForTesting
int get debugChainBytes => _chainBytes;

/// Number of copies made by [detachImage].
@visibleForTesting
int debugDetachCount = 0;

/// Number of passes and pixels rasterized by [rasterizePass]. Only increases; compare differences.
@visibleForTesting
int debugPassCount = 0;
@visibleForTesting
int debugPassPixels = 0;

/// Trace hook of the performance script, null otherwise.
///
/// Reports every pass from submission to the end of its `await`, and every rasterizer call with a
/// [what] that starts with `strokes`. Times are `Timeline.now` in µs, the clock of `FrameTiming`.
void Function(String what, int startUs, int endUs, int width, int height)? debugPassTrace;

/// Rasterizes [picture] into a [width]×[height] intermediate. All render targets must be allocated
/// here.
///
/// `toImageSync` (Skia) has three properties that are handled here:
/// 1. It does not wait. A whole chain would queue in front of the frames, so passes are settled
///    ([settlePass]): large and [heavy] ones each, small ones every [kSettleEveryPasses].
/// 2. A failed rasterization gives a black image. [settlePass] and [detachImage] check for it and
///    throw [ui.PictureRasterizationException].
/// 3. The result keeps its recording and all input images alive. The chain is cut with
///    [detachImage] every [kChainBudgetBytes]. Images that outlive the render must be detached by
///    their holder.
///
/// [heavy] marks a pass that is expensive for its size, such as a stroke canvas.
///
/// [deferred] marks a pass whose result is read only by the caller's next pass. It uses
/// `toImageSync` on both backends and is not awaited. The caller must await a later pass, then
/// check it with [throwIfRasterizationFailed], and must limit the accumulated size with
/// [settleDeferredPass].
///
/// On Impeller, [GpuPacer] waits before submission while the backlog is too large and records
/// [cost] afterwards, by default [GpuPacer.passCost]. Deferred passes are recorded but do not wait.
Future<ui.Image> rasterizePass(
  ui.Picture picture,
  int width,
  int height, {
  bool heavy = false,
  bool deferred = false,
  double? cost,
}) async {
  await GpuLimits.ensureFits(width, height);
  debugPassCount++;
  debugPassPixels += width * height;
  final trace = debugPassTrace;
  if (!deferred && GpuPacer.gate != null) {
    final tw = trace == null ? 0 : Timeline.now;
    await GpuPacer.throttle();
    trace?.call('wait', tw, Timeline.now, 0, 0);
  }
  final t0 = trace == null ? 0 : Timeline.now;
  final image = await _rasterizePass(picture, width, height, heavy: heavy, deferred: deferred);
  trace?.call(deferred ? 'deferred' : (heavy ? 'heavy' : 'pass'), t0, Timeline.now, width, height);
  final c = cost ?? GpuPacer.passCost(width, height);
  if (deferred) {
    GpuPacer.deferred(c);
  } else {
    GpuPacer.submitted(image, c);
  }
  return image;
}

/// Makes a `deferred` pass fail for real when it returns true, for tests.
///
/// The pass is rasterized at [_kUnrasterizableWidth]×1, a size for which the engine cannot create a
/// render target, so the nominal size of the result differs from that of the pass.
@visibleForTesting
bool Function(int width, int height)? debugFailDeferredPass;

const int _kUnrasterizableWidth = 65536;

/// Whether a test makes deferred passes fail ([debugFailDeferredPass]). The nominal size of a
/// result may then be wrong.
bool get debugFailingDeferredPasses => debugFailDeferredPass != null;

const Symbol _kDeferredPassSink = #lightkilnDeferredPassSink;

/// Runs [body] and adds a clone of every `deferred` result made in it to [sink], whose owner
/// disposes them after checking.
///
/// A failed image drawn into the next one does not make that one fail, so each must be kept until
/// it has been checked ([throwIfAnyRasterizationFailed]). A null [sink] turns the collection off,
/// also that of an outer call.
Future<R> collectingDeferredPasses<R>(List<ui.Image>? sink, Future<R> Function() body) =>
    runZoned(body, zoneValues: {_kDeferredPassSink: sink});

Future<ui.Image> _rasterizePass(
  ui.Picture picture,
  int width,
  int height, {
  required bool heavy,
  required bool deferred,
}) async {
  if (deferred) {
    final ui.Image image;
    if (debugFailDeferredPass?.call(width, height) ?? false) {
      image = picture.toImageSync(_kUnrasterizableWidth, 1);
    } else {
      if (_useSyncRaster) _chainBytes += width * height * 4;
      image = picture.toImageSync(width, height);
    }
    (Zone.current[_kDeferredPassSink] as List<ui.Image>?)?.add(image.clone());
    return image;
  }
  if (!_useSyncRaster) return picture.toImage(width, height);
  final image = switch (kIntermediateFormat) {
    IntermediateFormat.rgba8 => picture.toImageSync(width, height),
  };
  _chainBytes += width * height * 4;
  if (_chainBytes >= kChainBudgetBytes) return detachImage(image);
  if (heavy || width * height >= kSettleMinPixels || ++_unsettledPasses >= kSettleEveryPasses) {
    _unsettledPasses = 0;
    try {
      await settlePass(image);
    } catch (_) {
      image.dispose();
      rethrow;
    }
  }
  return image;
}

/// Returns a copy of [image] that does not reference its recording and inputs, and disposes
/// [image].
///
/// Every image that outlives the render must go through here. Throws
/// [ui.PictureRasterizationException] when [image] failed to rasterize. On Skia the copy is read
/// back through the CPU; on Impeller images are already independent and [image] is returned as is.
Future<ui.Image> detachImage(ui.Image image) async {
  if (!_useSyncRaster) return image;
  debugDetachCount++;
  final recorder = ui.PictureRecorder();
  try {
    ui.Canvas(recorder).drawImage(image, ui.Offset.zero, ui.Paint()..blendMode = ui.BlendMode.src);
  } catch (_) {
    // The rasterization of [image] already failed: the engine reports it while recording. Dispose
    // it all the same.
    recorder.endRecording().dispose();
    image.dispose();
    rethrow;
  }
  final picture = recorder.endRecording();
  try {
    final out = await picture.toImage(image.width, image.height);
    try {
      throwIfRasterizationFailed(image);
    } catch (_) {
      out.dispose();
      rethrow;
    }
    return out;
  } finally {
    picture.dispose();
    image.dispose();
    _releasedSinceFrame += _chainBytes;
    _chainBytes = 0;
    _unsettledPasses = 0;
    if (_releasedSinceFrame >= _kFrameRequestBytes) {
      _releasedSinceFrame = 0;
      requestFrameForGpuCleanup?.call();
    }
  }
}

/// Waits for a `deferred` pass and cuts the chain before it. Returns the image to go on with:
/// [image], or a copy that replaces it.
///
/// On failure, throws [ui.PictureRasterizationException] and disposes [image]. Afterwards the
/// earlier deferred images can be checked ([throwIfRasterizationFailed]) and disposed.
Future<ui.Image> settleDeferredPass(ui.Image image) async {
  if (_useSyncRaster) return detachImage(image);
  try {
    await settlePass(image);
  } catch (_) {
    image.dispose();
    rethrow;
  }
  return image;
}

/// Waits until [image], a result of `toImageSync`, is rasterized. Throws
/// [ui.PictureRasterizationException] on failure.
///
/// Draws one pixel into a 1×1 image and waits for that: the raster thread runs its tasks in order.
Future<void> settlePass(ui.Image image) async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawImageRect(
    image,
    const ui.Rect.fromLTWH(0, 0, 1, 1),
    const ui.Rect.fromLTWH(0, 0, 1, 1),
    ui.Paint(),
  );
  final picture = recorder.endRecording();
  try {
    (await picture.toImage(1, 1)).dispose();
  } finally {
    picture.dispose();
  }
  throwIfRasterizationFailed(image);
}

ui.Image? _blankSampler;

/// Returns a transparent 1×1 image to bind to unused samplers. Skia crashes when a sampler is
/// unbound.
///
/// Shared by the whole process and never disposed. Created synchronously, because asynchronous
/// image creation does not finish under the fake clock of widget tests.
ui.Image blankSamplerImage() {
  final existing = _blankSampler;
  if (existing != null) return existing;
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder);
  final picture = recorder.endRecording();
  try {
    return _blankSampler = picture.toImageSync(1, 1);
  } finally {
    picture.dispose();
  }
}

/// Throws [ui.PictureRasterizationException] when the rasterization of [image] has run and failed.
///
/// Wait for a later pass first. Works only on Skia, where the engine reports the failure in
/// `drawImage`; use [verifyDeferredPasses] for both backends.
void throwIfRasterizationFailed(ui.Image image) => throwIfAnyRasterizationFailed([image]);

/// Calls [throwIfRasterizationFailed] for several images.
void throwIfAnyRasterizationFailed(Iterable<ui.Image> images) {
  final check = ui.PictureRecorder();
  try {
    final canvas = ui.Canvas(check);
    final paint = ui.Paint();
    for (final image in images) {
      canvas.drawImage(image, ui.Offset.zero, paint);
    }
  } finally {
    check.endRecording().dispose();
  }
}

/// Whether the caller must check kept results of `deferred` passes itself ([verifyDeferredPasses]).
///
/// True on Impeller, where [detachImage] neither waits nor checks. On Skia every kept image goes
/// through [detachImage], after which the images drawn into it can be checked with
/// [throwIfAnyRasterizationFailed].
bool get deferredResultsNeedMark => !_useSyncRaster;

/// Whether [detachImage] is free. True on Impeller; Skia reads the image back through the CPU.
bool get detachIsFree => !_useSyncRaster;

/// Thrown when [verifyDeferredPasses] finds [count] images without a texture on Impeller. Test for
/// it with [isRasterizationFailure], together with the exception of Skia.
class DeferredPassFailed implements Exception {
  final int count;
  const DeferredPassFailed(this.count);

  @override
  String toString() => 'DeferredPassFailed: $count deferred pass result(s) failed to rasterize (no texture)';
}

/// Whether [e] means that an image failed to rasterize.
bool isRasterizationFailure(Object? e) => e is ui.PictureRasterizationException || e is DeferredPassFailed;

/// Checks whether any of [images], results of `deferred` passes, failed to rasterize.
///
/// Completes with null, or with the error instead of throwing it, because nobody may be awaiting
/// the future. Keep [images] until it completes.
///
/// - Skia: waits for a mark ([rasterMark]), then lets the engine report the failure
///   ([throwIfAnyRasterizationFailed]).
/// - Impeller: the engine does not report it. A failed image has no texture and draws nothing, so
///   one texel of each image is drawn into a probe with a color matrix that makes any texel opaque.
///   Alpha 0 in the readback means failure.
Future<Object?> verifyDeferredPasses(List<ui.Image> images) async {
  if (images.isEmpty) return null;
  if (ui.ImageFilter.isShaderFilterSupported) return _presenceProbe(images);
  final e = await rasterMark();
  if (e != null) return e;
  try {
    throwIfAnyRasterizationFailed(images);
    return null;
  } catch (e) {
    return e;
  }
}

/// Images per row of the probe in [verifyDeferredPasses].
const int _kProbeColumns = 256;

final ui.Paint _probePaint = ui.Paint()
  ..blendMode = ui.BlendMode.src
  ..filterQuality = ui.FilterQuality.none
  ..colorFilter = const ui.ColorFilter.matrix(<double>[
    0, 0, 0, 0, 255, //
    0, 0, 0, 0, 255, //
    0, 0, 0, 0, 255, //
    0, 0, 0, 0, 255, //
  ]);

Future<Object?> _presenceProbe(List<ui.Image> images) async {
  final n = images.length;
  final width = n < _kProbeColumns ? n : _kProbeColumns;
  final height = (n + _kProbeColumns - 1) ~/ _kProbeColumns;
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  const texel = ui.Rect.fromLTWH(0, 0, 1, 1);
  for (var i = 0; i < n; i++) {
    final at = ui.Rect.fromLTWH((i % _kProbeColumns).toDouble(), (i ~/ _kProbeColumns).toDouble(), 1, 1);
    canvas.drawImageRect(images[i], texel, at, _probePaint);
  }
  final picture = recorder.endRecording();
  ui.Image? probe;
  try {
    probe = await picture.toImage(width, height);
    final data = await probe.toByteData(format: ui.ImageByteFormat.rawRgba);
    if (data == null) return StateError('verifyDeferredPasses: the probe could not be read back');
    final bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    var failed = 0;
    // Row-major: image i is pixel i.
    for (var i = 0; i < n; i++) {
      if (bytes[i * 4 + 3] == 0) failed++;
    }
    return failed == 0 ? null : DeferredPassFailed(failed);
  } catch (e) {
    return e;
  } finally {
    probe?.dispose();
    picture.dispose();
  }
}

/// Completes when the raster thread has run every task submitted before this call.
///
/// Completes with null, or with the error of the mark itself instead of throwing it.
Future<Object?> rasterMark() async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder);
  final picture = recorder.endRecording();
  try {
    (await picture.toImage(1, 1)).dispose();
    return null;
  } catch (e) {
    return e;
  } finally {
    picture.dispose();
  }
}
