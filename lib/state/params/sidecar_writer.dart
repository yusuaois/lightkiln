import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/models/adjustment_params.dart';
import '../../core/models/tethered_shot.dart';
import '../../utils/debouncer.dart';
import '../../services/export/sidecar_service.dart';

class _WriteRequest {
  final AdjustmentParams params;
  final int rating;
  final ShotFlag flag;
  const _WriteRequest(this.params, this.rating, this.flag);
}

/// sidecar 写入调度：参数变化防抖；同一路径同时只有一次写入在进行，
/// 进行中又来的请求只保留最新的一个，等当前写入完成后再写一次。
/// 编码和文件读写在 isolate 里（[SidecarService.write]）。
class SidecarWriter {
  final _debouncer = KeyedDebouncer<String>(const Duration(milliseconds: 500));
  final _inFlight = <String, Future<void>>{};
  final _pending = <String, _WriteRequest>{};

  /// 防抖写入（参数变化用）
  void schedule(
    String rawPath,
    AdjustmentParams params,
    int rating,
    ShotFlag flag,
  ) {
    _debouncer.schedule(
      rawPath,
      () => _enqueue(rawPath, _WriteRequest(params, rating, flag)),
    );
  }

  /// 立即写（星标/旗标即时）
  void writeNow(
    String rawPath,
    AdjustmentParams params,
    int rating,
    ShotFlag flag,
  ) {
    _debouncer.runNow(
      rawPath,
      () => _enqueue(rawPath, _WriteRequest(params, rating, flag)),
    );
  }

  /// 等 [rawPath] 当前的写入（包括排在后面的那一次）完成
  Future<void> flush(String rawPath) async {
    for (
      var running = _inFlight[rawPath];
      running != null;
      running = _inFlight[rawPath]
    ) {
      await running;
    }
  }

  void _enqueue(String rawPath, _WriteRequest request) {
    if (_inFlight.containsKey(rawPath)) {
      _pending[rawPath] = request;
      return;
    }
    _inFlight[rawPath] = _drain(rawPath, request);
  }

  Future<void> _drain(String rawPath, _WriteRequest first) async {
    _WriteRequest? next = first;
    try {
      while (next != null) {
        // 失败由 SidecarService 记日志并发出提示（sidecarNoticesProvider）
        await SidecarService.write(
          rawPath,
          params: next.params,
          rating: next.rating,
          flag: next.flag,
        );
        next = _pending.remove(rawPath);
      }
    } finally {
      _inFlight.remove(rawPath);
    }
  }

  void dispose() => _debouncer.dispose();
}

final sidecarWriterProvider = Provider<SidecarWriter>((ref) {
  final w = SidecarWriter();
  ref.onDispose(w.dispose);
  return w;
});

/// sidecar 读写中需要提示用户的问题（读不出、写失败、原文件被改名）
final sidecarNoticesProvider = StreamProvider<SidecarNotice>(
  (ref) => SidecarService.notices,
);
