import 'dart:async';
import 'dart:io' show Platform;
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
import '../../services/image/image_loader.dart';
import '../../services/image/raw_full_decode.dart';
import '../providers.dart';

class ActiveFilePathNotifier extends Notifier<String?> {
  /// 第几次 [set]
  int _request = 0;

  @override
  String? build() => null;

  /// 切图：先预加载目标图的 LUT 进缓存（避免 LutNotifier 派生时闪烁），再切
  /// set 为 async；调用方可不 await（fire-and-forget），预加载完成后才更新 state，
  /// 确保 LutNotifier 重建时缓存已命中、同步出图、无闪烁。
  /// 连着切了几张：只有最后一次算数，前面的 LUT 后读完也不写
  Future<void> set(String? newPath) async {
    final request = ++_request;
    if (newPath != null) await _preloadLut(newPath);
    if (request == _request) state = newPath;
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

  /// RAW 全尺寸的像素（8 位 sRGB，在内存里，阶段 6 子步骤 g）。[uiImage] 是它的金字塔里长边不超过
  /// [kPreviewMaxEdge] 的那一层，像素也挂在 [uiImage] 上（`SourcePixels.of`）：渲染拿 [uiImage] 建
  /// `CanonicalSource`，需要更细的层时自己从像素取。
  /// 从解码缓存取回来、后台还在重新解码时为 null；标准图为 null（[uiImage] 本来就是全尺寸）
  final SourcePixels? pixels;

  /// RAW：现在这份像素是哪种去马赛克的结果（`Demosaic.ppg` 先到，`Demosaic.ahd` 在后台解完替换）；标准图为 null
  final String? demosaic;

  /// 标准图比一张纹理放得下的还大、缩小了打开的：文件里原来的宽高。从解码缓存取回来的不再带着它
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

  /// 可以渲染全尺寸了：标准图一直可以；RAW 要等全尺寸的像素
  bool get hasFullSource => RawFormats.isStandard(path) || pixels != null;
}

/// RAW 打开之后要不要在后台用 AHD 再解码一次、换掉先出图的 PPG（阶段 6 子步骤 g）。
///
/// 导出一直用 AHD；换了之后界面上看到的与导出的是同一份去马赛克。代价是每张打开的图多一次全尺寸解码：
/// Windows 上 2400 万像素约 2.7 秒、RSS 多 0.36 GB，6100 万像素约 7.9 秒、多 0.93 GB，界面的帧时间不受影响
/// （docs/plan/06-stage6-plan.md「6g 的结果」）。
///
/// **Android 上先关着**（预览只用 PPG、导出用 AHD，§3.5.20 第 7 条的备选）：手机上的时间和内存还没有量；
/// 6100 万像素解码时原生内存要多占将近 1 GB，可用内存掉到 1 GB 上下系统就开始杀进程。量过之后再定。测试可以改
bool upgradeRawToAhd = !Platform.isAndroid;

/// 图显示出来之后隔多久开始后台的 AHD 解码：连着翻图时不为每一张都解一次
const Duration kAhdUpgradeDelay = Duration(milliseconds: 1500);

/// 从解码缓存取回一张 RAW（只有缩小图）之后隔多久开始后台取回它的全尺寸像素：连着翻图时不为每一张都起一次解码
const Duration kPixelReloadDelay = Duration(milliseconds: 300);

/// 从解码缓存取回的 RAW，全尺寸的像素什么时候在后台解回来（阶段 6 子步骤 h；2026-11-22 的决定）。
///
/// 解码缓存里只有缩小图（全尺寸的像素每张 100–250 MB，不跟着留）。全尺寸的像素只有三种渲染用得上：放大到比缩小图
/// 细、文档要重采样（旋转、拉直、透视、镜头）、带降噪的正式预览（`DocRenderExecutor.benefitsFromFullSource`）。
/// - 桌面（null）：显示出来 [kPixelReloadDelay] 之后就解（不到 1 秒）：放大时像素已经在了。
/// - **Android：显示之后空闲这么久再解**（没有画笔、拖滑块，没有可见的渲染在进行；`RenderScheduler.idleFor`）。
///   连着翻图时每张停不到 2 秒，不会为每一张都起一次解码（2400 万像素一次是一个大核跑 5–6 秒）；停下来看的那一张，
///   等用户放大时像素多半已经在了。真的用到而还没有开始时不等（`ImageNotifier.requestFullSource`）。
/// 两种情况都是切走即取消（`RawDecodeCancel`）。测试可以改
Duration? pixelReloadIdle = Platform.isAndroid ? const Duration(seconds: 2) : null;

/// 后台解完的 AHD 最多等多久的空闲再换上去（见 `ImageNotifier._swapWhenIdle`）
const Duration kAhdSwapMaxWait = Duration(seconds: 20);

/// 一次全尺寸解码（排着队或者进行中）
class _Decoding {
  final RawFullDecodeJob job;

  /// 空闲时取回像素的那一次：它是给哪一代（`ImageNotifier._generation`）取的；别的解码为 null。
  /// 这一代的像素「现在就要用」了（`requestFullSource`）它就不再算空闲的
  final int? idleGen;
  _Decoding(this.job, this.idleGen);
}

class ImageNotifier extends AsyncNotifier<DecodedImageState?> {
  ui.Image? _held;

  /// [_held] 的全尺寸像素（RAW）：这里是它的持有者，换图 / 换成 AHD 时放手（用着它的渲染结束后才真的释放）
  SourcePixels? _heldPixels;
  int _generation = 0;

  /// 这里发起的全尺寸解码（打开、后台取回像素、换 AHD），排着队的和进行中的。换图时全部取消：结果不会再用，
  /// 新图不等它们解完（原来手机上要等进行中的后台解码结束才开始解码新图：2400 万像素最坏多等 5.7 秒）。
  ///
  /// **手机上两次全尺寸解码不同时进行**（每次的峰值是每像素 16 字节，6100 万像素约 1 GB）：解码都经过
  /// [RawFullDecoder]，Android 上全进程只有一个名额（[RawDecodeSlot]，导出也用它），下一次等上一次在原生侧
  /// 返回——取消在 LibRaw 的下一个检查点生效（unpack 的每一行、去马赛克的各个阶段之间），不用等解完。电脑上不等
  final _decodes = <_Decoding>{};

  /// 取消所有的全尺寸解码
  void _cancelDecodes() {
    for (final d in _decodes) {
      d.job.cancel();
    }
  }

  /// 应用是不是在前台（[appForegroundProvider]）
  bool _foreground = true;

  /// 应用进了后台：空闲时取回像素、还没有人要用的解码取消（[_loadInBackground] 回到前台之后重新等空闲）
  void _cancelIdleDecodes() {
    for (final d in _decodes) {
      if (d.idleGen != null && _pixelsWantedNow != d.idleGen) d.job.cancel();
    }
  }

  /// 测试用：这里发起的全尺寸解码现在有多少（排着队的也算）
  @visibleForTesting
  int get debugDecodesInFlight => _decodes.length;

  final _cache = DecodedImageCache.instance;

  /// dispose 旧持有图——在缓存里的归缓存（淘汰时由它释放），跳过；不在缓存里的归这里（容量为 0 时缓存不接管；
  /// 显示期间被缓存淘汰的也交还到这里）。~64ms延迟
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
    // 先放掉旧的像素（[_dropPixels] 把它从 [_held]——这时还是旧图——上摘下来），再换图。原来先换了图：
    // 摘的时候看的是新图，旧图上一直挂着已经放手的像素
    _dropPixels(keep: newPixels);
    _held = newImage;
    // 正在显示的这一张缓存不释放（淘汰它只是交还给这里）
    _cache.setInUse(newImage);
    _heldPixels = newPixels;
    if (old != null && !identical(old, newImage)) _scheduleDispose(old);
  }

  /// 放掉手里的全尺寸像素（[keep] 除外），并从它的缩小图上摘下来
  void _dropPixels({SourcePixels? keep}) {
    final px = _heldPixels;
    if (px == null || identical(px, keep)) return;
    final img = _held;
    if (img != null && identical(SourcePixels.of(img), px)) SourcePixels.attach(img, null);
    _heldPixels = null;
    px.release();
  }

  /// 全尺寸的像素 → 界面上拿着的缩小图：金字塔里长边不超过 [kPreviewMaxEdge] 的最细一层。
  /// 必须用与渲染同一个算子得到（GPU 上逐级减半）：渲染把它当作这一层直接用。宽照片的这一层挂在 [px] 上，拿着的是
  /// 收成 8 位的那张
  Future<ui.Image> _previewLevel(SourcePixels px) async {
    final shaders = await ref.read(shaderRegistryProvider.future);
    final level = await pyramidLevelFromPixels(shaders, px, pyramidLevelFor(px.width, px.height, kPreviewMaxEdge));
    if (!px.wide) return level;
    px.level = level;
    return narrowImage(shaders, level);
  }

  /// 解好的 RAW 放进解码缓存。宽照片不放：缓存里只有缩小的 8 位图，渲染它要的是像素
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

  /// 这一代（[_generation]）已经为取回全尺寸的像素安排过解码了
  int _pixelsRequestedFor = -1;

  /// 这一代的全尺寸像素现在就要用：安排好、还在等空闲的那一次解码不再等
  int _pixelsWantedNow = -1;

  /// 需要全尺寸的像素了（放大到比缩小图细、要重采样或者带降噪的文档出正式的预览）。当前这张图是从解码缓存取回来的
  /// RAW、还没有像素时，现在开始后台解码：已经安排了、还在等空闲的（[pixelReloadIdle]）不再等；没有安排过的现在起
  /// （同一张图只起一次）。别的情况什么都不做
  void requestFullSource() {
    final st = state.value;
    if (st == null || st.pixels != null || RawFormats.isStandard(st.path)) return;
    if (st.path != ref.read(activeFilePathProvider)) return;
    _pixelsWantedNow = _generation;
    if (_pixelsRequestedFor == _generation) return;
    _pixelsRequestedFor = _generation;
    unawaited(_loadInBackground(st.path, _generation, ahd: st.demosaic == Demosaic.ahd, reuse: st.uiImage));
  }

  /// 等到可以开始空闲的解码：应用在前台连续待了 [idle]（进过后台就重新计时）、渲染空闲了 [idle]（见
  /// [pixelReloadIdle]），而且没有别的全尺寸解码在进行或者在等（导出的那一次、上一张还没停下来的）。
  /// 这一代的像素现在就要用（[requestFullSource]）、或者换了图时马上返回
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

  /// 等到渲染空闲（没有画笔、拖滑块，没有可见的渲染在进行）再往下走，最多等 [kAhdSwapMaxWait]；换了图就不等了
  Future<void> _swapWhenIdle(int gen) async {
    final scheduler = ref.read(renderSchedulerProvider);
    final sw = Stopwatch()..start();
    while (gen == _generation &&
        !scheduler.idleFor(RenderScheduler.kIdleBeforePrefetch) &&
        sw.elapsed < kAhdSwapMaxWait) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  /// 解码 [path] 的全尺寸像素（[ahd]：去马赛克质量）和它的缩小图（[withImage] = false 时不算缩小图）。调用方负责
  /// 释放 / 交给状态。被取消的以 [RawDecodeCancelled] 结束：换图了；或者它是空闲时取回像素的那一次
  /// （[idleGen]：给哪一代取的），被让掉了（导出要用名额、应用进了后台）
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

  /// 后台解码 [path] 的全尺寸像素、换上去：从解码缓存取回来的图没有像素（[ahd] = 它原来的质量）；PPG 的图
  /// 换成 AHD。[gen] 不是当前这一代（换了图）时结果丢掉。
  ///
  /// [reuse]：只是把像素取回来（同一个文件、同一种去马赛克）——解出来的像素与缩小图 [reuse] 当初的来源完全相同，
  /// 所以**不换缩小图**，只把像素挂上去：源图身份不变，渲染缓存不清空，已经算好的预览、tile 照常命中
  /// （阶段 6 子步骤 h；原来换一张新的缩小图，缓存清空、全部重算一遍）。
  /// [idle]：[delay] 之后再等到渲染空闲了这么久才开始（[_idleOrWanted]）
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
      // 这一次真的把像素换上去了
      var loaded = false;
      try {
        if (delay > Duration.zero && reuse != null) {
          // 取回像素之前等的这一小会儿，只是为了连着翻图时不为每一张都起一次解码。这一代的像素「现在就要用」了
          // （[requestFullSource]）就不再等——原来要把它等完，与「用到不等」不符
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
            // 换图了：到此为止。空闲的这一次被让掉了（导出要用名额、应用进了后台）：回去重新等空闲
            if (idle == null || gen != _generation) rethrow;
          }
        }
        final r = decoded;
        if (gen != _generation) {
          r.pixels.release();
          if (r.image != null) _scheduleDispose(r.image!);
          return;
        }
        // 换一份去马赛克（PPG → AHD）：源图身份变了，画面要全部重画。等到用户停下来再换，不在放大、画笔的途中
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
        // 换图了
      } catch (e) {
        debugPrint('[ImageNotifier] background decode failed (${ahd ? 'ahd' : 'ppg'}): $e');
      } finally {
        done.complete();
      }
      // PPG 的像素到了：接着换 AHD。PPG 没解出来（出错：文件读不了、不支持的压缩格式……）就不接——原来照样
      // 安排，同一个文件再白解一次全尺寸
      if (loaded && !ahd && upgradeRawToAhd && gen == _generation) {
        unawaited(_loadInBackground(path, gen, ahd: true, delay: kAhdUpgradeDelay));
      }
    }();
    return done.future;
  }

  @override
  Future<DecodedImageState?> build() async {
    final path = ref.watch(activeFilePathProvider);
    // 应用进了后台：空闲时取回像素的解码（还没有人要用的）取消，回到前台重新计时
    ref.listen<bool>(appForegroundProvider, (_, next) {
      _foreground = next;
      if (!next) _cancelIdleDecodes();
    }, fireImmediately: true);
    // 换图了：上一张图还在进行的全尺寸解码（打开到一半、后台取回像素、换 AHD）结果不会再用，取消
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
    // 上一张图的全尺寸像素现在就放（它的缩小图还显示着，直到这一张出来）：下面的解码不与它叠在一起
    _dropPixels();

    // 缓存命中
    final hit = _cache.get(path);
    if (hit != null) {
      _swapHeld(hit.image);
      // RAW：缓存里只有缩小图（全尺寸的像素每张 100–250 MB，不跟着缩小图留在解码缓存里）。后台按它原来的质量把
      // 全尺寸的像素解出来（之后照常换 AHD）；稍等一下再开始，连着翻图时不为每一张都起一次解码——桌面等
      // kPixelReloadDelay，Android 等到显示之后空闲了 pixelReloadIdle（用到时不等：requestFullSource）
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

    if (RawFormats.isStandard(path)) {
      return _buildStandard(path, gen);
    }

    // RAW：一次全尺寸解码（PPG），直接出 8 位 sRGB，像素留在原生内存里（阶段 6 子步骤 g）。界面上拿着的是它的
    // 金字塔里的一层；放大时渲染从像素取要的那一块，不再有整幅的全尺寸纹理，也不用再解码一次。
    // 手机上不与还没停下来的解码叠在一起（上一张的已经取消了，等的是取消生效；导出的那一次等它解完）：
    // _decodeRaw → RawFullDecoder 里排队
    final ({SourcePixels pixels, ui.Image? image, RawMetadata metadata, Duration decode, Duration convert}) r;
    try {
      r = await _decodeRaw(path, ahd: false);
    } on RawDecodeCancelled {
      return null; // 又换图了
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
    // 宽照片已经去过马赛克，没有更细的一份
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
