import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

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

/// sidecar 写入调度：参数变化防抖；同时最多写 [maxConcurrent] 张，别的排队，每张只留最新的一个请求。
/// 名额只管不同的照片：同一张的下一次总是等它自己的上一次写完（两次同时写都对得上指纹，后落盘的可能是旧的）。
/// 每一次写入由 [_write] 完成（[SidecarSyncNotifier] 在里面检查状态、带上指纹）；它抛错时交给 [onError]，
/// 排在后面的照写
class SidecarWriter {
  SidecarWriter(this._write, {this.first, this.onError, this.onIdle});

  static const maxConcurrent = 4;

  final Future<void> Function(String rawPath, SidecarWriteRequest request) _write;

  /// 名额空出来时先写哪一张（它在排队的话）
  final String? Function()? first;
  final void Function(String rawPath, Object error)? onError;

  /// 在写的、排队的都写完了
  final void Function()? onIdle;

  final _debouncer = KeyedDebouncer<String>(const Duration(milliseconds: 500));

  /// 等名额的，和等自己上一次写完的；先来的在前
  final _queue = <String, SidecarWriteRequest>{};
  final _writing = <String>{};

  /// 等着「有一张写完、或者排队的被取消」的
  final _waiters = <Completer<void>>[];

  /// [rawPath] 还有没写完的：在防抖、在排队，或者正在写
  bool isWaiting(String rawPath) =>
      _debouncer.contains(rawPath) || _queue.containsKey(rawPath) || _writing.contains(rawPath);

  /// 防抖写入（参数变化用）。[delay] 不给就是 500 ms。同一张后来的请求顶掉先来的，不管各自等多久：
  /// 内容在请求的那一刻就拍下了，分开等的话旧的会后写
  void schedule(String rawPath, SidecarWriteRequest request, {Duration? delay}) =>
      _debouncer.schedule(rawPath, () => _enqueue(rawPath, request), delay: delay);

  /// 立即写（星标/旗标即时）
  void writeNow(String rawPath, SidecarWriteRequest request) =>
      _debouncer.runNow(rawPath, () => _enqueue(rawPath, request));

  /// 丢掉 [rawPath] 还没开始的写入（防抖中的和排队的）
  void cancel(String rawPath) {
    _debouncer.cancel(rawPath);
    if (_queue.remove(rawPath) != null) _notifyChanged();
  }

  /// 等 [rawPath] 当前的写入（包括排在后面的那一次）完成。
  /// [runPending] 时先让防抖中的写入立即开始
  Future<void> flush(String rawPath, {bool runPending = false}) async {
    if (runPending) _debouncer.runPending(rawPath);
    while (_queue.containsKey(rawPath) || _writing.contains(rawPath)) {
      await _nextChange();
    }
  }

  /// 让所有防抖中的写入立即开始，等全部完成（等的时候又来的也算）。写入抛错时不跟着抛
  Future<void> flushAll() async {
    for (;;) {
      _debouncer.runAllPending();
      if (_queue.isEmpty && _writing.isEmpty) return;
      await _nextChange();
    }
  }

  void _enqueue(String rawPath, SidecarWriteRequest request) {
    _queue[rawPath] = request;
    _startNext();
  }

  void _startNext() {
    while (_writing.length < maxConcurrent) {
      bool ready(String path) => _queue.containsKey(path) && !_writing.contains(path);
      final preferred = first?.call();
      final path = preferred != null && ready(preferred) ? preferred : _queue.keys.where(ready).firstOrNull;
      if (path == null) return;
      _writing.add(path);
      unawaited(_run(path, _queue.remove(path)!));
    }
  }

  Future<void> _run(String rawPath, SidecarWriteRequest request) async {
    try {
      await _write(rawPath, request);
    } catch (e) {
      onError?.call(rawPath, e);
    }
    _writing.remove(rawPath);
    _startNext();
    try {
      if (_queue.isEmpty && _writing.isEmpty) onIdle?.call();
    } finally {
      _notifyChanged();
    }
  }

  Future<void> _nextChange() {
    final waiter = Completer<void>();
    _waiters.add(waiter);
    return waiter.future;
  }

  void _notifyChanged() {
    final waiters = _waiters.toList();
    _waiters.clear();
    for (final waiter in waiters) {
      waiter.complete();
    }
  }

  void dispose() {
    _debouncer.dispose();
    _queue.clear();
    _notifyChanged();
  }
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
  late final _writer = SidecarWriter(
    _write,
    first: () => ref.mounted ? ref.read(activeShotPathProvider) : null,
    onError: (path, e) => SidecarService.reportWrite(path, SidecarWriteFailed('$e')),
    onIdle: _retryLater,
  );

  /// 打开自动保存之后的补读，走完了是 null。不抛错
  Future<void>? _catchUp;

  /// 上次读到或写成的文件（带着读不懂的顶层键、资产条目和 writer）：写入时以它为底，换上文档、星级、旗标；
  /// 照片有没有存上也和它比。没有 sidecar 的照片不在里面
  final _files = <String, SidecarV2>{};

  /// 正在重新读取、补读的照片：读到的内容换上之前，内存里旧的那份不能写出去
  final _loading = <String>{};

  /// 写的时候、补读的时候发现对不上的次数
  int _conflicts = 0;

  /// 没存上的隔多久再试一次；最后一个一直用下去
  @visibleForTesting
  static List<Duration> retryDelays = const [
    Duration(seconds: 2),
    Duration(seconds: 5),
    Duration(seconds: 15),
    Duration(seconds: 30),
    Duration(seconds: 60),
  ];
  Timer? _retryTimer;
  int _retries = 0;

  @override
  Map<String, SidecarStatus> build() {
    ref.onDispose(() {
      _stopRetrying();
      _writer.dispose();
    });
    ref.listen<bool>(sidecarEnabledProvider, (prev, next) {
      if (!next) {
        _stopRetrying();
      } else if (prev == false) {
        _startCatchUp();
      }
    });
    return const {};
  }

  /// 接在前一遍补读后面，不并排走：并排的话，前一遍刚换上的磁盘上的编辑，会被后一遍当成关着的时候改的
  void _startCatchUp() {
    final previous = _catchUp;
    late final Future<void> run;
    run = () async {
      await previous;
      try {
        if (ref.mounted) await _loadNotLoaded();
      } catch (e) {
        debugPrint('[Sidecar] 补读出错：$e');
      }
      if (identical(_catchUp, run)) _catchUp = null;
    }();
    _catchUp = run;
  }

  // ── 没存上的 ──

  /// 没存上：状态允许写，而现在的文档、星级、旗标和上次读到或写成的不一样。文档按对象比（改过就是新的
  /// 对象）；两边都没有编辑也算一样。自动保存关着、照片不在列表里时不问这个
  bool _isUnsaved(TetheredShot shot) {
    if (_loading.contains(shot.path) || statusOf(shot.path).expected == null) return false;
    final file = _files[shot.path];
    return shot.rating != (file?.rating ?? 0) ||
        shot.flag != (file?.flag ?? ShotFlag.none) ||
        !identical(shot.document, file?.document) &&
            !(SidecarV2.isDefaultDocument(shot.document) && SidecarV2.isDefaultDocument(file?.document));
  }

  List<String> _unsavedPaths() => [
    if (ref.read(sidecarEnabledProvider))
      for (final shot in ref.read(shotsNotifierProvider))
        if (_isUnsaved(shot)) shot.path,
  ];

  /// 把没存上、又没有在等着写的排上，返回有没有。在防抖、在排队的不动：它们自己会写，重排只会往后推
  bool _requestUnsaved() {
    final paths = _unsavedPaths().where((path) => !_writer.isWaiting(path)).toList();
    paths.forEach(saveNow);
    return paths.isNotEmpty;
  }

  /// 一轮都有了结果：还有没存上的，隔一阵再排一次，一次比一次久；全都存上了就停，下次从头数
  void _retryLater() {
    if (!ref.mounted) return;
    final unsaved = _unsavedPaths();
    if (unsaved.isEmpty) return _stopRetrying();
    if (_retryTimer != null || unsaved.every(_writer.isWaiting)) return;
    _retryTimer = Timer(retryDelays[math.min(_retries, retryDelays.length - 1)], () {
      _retryTimer = null;
      _retries++;
      if (!_requestUnsaved()) _retryLater();
    });
  }

  /// 有没有在数下一次
  @visibleForTesting
  bool get debugRetryScheduled => _retryTimer != null;

  void _stopRetrying() {
    _retryTimer?.cancel();
    _retryTimer = null;
    _retries = 0;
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
    final file = File(SidecarV2Io.sidecarPath(path));
    // 文件夹也不在（盘断开了）的不算没有，往下走，读出来的就是读失败。盘可能刚接回来：文件夹在的再看一次文件
    final absent = !await file.exists() && await file.parent.exists() && !await file.exists();
    if (!ref.mounted) return null;
    if (absent) {
      _files.remove(path);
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
        _files.remove(path);
        _set(path, const SidecarAbsent());
        return null;
      case SidecarV2Failed(:final failure, :final detail, :final fingerprint):
        SidecarService.reportReadFailure(
          path,
          failure,
          detail,
          fingerprint: fingerprint,
        );
        _files.remove(path);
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

  /// 这张照片的文档能不能换成别的照片的。读取失败、对不上、源图尺寸不符的不能：换了也存不了。
  /// 还没有读过的可以，只在内存里
  bool acceptsEdits(String path) {
    final status = statusOf(path);
    return status is SidecarNotLoaded || status.expected != null;
  }

  /// 用户改了编辑：防抖写入，等 [delay]（不给就是 500 ms）
  void schedule(String path, {Duration? delay}) => _request(path, now: false, delay: delay);

  /// 用户改了星级 / 旗标、同步了设置：立即写入
  void saveNow(String path) => _request(path, now: true);

  /// 丢掉 [path] 还没开始写的那一次：它的编辑已经由别的照片接着存
  void cancelPending(String path) => _writer.cancel(path);

  void _request(String path, {required bool now, Duration? delay}) {
    if (!ref.read(sidecarEnabledProvider)) return;
    final shot = ref.read(shotsNotifierProvider.notifier).shotByPath(path);
    if (shot == null) return;
    final request = SidecarWriteRequest.of(shot);
    if (now) {
      _writer.writeNow(path, request);
    } else {
      _writer.schedule(path, request, delay: delay);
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
    if (!ref.mounted) return;
    switch (result) {
      case SidecarWritten(:final fingerprint):
        _files[path] = file;
        _set(path, SidecarLoaded(fingerprint));
      case SidecarDeleted():
        _files.remove(path);
        _set(path, const SidecarAbsent());
      case SidecarWriteConflict(:final found):
        _conflicts++;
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
        // 又存得了了：没改过的在同步模式里换上这一组的调整
        if (ref.read(activeShotPathProvider) == path) ref.read(documentProvider.notifier).joinGroup();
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
    _loading.add(path);
    try {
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
    } finally {
      _loading.remove(path);
    }
  }

  /// 打开 sidecar 时补读导入时没读的图。没改过的图以磁盘为准；sidecar 关闭
  /// 期间改过、磁盘上也有编辑的图两边都不覆盖，记为对不上并提示。补读完，关着的时候改的都写出去。
  ///
  /// 改过、文件夹又不在（盘断开了）的不读，当成没有编辑文件：记成读取失败的话，那些修改再也不写，退出也不问。
  /// 当成没有就一直再试，接回来那里原来有的，写的时候是对不上
  Future<void> _loadNotLoaded() async {
    final shots = ref.read(shotsNotifierProvider.notifier);
    final paths = [
      for (final e in state.entries)
        if (e.value is SidecarNotLoaded && shots.shotByPath(e.key) != null)
          e.key,
    ];
    for (final path in paths) {
      // 轮到哪一张标哪一张：别的照片可能正在重新读取，它的标记不能一起拿掉
      _loading.add(path);
      try {
        if (_isTouched(shots.shotByPath(path)) && !await File(SidecarV2Io.sidecarPath(path)).parent.exists()) {
          if (!ref.mounted) return;
          _files.remove(path);
          _set(path, const SidecarAbsent());
          continue;
        }
        final data = await load(path);
        if (!ref.mounted) return;
        final shot = shots.shotByPath(path);
        if (shot != null && statusOf(path) is SidecarLoaded) {
          if (!_isTouched(shot)) {
            _apply(path, data!);
          } else {
            _conflicts++;
            _set(path, const SidecarConflict(SidecarConflictKind.editedWhileOff));
            SidecarService.reportConflict(path, SidecarConflictKind.editedWhileOff);
          }
        }
      } finally {
        _loading.remove(path);
      }
    }
    _requestUnsaved();
  }

  /// 有编辑，或者打过星、标过旗标
  static bool _isTouched(TetheredShot? shot) =>
      shot != null && (shot.hasEdits || shot.rating != 0 || shot.flag != ShotFlag.none);

  /// 换上磁盘上的。还等着写的是换之前的内容，不再写出去（[_applyAbsent] 也是）
  void _apply(String path, LoadedSidecar data) {
    _writer.cancel(path);
    ref
        .read(shotsNotifierProvider.notifier)
        .applySidecar(path, data.document, data.rating, data.flag);
    if (ref.read(activeShotPathProvider) == path) {
      ref.read(documentProvider.notifier).applyLoaded(data.document);
    }
  }

  void _applyAbsent(String path) {
    _writer.cancel(path);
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
  /// 以前没存上的也再试一次；刚打开自动保存、还在补读的，等它走完、关着时改的也写完。返回现在是不是都存上了，而且这一次没有新发现对不上的；本来就不写的图
  /// （读取失败、早就对不上、只读）不算。没写成的照平时的规则报（[SidecarService.notices]，界面上是提示条）：
  /// 同一张、原因相同的只报一次，[remind] 时再报一次
  Future<bool> flushAll({bool remind = false}) async {
    final before = _conflicts;
    if (remind) SidecarService.forgetWriteFailures(_unsavedPaths());
    _requestUnsaved();
    await _writer.flushAll();
    while (_catchUp != null) {
      await _catchUp;
      if (!ref.mounted) return true;
      _requestUnsaved();
      await _writer.flushAll();
    }
    return !ref.mounted || _conflicts == before && _unsavedPaths().isEmpty;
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
  (ref) => mergeWriteFailures(SidecarService.notices),
);

/// 很多张一起存不上时合成一条：第一条写失败来了之后等 [window]，这期间别的照片的也算在它里面
/// （[SidecarWriteFailedNotice.more]）。别的提示不等、不并
Stream<SidecarNotice> mergeWriteFailures(
  Stream<SidecarNotice> source, {
  Duration window = const Duration(milliseconds: 300),
}) {
  final held = <String, SidecarWriteFailedNotice>{};
  Timer? timer;
  StreamSubscription<SidecarNotice>? subscription;
  late final StreamController<SidecarNotice> out;
  void release() {
    timer?.cancel();
    timer = null;
    if (held.isEmpty) return;
    final first = held.values.first;
    out.add(SidecarWriteFailedNotice(first.rawPath, first.result, more: held.length - 1));
    held.clear();
  }

  out = StreamController(
    onListen: () => subscription = source.listen(
      (notice) {
        if (notice is! SidecarWriteFailedNotice) return out.add(notice);
        held.putIfAbsent(notice.rawPath, () => notice);
        timer ??= Timer(window, release);
      },
      onError: out.addError,
      onDone: () {
        release();
        out.close();
      },
    ),
    onCancel: () {
      timer?.cancel();
      return subscription?.cancel();
    },
  );
  return out.stream;
}
