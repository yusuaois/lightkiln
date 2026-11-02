import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/models/adjustment_params.dart';
import '../../core/models/tethered_shot.dart';
import '../../utils/debouncer.dart';
import '../../services/export/sidecar_service.dart';
import '../providers.dart';

/// 一次写入的内容：发出请求时这张图的参数、星级、旗标
class SidecarWriteRequest {
  final AdjustmentParams params;
  final int rating;
  final ShotFlag flag;
  const SidecarWriteRequest(this.params, this.rating, this.flag);
  SidecarWriteRequest.of(TetheredShot shot)
    : this(shot.params, shot.rating, shot.flag);
}

/// sidecar 写入调度：参数变化防抖；同一路径同时只有一次写入在进行，
/// 进行中又来的请求只保留最新的一个，等当前写入完成后再写一次。
/// 每一次写入由 [_write] 完成（[SidecarSyncNotifier] 在里面检查状态、带上指纹）。
class SidecarWriter {
  SidecarWriter(this._write);

  final Future<void> Function(String rawPath, SidecarWriteRequest request)
  _write;
  final _debouncer = KeyedDebouncer<String>(const Duration(milliseconds: 500));
  final _inFlight = <String, Future<void>>{};
  final _pending = <String, SidecarWriteRequest>{};

  /// 防抖写入（参数变化用）
  void schedule(String rawPath, SidecarWriteRequest request) =>
      _debouncer.schedule(rawPath, () => _enqueue(rawPath, request));

  /// 立即写（星标/旗标即时）
  void writeNow(String rawPath, SidecarWriteRequest request) =>
      _debouncer.runNow(rawPath, () => _enqueue(rawPath, request));

  /// 丢掉 [rawPath] 还没开始的写入（防抖中的和排队的）
  void cancel(String rawPath) {
    _debouncer.cancel(rawPath);
    _pending.remove(rawPath);
  }

  /// 等 [rawPath] 当前的写入（包括排在后面的那一次）完成。
  /// [runPending] 时先让防抖中的写入立即开始
  Future<void> flush(String rawPath, {bool runPending = false}) async {
    if (runPending) _debouncer.runPending(rawPath);
    for (
      var running = _inFlight[rawPath];
      running != null;
      running = _inFlight[rawPath]
    ) {
      await running;
    }
  }

  /// 让所有防抖中的写入立即开始，等全部完成
  Future<void> flushAll() async {
    _debouncer.runAllPending();
    while (_inFlight.isNotEmpty) {
      await Future.wait(_inFlight.values.toList());
    }
  }

  void _enqueue(String rawPath, SidecarWriteRequest request) {
    if (_inFlight.containsKey(rawPath)) {
      _pending[rawPath] = request;
      return;
    }
    _inFlight[rawPath] = _drain(rawPath, request);
  }

  Future<void> _drain(String rawPath, SidecarWriteRequest first) async {
    SidecarWriteRequest? next = first;
    try {
      while (next != null) {
        await _write(rawPath, next);
        next = _pending.remove(rawPath);
      }
    } finally {
      _inFlight.remove(rawPath);
    }
  }

  void dispose() => _debouncer.dispose();
}

/// 一张图的 sidecar 状态。只有「已读到」和「确认不存在」的图允许写入
sealed class SidecarStatus {
  const SidecarStatus();

  /// 允许写入时，写入前磁盘上应有的指纹；不允许写入时为 null
  SidecarFingerprint? get expected => null;

  /// 修改不会保存，需要用户重新读取
  bool get blocked => false;
}

/// 未读：导入时 sidecar 是关闭的，打开时补读
final class SidecarNotLoaded extends SidecarStatus {
  const SidecarNotLoaded();
}

/// 确认不存在
final class SidecarAbsent extends SidecarStatus {
  const SidecarAbsent();
  @override
  SidecarFingerprint get expected => SidecarFingerprint.absent;
}

/// 已读到
final class SidecarLoaded extends SidecarStatus {
  final SidecarFingerprint fingerprint;
  const SidecarLoaded(this.fingerprint);
  @override
  SidecarFingerprint get expected => fingerprint;
}

/// 读取失败：不当作中性参数，不写入、不删除，等用户重新读取
final class SidecarLoadFailed extends SidecarStatus {
  final SidecarReadFailure failure;

  /// 读不懂的那份文件的指纹（暂时读不出时为 null）
  final SidecarFingerprint? fingerprint;
  const SidecarLoadFailed(this.failure, {this.fingerprint});
  @override
  bool get blocked => true;

  /// 内容读不懂（损坏）：用户可以放弃它重新开始（[SidecarSyncNotifier.discardCorrupt]）
  bool get canDiscard => failure.canDiscard && fingerprint != null;
}

/// 磁盘上的 sidecar 与这张图对不上（读之后出现、被修改或被删除；或 sidecar
/// 关闭期间改过、磁盘上也有编辑）：不覆盖、不删除，等用户重新读取
final class SidecarConflict extends SidecarStatus {
  final SidecarConflictKind kind;
  const SidecarConflict(this.kind);
  @override
  bool get blocked => true;
}

/// 每张图的 sidecar 状态（路径 → 状态），以及读、写、重新读取的唯一入口。
///
/// 写入只由用户的修改触发（[CurrentParamsNotifier.update]、改星级 / 旗标、
/// 同步设置），切图不写。删除只会发生在「已读到」之后、用户把参数改回默认时。
class SidecarSyncNotifier extends Notifier<Map<String, SidecarStatus>> {
  late final _writer = SidecarWriter(_write);
  Future<void>? _catchUp;

  @override
  Map<String, SidecarStatus> build() {
    ref.onDispose(_writer.dispose);
    ref.listen<bool>(sidecarEnabledProvider, (prev, next) {
      if (prev == false && next) _catchUp = _loadNotLoaded();
    });
    return const {};
  }

  SidecarStatus statusOf(String path) =>
      state[path] ?? const SidecarNotLoaded();

  void _set(String path, SidecarStatus status) =>
      state = {...state, path: status};

  /// 导入时读 sidecar 并记下状态。sidecar 关闭时不读（「未读」）；不存在时
  /// 返回 null；读取失败时返回 [SidecarData.failed]（中性参数，不会写回）
  Future<SidecarData?> load(String path) async {
    // 开关的偏好是异步读回来的，读完之前是默认值「开」（S8 B5）
    await ref.read(sidecarEnabledProvider.notifier).loaded;
    if (!ref.mounted) return null;
    if (!ref.read(sidecarEnabledProvider)) {
      _set(path, const SidecarNotLoaded());
      return null;
    }
    // 同一路径还有没写完的（例如移除后又导入）：先写完再读
    await _writer.flush(path, runPending: true);
    final data = await SidecarService.read(path);
    if (!ref.mounted) return data;
    _set(path, switch (data) {
      null => const SidecarAbsent(),
      SidecarData(:final failure?, :final fingerprint) => SidecarLoadFailed(
        failure,
        fingerprint: fingerprint,
      ),
      SidecarData(:final fingerprint) => SidecarLoaded(fingerprint!),
    });
    return data;
  }

  /// 用户改了参数：防抖写入
  void schedule(String path) => _request(path, now: false);

  /// 用户改了星级 / 旗标、同步了设置：立即写入
  void saveNow(String path) => _request(path, now: true);

  void _request(String path, {required bool now}) {
    if (!ref.read(sidecarEnabledProvider)) return;
    final shot = ref.read(shotsNotifierProvider.notifier).shotByPath(path);
    if (shot == null) return;
    final request = SidecarWriteRequest.of(shot);
    if (now) {
      _writer.writeNow(path, request);
    } else {
      _writer.schedule(path, request);
    }
  }

  Future<void> _write(String path, SidecarWriteRequest r) async {
    final status = statusOf(path);
    final expected = status.expected;
    if (expected == null) {
      debugPrint('[Sidecar] 不写入 $path：${status.runtimeType}');
      return;
    }
    final result = await SidecarService.write(
      path,
      params: r.params,
      rating: r.rating,
      flag: r.flag,
      expected: expected,
    );
    if (!ref.mounted) return;
    switch (result) {
      case SidecarWritten(:final fingerprint):
        _set(path, SidecarLoaded(fingerprint));
      case SidecarDeleted():
        _set(path, const SidecarAbsent());
      case SidecarWriteConflict(:final found):
        _writer.cancel(path);
        _set(
          path,
          SidecarConflict(
            found.isAbsent
                ? SidecarConflictKind.removedOnDisk
                : SidecarConflictKind.changedOnDisk,
          ),
        );
      case SidecarWriteFailed() || SidecarWriteSkipped() || SidecarDiscarded():
        break;
    }
  }

  /// 放弃损坏的 sidecar（只对内容读不懂的文件）：原文件改名为 `.corrupt-<时间戳>`
  /// 保留，这张图从此按「没有 sidecar」正常保存，内存里现在的修改立即写入。
  /// 文件在读失败之后变了（例如已经修好）时不动它，记为对不上
  Future<void> discardCorrupt(String path) async {
    if (!ref.read(sidecarEnabledProvider)) return;
    final status = statusOf(path);
    if (status is! SidecarLoadFailed || !status.canDiscard) return;
    _writer.cancel(path);
    await _writer.flush(path);
    final result = await SidecarService.discardUnreadable(
      path,
      expected: status.fingerprint!,
    );
    if (!ref.mounted) return;
    switch (result) {
      case SidecarDiscarded():
        _set(path, const SidecarAbsent());
        saveNow(path);
      case SidecarWriteConflict(:final found):
        _set(
          path,
          SidecarConflict(
            found.isAbsent
                ? SidecarConflictKind.removedOnDisk
                : SidecarConflictKind.changedOnDisk,
          ),
        );
      default:
        break;
    }
  }

  /// 重新读取（读取失败、对不上时由用户触发）：丢掉还没写的修改，以磁盘为准。
  /// 仍然读不出时保持原样
  Future<void> reload(String path) async {
    if (!ref.read(sidecarEnabledProvider)) return;
    _writer.cancel(path);
    await _writer.flush(path);
    final data = await load(path);
    if (!ref.mounted) return;
    switch (statusOf(path)) {
      case SidecarLoaded():
        _apply(path, data!);
      case SidecarAbsent():
        _apply(
          path,
          const SidecarData(
            params: AdjustmentParams.neutral,
            rating: 0,
            flag: ShotFlag.none,
          ),
        );
      default:
        break;
    }
  }

  /// 打开 sidecar 时补读导入时没读的图。没改过的图以磁盘为准；sidecar 关闭
  /// 期间改过、磁盘上也有编辑的图两边都不覆盖，记为对不上并提示
  Future<void> _loadNotLoaded() async {
    final shots = ref.read(shotsNotifierProvider.notifier);
    final paths = [
      for (final e in state.entries)
        if (e.value is SidecarNotLoaded && shots.shotByPath(e.key) != null)
          e.key,
    ];
    for (final path in paths) {
      final data = await load(path);
      if (!ref.mounted) return;
      final shot = shots.shotByPath(path);
      if (shot == null || statusOf(path) is! SidecarLoaded) continue;
      final untouched =
          shot.params == AdjustmentParams.neutral &&
          shot.rating == 0 &&
          shot.flag == ShotFlag.none;
      if (untouched) {
        _apply(path, data!);
      } else {
        _set(path, const SidecarConflict(SidecarConflictKind.editedWhileOff));
        SidecarService.reportConflict(path, SidecarConflictKind.editedWhileOff);
      }
    }
  }

  void _apply(String path, SidecarData data) {
    ref
        .read(shotsNotifierProvider.notifier)
        .applySidecar(path, data.params, data.rating, data.flag);
    if (ref.read(activeShotPathProvider) == path) {
      ref.read(currentParamsNotifierProvider.notifier).applyLoaded(data.params);
    }
  }

  /// 等补读和所有写入完成（防抖中的立即开始）
  @visibleForTesting
  Future<void> settle() async {
    await _catchUp;
    await _writer.flushAll();
  }
}

final sidecarSyncProvider =
    NotifierProvider<SidecarSyncNotifier, Map<String, SidecarStatus>>(
      SidecarSyncNotifier.new,
    );

/// sidecar 读写中需要提示用户的问题（读不出、写失败、原文件被改名、对不上）
final sidecarNoticesProvider = StreamProvider<SidecarNotice>(
  (ref) => SidecarService.notices,
);
