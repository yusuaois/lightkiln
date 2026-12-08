import 'dart:async';
import 'dart:developer' show Timeline;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../gpu_limits.dart';
import 'gpu_pacer.dart';

/// 渲染图中间纹理的格式（D9）：只在这里切换
///
/// 阶段 6 不切换（§3.5.20 决定 1）：`rgbaFloat32` 在 Windows（Skia）上不生效、静默退回 8 位，只在
/// Impeller 上是真正的浮点纹理（S5）。Flutter 升级时再测
enum IntermediateFormat { rgba8 }

const kIntermediateFormat = IntermediateFormat.rgba8;

/// 像素数不少于这个值的 pass 栅化后单独等它完成（[settlePass]）；更小的 pass 攒到
/// [kSettleEveryPasses] 个等一次。只用于 `toImageSync` 的路径
const int kSettleMinPixels = 256 * 256;

/// 连续这么多个小 pass 没等过，就等一次
const int kSettleEveryPasses = 4;

/// 一条链上还没切断的中间纹理累计到这么多字节时，把当前这个 pass 的结果另存成独立的图
/// （[detachImage]）。见 [rasterizePass]
const int kChainBudgetBytes = 256 << 20;

/// 上次请求出帧之后切断的链的累计字节数：攒够这么多才请求一帧（小的链等画面自己更新时一起回收）
const int _kFrameRequestBytes = 64 << 20;

/// 用哪种方式栅化中间纹理：Skia 上用 `Picture.toImageSync`，Impeller 上用 `Picture.toImage`。
/// `ImageFilter.isShaderFilterSupported` 就是「Impeller 是否启用」（F10）。
///
/// - Skia（Windows）：`toImage` 每次都把结果读回 CPU（约 6.7 ms / MP，中间图还进了进程内存），比
///   shader 本身贵得多；`toImageSync` 留在 GPU 上，每个 pass 便宜 4–12 倍（S2）。
/// - Impeller（Android）：两者都留在 GPU 上、一样快（S2）。`toImageSync` 不等结果，要么小 pass 的
///   栅化任务一口气排在帧前面（2304FPN6DC：画笔延迟 p50 24 → 50–83 ms），要么每个 pass 再等一次
///   （多一个 raster 任务，预览更新率 31 → 27 次 / 2 s）。所以保持 `toImage`
bool get _useSyncRaster => debugUseSyncRaster ?? !ui.ImageFilter.isShaderFilterSupported;

/// 测试钩子：强制用 `toImageSync`（true）/ `toImage`（false）；null = 按后端。用来核对两种做法的
/// 结果逐字节相同，以及在任何后端上测试链的切断（`test/render/v2/raster_api_equivalence_test.dart`）
@visibleForTesting
bool? debugUseSyncRaster;

/// 请求出一帧。app 启动时设成 `SchedulerBinding.instance.scheduleFrame`（`installGpuFrameHook`）；
/// 测试里不设。
///
/// 为什么需要：Skia 上已经释放的 `toImageSync` 纹理要到下一帧栅化时才真正回收（实测：没有新帧时
/// 2.7 GB 的纹理 20 秒都不回收，出一帧立刻回到 35 MB）。渲染常常发生在画面静止的时候（放大后的
/// 超清渲染、导出），所以切断一条够大的链之后主动请求一帧
void Function()? requestFrameForGpuCleanup;

int _unsettledPasses = 0;
int _chainBytes = 0;
int _releasedSinceFrame = 0;

/// 还没切断的中间纹理的累计字节数（测试用）
@visibleForTesting
int get debugChainBytes => _chainBytes;

/// [detachImage] 另存的次数（测试用）
@visibleForTesting
int debugDetachCount = 0;

/// [rasterizePass] 栅化过的 pass 数和像素数（测试、探针的计数断言用；只增不减，用差值）
@visibleForTesting
int debugPassCount = 0;
@visibleForTesting
int debugPassPixels = 0;

/// 性能脚本用的跟踪钩子（平时为 null）：每个 pass 从提交到 `await` 返回各报一次，光栅化器每次 [what] 以
/// `strokes` 开头另报一次（笔画数、draw 数、中间 pass 数）。时间是 `Timeline.now`（微秒，与 `FrameTiming` 同一个钟）。
/// 用来回答「某一帧之前提交了哪些工作」：Impeller 上 pass 返回时命令只是提交了，GPU 还没有执行，
/// 一口气提交的工作会堆在下一帧前面
void Function(String what, int startUs, int endUs, int width, int height)? debugPassTrace;

/// 把一个 pass 的 [picture] 栅格化成 [width]×[height] 的中间纹理
///
/// 节点分配渲染目标只能走这里，不自己选格式、不自己选 API（[_useSyncRaster]）。
///
/// `toImageSync`（Skia）有三个要处理的性质：
/// 1. 不等结果：返回时还没有栅化，栅化任务排在 raster 线程上。一口气录制一整条链的话，这些任务
///    全部排在帧的前面，期间不出帧（Windows 上连续的 512² 链最长帧 95–305 ms）。所以 pass 之后
///    [settlePass] 等它完成，帧可以插在 pass 之间（与 `toImage` 相同）：大的 pass
///    （[kSettleMinPixels]）和 [heavy] 的 pass 每个都等，其余小 pass 每 [kSettleEveryPasses] 个等一次。
/// 2. 栅化失败时不抛异常、只得到一张黑图：[settlePass] / [detachImage] 里检查，失败时抛
///    [ui.PictureRasterizationException]。
/// 3. 结果一直引用着生成它的绘制记录，记录里又引用着输入图：只要链尾的图还活着，整条链的纹理都
///    不释放（实测：150 个 2048² 的 pass 连成一串、每张用完就 dispose，只拿着最后一张，GPU 内存
///    2.7 GB = 全部 150 张）。所以累计到 [kChainBudgetBytes] 时把当前结果另存成独立的图
///    （[detachImage]，一次读回），把链切断；要留到这次渲染之后的图（最终结果、检查点、缓存）由
///    持有者自己 [detachImage]。
///
/// [heavy]：画面小但栅化贵的 pass（笔画光栅化），每个都等。
///
/// [deferred]：这个 pass 的结果只给同一个调用方紧接着的 pass 用（光栅化器里一笔的中间图），调用方
/// 保证后面有一个会等的 pass。**两个后端都用 `toImageSync`、不等它**：一笔的几个中间 pass 和最后
/// 那个 pass 连着栅化，中间不出帧（与 6b 之前「一笔画在一张图里」一样）。Impeller 上每个 pass 都
/// `toImage` 的话，每个多一次线程往返（2304FPN6DC：约 1.9 ms / pass，500 笔的预览级覆盖率 1.1 s →
/// 0.56 s，S10）。调用方的责任：
/// - 它栅化失败不会在这里报出来：后面那个 pass 等完之后用 [throwIfRasterizationFailed] 检查；
/// - 这里不切断链、不限制累计的字节数：攒多了用 [settleDeferredPass]
///
/// **按帧限量**（[GpuPacer]，只在 Impeller 上）：提交之前，积在 GPU 队列里的工作超过上限时先等它降下来；提交之后
/// 按 [cost]（不给时按面积估，[GpuPacer.passCost]）记账。`deferred` 的 pass 只记账、不等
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

/// 测试：对一个 `deferred` 的 pass 返回 true 时，这个 pass **真的**栅格化失败（不是模拟）：按引擎建不出渲染目标的
/// 尺寸栅格化（[_kUnrasterizableWidth] × 1——Skia 上超过最大纹理边长，引擎记下错误；Impeller 把超限的尺寸等比缩小，
/// 另一边缩成 0，渲染目标建不出来）。得到的图的标称尺寸因此不是这个 pass 的尺寸
@visibleForTesting
bool Function(int width, int height)? debugFailDeferredPass;

const int _kUnrasterizableWidth = 65536;

/// 测试正在让不等的 pass 栅格化失败（[debugFailDeferredPass]）：这时一个 pass 的结果的标称尺寸可以不是它的尺寸
bool get debugFailingDeferredPasses => debugFailDeferredPass != null;

const Symbol _kDeferredPassSink = #e4pixDeferredPassSink;

/// [body] 里（连同它等的那些调用）做出来的每一个 `deferred` 的 pass 的结果，各记一份在 [sink] 里（`clone`，归 [sink]
/// 的主人：查过栅格化失败之后释放）。
///
/// 为什么要记：这些图用完就被各自的主人释放了，而一张失败的图画进下一张时下一张并不失败——一串不等的 pass 里有没有
/// 失败的，只看最后一张看不出来，得把每一张都留到它的栅格化任务执行过、查过为止（[throwIfAnyRasterizationFailed]）。
/// 实时会话画每帧的补丁时用它。[sink] 为 null：这一段里不记（套在外面的那一层也不记）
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

/// [image] 的一份独立的副本（逐字节相同），不再引用生成它的绘制记录和输入图；[image] 被释放。
/// 要留到这次渲染之后的图都要经过这里（见 [rasterizePass] 第 3 条）。[image] 栅化失败时抛
/// [ui.PictureRasterizationException]。
///
/// `toImageSync` 的路径上的做法是 `Picture.toImage`（Skia 上读回 CPU，约 6.7 ms / MP）；dart:ui
/// 没有不读回的办法。`toImage` 的路径上图本来就是独立的、已经栅化完成，原样返回
Future<ui.Image> detachImage(ui.Image image) async {
  if (!_useSyncRaster) return image;
  debugDetachCount++;
  final recorder = ui.PictureRecorder();
  try {
    ui.Canvas(recorder).drawImage(image, ui.Offset.zero, ui.Paint()..blendMode = ui.BlendMode.src);
  } catch (_) {
    // [image] 的栅化任务已经执行过、失败了：引擎在录制时就报出来。照样释放它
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

/// 等一个 `deferred` 的 pass（[rasterizePass]）完成，并切断它前面的链；返回接着用的图（[image] 本身，
/// 或者它的一份独立的副本，这时 [image] 已经释放）。栅化失败时抛 [ui.PictureRasterizationException]。
/// 失败时 [image] 已经释放。之后可以检查（[throwIfRasterizationFailed]）并释放排在它前面的那些
/// deferred 的图，它们的纹理才会真正释放。
///
/// Skia 上是 [detachImage]（它的绘制记录引用着前面的图，只有另存才能切断）；Impeller 上图不带着
/// 输入，等它完成就够了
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

/// 等 [image]（`toImageSync` 的结果）栅化完成；栅化失败时抛 [ui.PictureRasterizationException]。
///
/// 做法：把它左上角的一个像素画进一张 1×1 的图并等那张图完成（raster 线程上的任务按顺序执行，
/// 那张图完成时 [image] 的栅化任务已经完成）。只取 1×1 的区域、不缩放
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

/// 不用的 sampler 绑定的 1×1 透明图。sampler 不能空着：Skia 上带着没绑定的 sampler 去画，进程直接
/// 崩溃。shader 在这种情况下不读它，内容无所谓。
///
/// 整个进程共用一张，不释放。同步创建（两个后端都用 `toImageSync`，不经过 [rasterizePass]）：它没有
/// 输入图，不会拖住别的纹理；调用方不用为了一张占位图多等一次（widget 测试的假时钟里异步建图完不成）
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

/// [image]（`toImageSync` 的结果）的栅化任务已经执行过、并且失败了的话，抛
/// [ui.PictureRasterizationException]。任务还没执行时查不出来：先等一个排在它后面的 pass
/// （[settlePass]、[detachImage]，或者 [rasterizePass] 里会等的那些）。
///
/// 做法：引擎在 `drawImage` 时报告这张图之前的栅化失败，所以往一个不用的画布上画一次。**只在 Skia 上管用**：
/// Impeller（引擎 3.44.1）不在 `drawImage` 时报，这里什么都查不出来；要在两个后端上都查出来用 [verifyDeferredPasses]
void throwIfRasterizationFailed(ui.Image image) => throwIfAnyRasterizationFailed([image]);

/// [throwIfRasterizationFailed] 对一批图：在同一张不用的画布上各画一次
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

/// `deferred` 的 pass（[rasterizePass]）的结果当作要留下来的图时，调用方得自己等它们的栅格化任务执行过、再查失败
/// （[verifyDeferredPasses]）：`toImage` 的路径（Impeller）上 [detachImage] 原样返回、不等也不查。
/// false = `toImageSync` 的路径（Skia）：留下来的图都经过 [detachImage]，它等过排在前面的任务、也查过那一张自己，
/// 画进它的图这时可以直接查（[throwIfAnyRasterizationFailed]）
bool get deferredResultsNeedMark => !_useSyncRaster;

/// 另存（[detachImage]）不花钱：Impeller 上 `toImage` 的结果本来就是独立的图，另存原样返回；Skia 上另存要读回 CPU
/// （约 6.7 ms / MP）
bool get detachIsFree => !_useSyncRaster;

/// 不等的 pass 的结果栅格化失败了：[verifyDeferredPasses] 在 Impeller 上查出来的（[count] 张没有纹理）。Skia 上是引擎
/// 自己抛的 [ui.PictureRasterizationException]；两种一起认用 [isRasterizationFailure]
class DeferredPassFailed implements Exception {
  final int count;
  const DeferredPassFailed(this.count);

  @override
  String toString() => 'DeferredPassFailed: $count deferred pass result(s) failed to rasterize (no texture)';
}

/// [e] 是「图栅格化失败」：引擎报的，或者 [verifyDeferredPasses] 查出来的
bool isRasterizationFailure(Object? e) => e is ui.PictureRasterizationException || e is DeferredPassFailed;

/// [images]（`deferred` 的 pass 的结果）里有没有栅格化失败的：等它们的栅格化任务执行过，查。都好：null；有失败的、
/// 或者这次核对自己出错：那个错误作为结果交出来（不抛：没有人等的 future 出错会成为未处理的异常）。**不必等它**：
/// 调用方可以接着做别的，它完成时再处理（实时会话涂抹中定底图时这样做）；[images] 要留到它完成。
///
/// 两个后端的查法不同（引擎 3.44.1）：
/// - **Skia**：引擎记下失败，`Canvas.drawImage*` 录制时报出来。排一个标记在已经交给栅格线程的任务后面（[rasterMark]），
///   它完成之后各画一次（[throwIfAnyRasterizationFailed]）。
/// - **Impeller**：`DlDeferredImageGPUImpeller` 也记下了失败，但没有把它交出来（没有重写 `DlImage::get_error`），
///   `drawImage` 不报——[throwIfRasterizationFailed] 在 Impeller 上查不出任何东西（手机上核对过）。失败的图没有纹理，
///   画它等于没画（画进去的那一张也不失败）。所以用一张探针图：每张图取一个纹素画进探针图的一个像素，套一个常数的
///   颜色矩阵（有纹理 → 不透明，不管内容），读回探针图，alpha 是 0 的那一张失败了。代价是一次读回（2304FPN6DC 空闲时
///   3–15 ms，与查几张关系不大；只等一个标记是 0.3–1.4 ms）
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

/// [verifyDeferredPasses] 的探针图一行放几张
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
    // 行优先：一行放满 [_kProbeColumns] 张才换行，第 i 张就是第 i 个像素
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

/// 排在已经交给栅格线程的任务后面的一个标记（一张 1×1 的空图）：它完成时，在它之前交出去的 `deferred` 的 pass 都
/// 执行过了。Skia 上这时 [throwIfRasterizationFailed] 查得出它们有没有失败（Impeller 上查不出，见
/// [verifyDeferredPasses]）。
///
/// 标记自己出错时不抛，把错误作为结果交出来（没有人等的 future 出错会成为未处理的异常）；正常完成是 null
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
