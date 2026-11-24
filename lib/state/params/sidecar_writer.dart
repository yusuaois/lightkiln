import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/constants/app_info.dart';
import '../../core/document/document.dart';
import '../../core/models/tethered_shot.dart';
import '../../persistence/codec_v2/sidecar_v2.dart';
import '../../persistence/codec_v2/sidecar_v2_io.dart';
import '../../persistence/sidecar_envelope.dart';
import '../../services/image/source_probe.dart';
import '../../utils/debouncer.dart';
import '../../services/export/sidecar_service.dart';
import '../providers.dart';

/// 一次写入的内容：发出请求时这张图的文档、星级、旗标
class SidecarWriteRequest {
  /// null：这张图还没有文档（没有编辑、没打开过），写入时按探测到的网格建一份原始文档
  final EditDocument? document;
  final int rating;
  final ShotFlag flag;
  const SidecarWriteRequest(this.document, this.rating, this.flag);
  SidecarWriteRequest.of(TetheredShot shot)
    : this(shot.document, shot.rating, shot.flag);
}

/// 读到的 sidecar 内容（v1 已在内存里迁移成 v2）
class LoadedSidecar {
  final EditDocument document;
  final int rating;
  final ShotFlag flag;

  /// sidecar 记录的 S0 宽高与这张图不符（Q8）：只读打开，提供「按比例重映射」
  final bool sourceMismatch;
  const LoadedSidecar(
    this.document,
    this.rating,
    this.flag, {
    this.sourceMismatch = false,
  });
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

  /// sidecar 记录的 S0 宽高与这张图不符（Q8）：只读，不写入，等用户「按比例重映射」
  final bool sourceMismatch;
  const SidecarLoaded(this.fingerprint, {this.sourceMismatch = false});
  @override
  SidecarFingerprint? get expected => sourceMismatch ? null : fingerprint;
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
/// 5c 起读写 v2（`SidecarV2Io`）：v1 文件在内存里迁移，第一次写入前备份成 `.v1.bak`；
/// §3.5.9 的保证不变（读取状态跟着图走、写入前核对指纹、读不出的原文件不覆盖不删除）。
/// 写入只由用户的修改触发（文档提交、改星级 / 旗标、同步设置），切图不写。删除只会发生在
/// 「已读到」之后、用户把编辑改回默认时
class SidecarSyncNotifier extends Notifier<Map<String, SidecarStatus>> {
  late final _writer = SidecarWriter(_write);
  Future<void>? _catchUp;

  /// 读到的文件（带着读不懂的顶层键、资产条目和 writer）：写入时以它为底，换上文档、星级、旗标
  final _files = <String, SidecarV2>{};

  /// 到现在为止没写成的次数（写失败、对不上、读不出源图尺寸）：[flushAll] 用它回答「这一次是不是都写成了」
  int _writeProblems = 0;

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

  void _set(String path, SidecarStatus status) {
    state = {...state, path: status};
    if (ref.read(activeShotPathProvider) == path) {
      ref.read(documentProvider.notifier).refreshReadOnly();
    }
  }

  /// 导入时读 sidecar 并记下状态。sidecar 关闭时不读（「未读」）；不存在、读取失败时返回
  /// null（读取失败的图记为失败状态，修改不会写回）。v1 文件需要源图网格才能迁移：只有文件
  /// 存在时才探测（[SourceProbe]），不带 sidecar 的图导入时不碰原图
  Future<LoadedSidecar?> load(String path) async {
    // 开关的偏好是异步读回来的，读完之前是默认值「开」（S8 B5）
    await ref.read(sidecarEnabledProvider.notifier).loaded;
    if (!ref.mounted) return null;
    if (!ref.read(sidecarEnabledProvider)) {
      _set(path, const SidecarNotLoaded());
      return null;
    }
    // 同一路径还有没写完的（例如移除后又导入）：先写完再读
    await _writer.flush(path, runPending: true);
    _files.remove(path);
    final exists = await File(SidecarV2Io.sidecarPath(path)).exists();
    if (!ref.mounted) return null;
    if (!exists) {
      _set(path, const SidecarAbsent());
      return null;
    }
    final source = await SourceProbe.of(path);
    if (!ref.mounted) return null;
    final r = source == null
        ? const SidecarV2Failed(SidecarReadFailure.unreadable, '读不出源图尺寸')
        : await SidecarV2Io.read(path, source: source);
    if (!ref.mounted) return null;
    switch (r) {
      case SidecarV2Absent():
        _set(path, const SidecarAbsent());
        return null;
      case SidecarV2Failed(:final failure, :final detail, :final fingerprint):
        SidecarService.reportReadFailure(
          path,
          failure,
          detail,
          fingerprint: fingerprint,
        );
        _set(path, SidecarLoadFailed(failure, fingerprint: fingerprint));
        return null;
      case SidecarV2Loaded(:final file, :final fingerprint):
        if (r.unknowns.isNotEmpty) {
          debugPrint('[Sidecar] $path：读不懂的项原样保留 ${r.unknowns}');
        }
        if (r.sourceMismatch) {
          debugPrint(
            '[Sidecar] $path：记录的源图 ${file.document.source} 与 $source 不符，只读',
          );
        }
        _files[path] = file;
        _set(
          path,
          SidecarLoaded(fingerprint, sourceMismatch: r.sourceMismatch),
        );
        return LoadedSidecar(
          file.document,
          file.rating,
          file.flag,
          sourceMismatch: r.sourceMismatch,
        );
    }
  }

  /// 用户改了编辑：防抖写入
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
    var doc = r.document;
    if (doc == null) {
      final source = await SourceProbe.of(path);
      if (source == null) {
        _writeProblems++;
        SidecarService.reportWrite(
          path,
          const SidecarWriteFailed('读不出源图尺寸，无法写入'),
        );
        return;
      }
      doc = EditDocument.original(source);
    }
    final base = _files[path];
    final file =
        base?.copyWith(document: doc, rating: r.rating, flag: r.flag) ??
        SidecarV2(document: doc, rating: r.rating, flag: r.flag);
    final result = await SidecarV2Io.write(
      path,
      file,
      expected: expected,
      writer: sidecarWriter(app: await AppInfo.version()),
    );
    SidecarService.reportWrite(path, result);
    if (result is SidecarWriteFailed || result is SidecarWriteConflict) _writeProblems++;
    if (!ref.mounted) return;
    switch (result) {
      case SidecarWritten(:final fingerprint):
        _files[path] = file;
        _set(path, SidecarLoaded(fingerprint));
      case SidecarDeleted():
        _files.remove(path);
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

  /// 「按比例重映射」（Q8）：sidecar 记录的源图网格与这张图不符时，把文档里的空间数据按比例换到
  /// 这张图的网格上（[EditDocument.retarget]），先把现在的文件备份成 `.v2.bak`，再写入。
  /// 返回换好的文档（写入被拒绝或失败时为 null）
  Future<EditDocument?> remapToSource(String path, SourceInfo actual) async {
    final status = statusOf(path);
    if (status is! SidecarLoaded || !status.sourceMismatch) return null;
    final shot = ref.read(shotsNotifierProvider.notifier).shotByPath(path);
    final doc = shot?.document;
    if (shot == null || doc == null) return null;
    final remapped = doc.retarget(actual);
    final base = _files[path];
    final file =
        base?.copyWith(document: remapped, rating: shot.rating, flag: shot.flag) ??
        SidecarV2(document: remapped, rating: shot.rating, flag: shot.flag);
    try {
      await SidecarEnvelope.backupOnce(
        SidecarV2Io.sidecarPath(path),
        kSidecarV2Version,
      );
    } catch (e) {
      SidecarService.reportWrite(path, SidecarWriteFailed('备份失败：$e'));
      return null;
    }
    final result = await SidecarV2Io.write(
      path,
      file,
      expected: status.fingerprint,
      writer: sidecarWriter(app: await AppInfo.version()),
    );
    SidecarService.reportWrite(path, result);
    if (!ref.mounted) return null;
    switch (result) {
      case SidecarWritten(:final fingerprint):
        _files[path] = file;
        _set(path, SidecarLoaded(fingerprint));
        ref
            .read(shotsNotifierProvider.notifier)
            .applySidecar(path, remapped, shot.rating, shot.flag);
        if (ref.read(activeShotPathProvider) == path) {
          ref.read(documentProvider.notifier).applyLoaded(remapped);
        }
        return remapped;
      case SidecarWriteConflict(:final found):
        _set(
          path,
          SidecarConflict(
            found.isAbsent
                ? SidecarConflictKind.removedOnDisk
                : SidecarConflictKind.changedOnDisk,
          ),
        );
        return null;
      default:
        return null;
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
    final result = await SidecarV2Io.discardUnreadable(
      path,
      expected: status.fingerprint!,
    );
    SidecarService.reportWrite(path, result);
    if (!ref.mounted) return;
    switch (result) {
      case SidecarDiscarded():
        _files.remove(path);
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
        _applyAbsent(path);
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
          !shot.hasEdits && shot.rating == 0 && shot.flag == ShotFlag.none;
      if (untouched) {
        _apply(path, data!);
      } else {
        _set(path, const SidecarConflict(SidecarConflictKind.editedWhileOff));
        SidecarService.reportConflict(path, SidecarConflictKind.editedWhileOff);
      }
    }
  }

  void _apply(String path, LoadedSidecar data) {
    ref
        .read(shotsNotifierProvider.notifier)
        .applySidecar(path, data.document, data.rating, data.flag);
    if (ref.read(activeShotPathProvider) == path) {
      ref.read(documentProvider.notifier).applyLoaded(data.document);
    }
  }

  void _applyAbsent(String path) {
    ref
        .read(shotsNotifierProvider.notifier)
        .applySidecar(path, null, 0, ShotFlag.none);
    if (ref.read(activeShotPathProvider) == path) {
      ref.read(documentProvider.notifier).applyLoaded(null);
    }
  }

  /// 把等着的保存立即写盘（防抖中的立即开始，不等那 500 ms），等全部写完。应用进后台、确认退出时用
  /// （`AppExitGuard`）：进了后台的进程随时可能被冻结或杀掉，退出之后更不会再写。
  ///
  /// 返回这一次里是不是都写成了（没有等着的保存也算）。没写成的照平时的规则已经报过
  /// （[SidecarService.notices]，界面上是提示条）；本来就不写的图（读取失败、对不上、只读）不算
  Future<bool> flushAll() async {
    final before = _writeProblems;
    await _writer.flushAll();
    return _writeProblems == before;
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
