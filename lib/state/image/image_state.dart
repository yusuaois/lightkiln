import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/constants/raw_formats.dart';
import '../../core/geometry/source_info.dart';
import '../../native/raw_bridge.dart';
import '../../render/cache/decoded_image_cache.dart';
import '../../render/cache/lut_texture_cache.dart';
import '../../render/graph/v2/passes.dart' show narrowImage;
import '../../render/raw_to_ui_image.dart' show kPreviewMaxEdge;
import '../../render/source_pixels.dart';
import '../../render/source_pyramid.dart';
import '../../services/debug/file_facts.dart';
import '../../services/debug/run_log.dart' show memoryNow;
import '../../services/debug/error_log.dart';
import '../../services/image/image_loader.dart';
import '../../services/image/raw_full_decode.dart';
import '../../utils/mobile.dart';
import '../providers.dart';

class ActiveFilePathNotifier extends Notifier<String?> {
  @override
  String? build() => null;

  /// Switches the photo at once. Its LUT starts loading along with the decode; a render that needs
  /// it earlier waits for it itself.
  ///
  /// The caller need not await it. Completes when the LUT is read.
  Future<void> set(String? newPath) {
    final lut = newPath == null ? null : _preloadLut(newPath);
    state = newPath;
    return lut ?? Future.value();
  }

  Future<void> _preloadLut(String path) async {
    final develop = ref
        .read(shotsNotifierProvider.notifier)
        .shotByPath(path)
        ?.document
        ?.develop;
    if (develop == null) return;
    final cache = LutTextureCache.instance;
    try {
      if (develop.lutNameA.isNotEmpty) await cache.load(develop.lutNameA);
      if (develop.lutNameB.isNotEmpty) await cache.load(develop.lutNameB);
    } catch (e) {
      debugPrint('[ImageNotifier] LUT preload failed: $e');
    }
  }
}

final activeFilePathProvider =
    NotifierProvider<ActiveFilePathNotifier, String?>(
      ActiveFilePathNotifier.new,
    );

@immutable
class DecodedImageState {
  final String path;
  final ui.Image uiImage;
  final int width;
  final int height;
  final int bitsPerChannel;
  final RawMetadata? metadata;
  final Duration decodeTime;
  final Duration convertTime;
  final bool isPreliminary;

  /// Full-size RAW pixels (8-bit sRGB, in memory).
  ///
  /// [uiImage] is the level of their pyramid with a long edge up to [kPreviewMaxEdge] and carries
  /// them (`SourcePixels.of`), so rendering can take finer levels from them. Null for standard
  /// images, whose [uiImage] is full size, and after a load from the decode cache until the photo
  /// is decoded again.
  final SourcePixels? pixels;

  /// Demosaicing of these pixels: `Demosaic.ppg` comes first, `Demosaic.ahd` replaces it from the
  /// background. Null for standard images.
  final String? demosaic;

  /// Original size of a standard image reduced on opening because it exceeds the largest texture.
  /// Not set after a load from the decode cache.
  final (int, int)? shrunkFrom;

  const DecodedImageState({
    required this.path,
    required this.uiImage,
    required this.width,
    required this.height,
    required this.bitsPerChannel,
    this.metadata,
    required this.decodeTime,
    required this.convertTime,
    this.isPreliminary = false,
    this.pixels,
    this.demosaic,
    this.shrunkFrom,
  });

  /// Whether full size can be rendered: always for standard images, for RAW once the pixels are
  /// there.
  bool get hasFullSource => RawFormats.isStandard(path) || pixels != null;
}

/// Whether to decode a RAW again with AHD in the background after opening and replace the faster
/// PPG result.
///
/// Exports always use AHD, so the preview then shows the same demosaicing, at the cost of one more
/// full-size decode per photo. Off on phones and tablets: a full-size decode of 61 megapixels takes
/// almost 1 GB more native memory, and the system kills processes when memory gets low. Tests may
/// change it.
bool upgradeRawToAhd = !isMobile;

/// Delay of the background AHD decode after the photo appears, so that browsing does not decode
/// every photo twice.
const Duration kAhdUpgradeDelay = Duration(milliseconds: 1500);

/// Delay before the full-size pixels of a RAW from the decode cache are decoded again, so that
/// browsing does not start one for every photo.
const Duration kPixelReloadDelay = Duration(milliseconds: 300);

/// When to decode the full-size pixels of a RAW from the decode cache, which keeps only the reduced
/// image.
///
/// Needed when zoomed in beyond the reduced image, for documents that resample (rotation,
/// straighten, perspective, lens) and for the final preview with denoise
/// (`DocRenderExecutor.benefitsFromFullSource`).
/// - Desktop (null): [kPixelReloadDelay] after the photo appears.
/// - Phones and tablets: after this much idle time without painting, dragging or visible rendering
///   (`RenderScheduler.idleFor`), because a decode keeps a big core busy for seconds. When the
///   pixels are needed earlier, it does not wait (`ImageNotifier.requestFullSource`).
///
/// Switching photos cancels it in both cases. Tests may change it.
Duration? pixelReloadIdle = isMobile ? const Duration(seconds: 2) : null;

/// Longest wait for idle time before the AHD result replaces PPG (`ImageNotifier._swapWhenIdle`).
const Duration kAhdSwapMaxWait = Duration(seconds: 20);

/// A full-size decode, waiting or running.
class _Decoding {
  final RawFullDecodeJob job;

  /// For an idle decode the generation it belongs to (`ImageNotifier._generation`), otherwise null.
  /// Once the pixels of that generation are needed (`requestFullSource`) it no longer counts as
  /// idle.
  final int? idleGen;
  _Decoding(this.job, this.idleGen);
}

class ImageNotifier extends AsyncNotifier<DecodedImageState?> {
  ui.Image? _held;

  /// Full-size pixels of [_held] (RAW), owned here. Let go when the photo changes or AHD replaces
  /// them, and freed after the last render that uses them.
  SourcePixels? _heldPixels;
  int _generation = 0;

  /// Full-size decodes started here, waiting or running. All are cancelled when the photo changes,
  /// so the new one does not wait for them.
  ///
  /// On Android two full-size decodes never run at once, because each peaks at 16 bytes per pixel.
  /// They go through [RawFullDecoder] and its single slot ([RawDecodeSlot]), which is also used by
  /// exports, and a cancel takes effect at the next checkpoint in LibRaw.
  final _decodes = <_Decoding>{};

  /// Cancels all full-size decodes.
  void _cancelDecodes() {
    for (final d in _decodes) {
      d.job.cancel();
    }
  }

  /// Whether the app is in the foreground ([appForegroundProvider]).
  bool _foreground = true;

  /// The app went to the background: cancels idle decodes nobody needs yet. [_loadInBackground]
  /// waits for idle time again after the return.
  void _cancelIdleDecodes() {
    for (final d in _decodes) {
      if (d.idleGen != null && _pixelsWantedNow != d.idleGen) d.job.cancel();
    }
  }

  /// For tests: number of full-size decodes started here, waiting ones included.
  @visibleForTesting
  int get debugDecodesInFlight => _decodes.length;

  final _cache = DecodedImageCache.instance;

  /// Disposes the previous image after about 64 ms.
  ///
  /// Skips images in the cache, which releases them when evicted. Others belong here: the cache
  /// takes none with a capacity of 0, and hands back one that is evicted while shown.
  void _scheduleDispose(ui.Image old) {
    if (_cache.ownsImage(old)) return;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      Future.delayed(const Duration(milliseconds: 50), () {
        try {
          old.dispose();
        } catch (_) {}
      });
    });
  }

  void _swapHeld(ui.Image newImage, [SourcePixels? newPixels]) {
    final old = _held;
    // Drop the old pixels first: [_dropPixels] detaches them from [_held], which must still be the
    // old image.
    _dropPixels(keep: newPixels);
    _held = newImage;
    // The cache must not release the image on screen; evicting it only hands it back.
    _cache.setInUse(newImage);
    _heldPixels = newPixels;
    if (old != null && !identical(old, newImage)) _scheduleDispose(old);
  }

  /// Lets go of the full-size pixels, except [keep], and detaches them from their reduced image.
  void _dropPixels({SourcePixels? keep}) {
    final px = _heldPixels;
    if (px == null || identical(px, keep)) return;
    final img = _held;
    if (img != null && identical(SourcePixels.of(img), px)) SourcePixels.attach(img, null);
    _heldPixels = null;
    px.release();
  }

  /// The reduced image for the UI: the finest pyramid level with a long edge up to
  /// [kPreviewMaxEdge].
  ///
  /// Must come from the same operator as in rendering (halving on the GPU), which uses it as that
  /// level directly. For wide-range photos that level is attached to [px], and this returns its
  /// 8-bit version.
  Future<ui.Image> _previewLevel(SourcePixels px) async {
    final shaders = await ref.read(shaderRegistryProvider.future);
    final level = await pyramidLevelFromPixels(shaders, px, pyramidLevelFor(px.width, px.height, kPreviewMaxEdge));
    if (!px.wide) return level;
    px.level = level;
    return narrowImage(shaders, level);
  }

  /// Puts a decoded RAW into the decode cache. Not for wide-range photos: the cache holds only a
  /// reduced 8-bit image, while rendering them needs the pixels.
  void _cacheRaw(String path, ui.Image image, SourcePixels pixels, RawMetadata metadata, String demosaic) {
    if (pixels.wide) return;
    _cache.put(
      path,
      CachedDecode(
        image: image,
        metadata: metadata,
        width: pixels.width,
        height: pixels.height,
        bitsPerChannel: 16,
        demosaic: demosaic,
      ),
    );
  }

  /// The generation ([_generation]) that already has a decode scheduled for its full-size pixels.
  int _pixelsRequestedFor = -1;

  /// The generation that needs its full-size pixels now: a scheduled decode no longer waits for
  /// idle time.
  int _pixelsWantedNow = -1;

  /// Called when full-size pixels are needed: zoomed in beyond the reduced image, or a final
  /// preview that resamples or denoises.
  ///
  /// For a RAW from the decode cache without pixels, starts the background decode now, once per
  /// photo, without waiting for idle time ([pixelReloadIdle]). Otherwise does nothing.
  void requestFullSource() {
    final st = state.value;
    if (st == null || st.pixels != null || RawFormats.isStandard(st.path)) return;
    if (st.path != ref.read(activeFilePathProvider)) return;
    _pixelsWantedNow = _generation;
    if (_pixelsRequestedFor == _generation) return;
    _pixelsRequestedFor = _generation;
    unawaited(_loadInBackground(st.path, _generation, ahd: st.demosaic == Demosaic.ahd, reuse: st.uiImage));
  }

  /// Waits until an idle decode may start: [idle] in the foreground without a break, [idle] without
  /// rendering ([pixelReloadIdle]), and no other full-size decode running or waiting.
  ///
  /// Returns at once when the pixels are needed now ([requestFullSource]) or the photo changed.
  Future<void> _idleOrWanted(int gen, Duration idle) async {
    final scheduler = ref.read(renderSchedulerProvider);
    final inForeground = Stopwatch();
    while (gen == _generation && _pixelsWantedNow != gen) {
      if (!_foreground) {
        inForeground
          ..stop()
          ..reset();
      } else {
        inForeground.start();
        if (inForeground.elapsed >= idle && scheduler.idleFor(idle) && !RawDecodeSlot.instance.busy) return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  /// Waits until rendering is idle (no painting, dragging or visible rendering), at most
  /// [kAhdSwapMaxWait]. Returns early when the photo changes.
  Future<void> _swapWhenIdle(int gen) async {
    final scheduler = ref.read(renderSchedulerProvider);
    final sw = Stopwatch()..start();
    while (gen == _generation &&
        !scheduler.idleFor(RenderScheduler.kIdleBeforePrefetch) &&
        sw.elapsed < kAhdSwapMaxWait) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  /// Decodes the full-size pixels of [path], with AHD when [ahd] is set, and their reduced image
  /// unless [withImage] is false. The caller must release them or hand them to the state.
  ///
  /// Ends with [RawDecodeCancelled] when the photo changes, or when an idle decode ([idleGen] is
  /// its generation) gives way to an export or the app goes to the background.
  Future<({SourcePixels pixels, ui.Image? image, RawMetadata metadata, Duration decode, Duration convert})> _decodeRaw(
    String path, {
    required bool ahd,
    bool withImage = true,
    int? idleGen,
  }) async {
    final sw1 = Stopwatch()..start();
    final job = RawFullDecoder.decode(
      path,
      ahd: ahd,
      idle: idleGen == null ? null : () => _pixelsWantedNow != idleGen,
    );
    final entry = _Decoding(job, idleGen);
    _decodes.add(entry);
    final RawFullDecoded raw;
    try {
      raw = await job.result;
    } finally {
      _decodes.remove(entry);
    }
    final px = raw.pixels;
    sw1.stop();
    final sw2 = Stopwatch()..start();
    try {
      final image = withImage ? await _previewLevel(px) : null;
      sw2.stop();
      return (pixels: px, image: image, metadata: raw.metadata, decode: sw1.elapsed, convert: sw2.elapsed);
    } catch (_) {
      px.release();
      rethrow;
    }
  }

  /// Decodes the full-size pixels of [path] in the background and puts them in place: for a RAW
  /// from the decode cache with its original demosaicing, or AHD to replace PPG. Drops the result
  /// when [gen] is no longer current.
  ///
  /// [reuse] is the reduced image when only the pixels are missing. They are the same it was made
  /// from, so it stays and the pixels are attached to it: the source keeps its identity and the
  /// render cache stays valid. [idle] is the idle time to wait for after [delay] ([_idleOrWanted]).
  Future<void> _loadInBackground(
    String path,
    int gen, {
    required bool ahd,
    Duration delay = Duration.zero,
    Duration? idle,
    ui.Image? reuse,
  }) {
    final done = Completer<void>();
    () async {
      // Whether the pixels were put in place.
      var loaded = false;
      try {
        if (delay > Duration.zero && reuse != null) {
          // This delay only avoids a decode for every photo while browsing. Stop waiting when the
          // pixels are needed now ([requestFullSource]).
          final waited = Stopwatch()..start();
          while (waited.elapsed < delay && gen == _generation && _pixelsWantedNow != gen) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
        } else if (delay > Duration.zero) {
          await Future<void>.delayed(delay);
        }
        loaded = false;
        ({SourcePixels pixels, ui.Image? image, RawMetadata metadata, Duration decode, Duration convert})? decoded;
        while (decoded == null) {
          if (idle != null) await _idleOrWanted(gen, idle);
          if (gen != _generation) return;
          try {
            decoded = await _decodeRaw(path, ahd: ahd, withImage: reuse == null, idleGen: idle == null ? null : gen);
          } on RawDecodeCancelled {
            // Another photo: stop. An idle decode that gave way waits for idle time again.
            if (idle == null || gen != _generation) rethrow;
          }
        }
        final r = decoded;
        if (gen != _generation) {
          r.pixels.release();
          if (r.image != null) _scheduleDispose(r.image!);
          return;
        }
        // AHD changes the identity of the source, so everything is rendered again. Wait until the
        // user pauses.
        if (reuse == null) {
          await _swapWhenIdle(gen);
          if (gen != _generation) {
            r.pixels.release();
            _scheduleDispose(r.image!);
            return;
          }
        }
        final image = reuse ?? r.image!;
        SourcePixels.attach(image, r.pixels);
        _swapHeld(image, r.pixels);
        _cacheRaw(path, image, r.pixels, r.metadata, ahd ? Demosaic.ahd : Demosaic.ppg);
        state = AsyncData(
          DecodedImageState(
            path: path,
            uiImage: image,
            width: r.pixels.width,
            height: r.pixels.height,
            bitsPerChannel: 16,
            metadata: r.metadata,
            decodeTime: r.decode,
            convertTime: r.convert,
            pixels: r.pixels,
            demosaic: ahd ? Demosaic.ahd : Demosaic.ppg,
          ),
        );
        loaded = true;
      } on RawDecodeCancelled {
        // The photo changed.
      } catch (e) {
        debugPrint('[ImageNotifier] background decode failed (${ahd ? 'ahd' : 'ppg'}): $e');
      } finally {
        done.complete();
      }
      // PPG is in place, continue with AHD. Not after a failure: decoding the same file again would
      // fail too.
      if (loaded && !ahd && upgradeRawToAhd && gen == _generation) {
        unawaited(_loadInBackground(path, gen, ahd: true, delay: kAhdUpgradeDelay));
      }
    }();
    return done.future;
  }

  @override
  Future<DecodedImageState?> build() async {
    final path = ref.watch(activeFilePathProvider);
    // In the background, cancel idle decodes nobody needs yet; their wait starts over on return.
    ref.listen<bool>(appForegroundProvider, (_, next) {
      _foreground = next;
      if (!next) _cancelIdleDecodes();
    }, fireImmediately: true);
    // Another photo: nobody needs running full-size decodes of the previous one.
    _cancelDecodes();
    if (path == null) {
      ++_generation;
      _dropPixels();
      final old = _held;
      _held = null;
      _cache.setInUse(null);
      if (old != null) _scheduleDispose(old);
      return null;
    }

    final gen = ++_generation;
    // Release the pixels of the previous photo before the next decode. Its reduced image stays on
    // screen until the new one is ready.
    _dropPixels();

    final hit = _cache.get(path);
    debugPrint('[Photo] open ${logName(path)}${hit == null ? '' : ', decoded before'}');
    if (hit != null) {
      _swapHeld(hit.image);
      // The cache has only the reduced image of a RAW, because full-size pixels take 100–250 MB
      // each. Decode them in the background with the same demosaicing, then AHD as usual. Start
      // late, so that browsing does not decode every photo: kPixelReloadDelay on desktop,
      // pixelReloadIdle on Android, or at once when needed (requestFullSource).
      if (!RawFormats.isStandard(path)) {
        _pixelsRequestedFor = gen;
        unawaited(
          _loadInBackground(
            path,
            gen,
            ahd: hit.demosaic == Demosaic.ahd,
            delay: kPixelReloadDelay,
            idle: pixelReloadIdle,
            reuse: hit.image,
          ),
        );
      }
      return DecodedImageState(
        path: path,
        uiImage: hit.image,
        width: hit.width,
        height: hit.height,
        bitsPerChannel: hit.bitsPerChannel,
        metadata: hit.metadata,
        decodeTime: Duration.zero,
        convertTime: Duration.zero,
        isPreliminary: false,
        demosaic: hit.demosaic,
      );
    }

    final watch = Stopwatch()..start();
    try {
      final opened = await (RawFormats.isStandard(path) ? _buildStandard(path, gen) : _buildRaw(path, gen));
      if (opened != null) {
        debugPrint('[Photo] ${logName(path)} is shown after ${watch.elapsedMilliseconds} ms, ${memoryNow()}');
      }
      return opened;
    } catch (e, stack) {
      debugPrint('[Photo] cannot open ${logName(path)}: ${describeError(e, stack)}');
      rethrow;
    }
  }

  Future<DecodedImageState?> _buildRaw(String path, int gen) async {
    // One full-size decode (PPG) to 8-bit sRGB in native memory. The UI holds one level of its
    // pyramid, and rendering takes finer parts from the pixels. On Android it waits in
    // RawFullDecoder for a decode that is still running.
    final ({SourcePixels pixels, ui.Image? image, RawMetadata metadata, Duration decode, Duration convert}) r;
    try {
      r = await _decodeRaw(path, ahd: false);
    } on RawDecodeCancelled {
      return null; // the photo changed again
    }
    final image = r.image!;
    if (gen != _generation) {
      r.pixels.release();
      _scheduleDispose(image);
      return null;
    }

    SourcePixels.attach(image, r.pixels);
    _swapHeld(image, r.pixels);
    _cacheRaw(path, image, r.pixels, r.metadata, Demosaic.ppg);
    // A wide-range photo is already demosaiced.
    if (upgradeRawToAhd && !r.pixels.wide) unawaited(_loadInBackground(path, gen, ahd: true, delay: kAhdUpgradeDelay));

    return DecodedImageState(
      path: path,
      uiImage: image,
      width: r.pixels.width,
      height: r.pixels.height,
      bitsPerChannel: 16,
      metadata: r.metadata,
      decodeTime: r.decode,
      convertTime: r.convert,
      isPreliminary: false,
      pixels: r.pixels,
      demosaic: Demosaic.ppg,
    );
  }

  Future<DecodedImageState?> _buildStandard(String path, int gen) async {
    final sw = Stopwatch()..start();
    (int, int)? shrunkFrom;
    final (image, meta) = await ImageLoader.decodeFull(path, onShrunk: (w, h) => shrunkFrom = (w, h));
    sw.stop();
    if (gen != _generation) {
      _scheduleDispose(image);
      return null;
    }
    _swapHeld(image);
    _cache.put(
      path,
      CachedDecode(
        image: image,
        metadata: meta,
        width: image.width,
        height: image.height,
        bitsPerChannel: 8,
      ),
    );

    return DecodedImageState(
      path: path,
      uiImage: image,
      width: image.width,
      height: image.height,
      bitsPerChannel: 8,
      metadata: meta,
      decodeTime: sw.elapsed,
      convertTime: Duration.zero,
      isPreliminary: false,
      shrunkFrom: shrunkFrom,
    );
  }
}

final imageNotifierProvider =
    AsyncNotifierProvider<ImageNotifier, DecodedImageState?>(
      retry: (retryCount, error) => null,
      ImageNotifier.new,
    );
