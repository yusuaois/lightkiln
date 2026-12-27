import 'dart:async';
import 'dart:collection';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';

import '../../native/raw_bridge.dart';
import '../../render/source_pixels.dart';

/// 一次全尺寸解码的结果：8 位 sRGB 的像素（在原生内存里，归调用方：用完 `release`）和元数据
typedef RawFullDecoded = ({SourcePixels pixels, RawMetadata metadata});

/// 全尺寸解码的名额（阶段 6 审查的收尾，第 6 项；2026-11-23 的决定）。
///
/// 一次全尺寸解码的峰值是每像素 16 字节（6100 万像素约 1 GB）。**Android 上全进程同一时刻只有一次在解**：
/// `ImageNotifier`（打开、取回像素、换 AHD）和导出（`Exporter.exportDocument`）共用这一个名额，都从
/// [RawFullDecoder.decode] 进来。原来只有 `ImageNotifier` 自己的几次解码互相等（`_decodesStopped`），导出的那一次
/// 不在里面：开始导出之后翻图、或者停在一张从解码缓存取回的 RAW 上，两次解码就叠在一起。规则：
/// - 先来先得，排队等前一次**在原生侧返回**（解完，或者取消生效、内存已经放掉）；
/// - **空闲的解码**（[idle]：从解码缓存取回的 RAW 在空闲时把像素解回来，还没有人要用）让别人：有人在解或在等时
///   它不开始（调用方先看 [busy]；轮到它时后面有人在等，也让出去）；它正在解的时候导出来了（`preemptsIdle`），
///   它被取消（`onPreempt`）。被让掉的以 [RawDecodeCancelled] 结束，调用方回去重新等空闲；
/// - 用户确实要用的（打开一张图、放大时要像素）不让，也不抢：等前面的解完。
/// 桌面不限制（[enabled] 为 false：直接解）
class RawDecodeSlot {
  RawDecodeSlot._();
  static final instance = RawDecodeSlot._();

  /// 只在 Android 上限制。按 `Platform.isAndroid`，不按 `defaultTargetPlatform`（flutter_test 里它是 android，
  /// §3.5.27 第 1 条）。测试可以改
  static bool enabled = Platform.isAndroid;

  _Waiter? _holder;
  final _queue = Queue<_Waiter>();

  /// 有人在解或者在等（[enabled] 时）。空闲的解码看到它就不开始
  bool get busy => enabled && (_holder != null || _queue.isNotEmpty);

  /// 占着名额跑 [body]。[idle]：这一次现在是不是空闲的解码（可以随时变：用户放大了，它就不再是）；
  /// [onPreempt]：它是空闲的、而 [preemptsIdle] 的请求来了时调用（取消自己的解码）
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
      // 空闲的这一次轮到了，后面却有人在等：让给他们
      if ((idle?.call() ?? false) && _queue.isNotEmpty) throw const RawDecodeCancelled();
      return await body();
    } finally {
      // 直接交给下一个（中间不留「没有人占着」的空档：这时进来的请求会以为名额空着）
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

/// 一次全尺寸解码（排队中或者进行中）
final class RawFullDecodeJob {
  RawFullDecodeJob._();

  /// 解出来的像素和元数据；被取消（[cancel]、被导出让掉）时以 [RawDecodeCancelled] 结束
  late final Future<RawFullDecoded> result;

  bool _cancelled = false;
  void Function()? _cancelRunning;

  bool get isCancelled => _cancelled;

  /// 取消：还在排队的不再开始；正在解的在原生侧的下一个检查点结束（内存都放掉）。可以调多次
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    _cancelRunning?.call();
  }
}

/// RAW 的全尺寸解码（8 位 sRGB，像素留在原生内存里）的唯一入口：经过 [RawDecodeSlot]
abstract final class RawFullDecoder {
  /// 测试用：代替原生的解码（主机测试里没有原生库）。返回结果和「请求取消」的函数；被取消时结果以
  /// [RawDecodeCancelled] 结束
  @visibleForTesting
  static ({Future<RawFullDecoded> result, void Function() cancel}) Function(String path, {required bool ahd})?
  debugDecode;

  /// 解码 [path]（[ahd]：去马赛克用 AHD，否则 PPG）。[idle]、[preemptsIdle] 见 [RawDecodeSlot]
  static RawFullDecodeJob decode(
    String path, {
    required bool ahd,
    bool Function()? idle,
    bool preemptsIdle = false,
  }) {
    final job = RawFullDecodeJob._();
    job.result = RawDecodeSlot.instance.run(
      () async {
        // 排队的时候被取消了：不开始
        if (job._cancelled) throw const RawDecodeCancelled();
        final RawFullDecoded r;
        try {
          r = await _decode(job, path, ahd);
        } finally {
          job._cancelRunning = null;
        }
        if (job._cancelled) {
          // 解完了才轮到取消：结果一样不会再用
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
      // 原生侧返回了（解完、出错或者取消生效）：令牌可以放了
      job._cancelRunning = null;
      cancel.dispose();
    }
    if (raw.metadata.wide) {
      // 还不会显示它
      SourcePixels.adopt(raw.address, raw.width * 2, raw.height, free: RawBridge.freePixels).release();
      throw RawUnsupportedCompressionException('floating point DNG');
    }
    return (
      pixels: SourcePixels.adopt(raw.address, raw.width, raw.height, free: RawBridge.freePixels),
      metadata: raw.metadata,
    );
  }
}
