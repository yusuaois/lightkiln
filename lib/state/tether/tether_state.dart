import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../core/constants/raw_formats.dart';
import '../../core/document/document.dart';
import '../../core/models/sync_options.dart';
import '../../services/image/source_probe.dart';
import '../../core/models/tethered_shot.dart';
import '../../persistence/codec_v2/sidecar_v2.dart';
import '../../services/notifications/tether_notification_service.dart';
import '../../services/tether/tether_watcher.dart';
import '../providers.dart';
import '../stored_setting.dart';

// 联机会话
@immutable
class TetherSession {
  final TetherWatcher watcher;
  final String watchPath;
  final DateTime? lastShotAt;
  final bool suppressNotification;

  const TetherSession({
    required this.watcher,
    required this.watchPath,
    this.lastShotAt,
    this.suppressNotification = false,
  });

  TetherSession copyWith({DateTime? lastShotAt}) => TetherSession(
    watcher: watcher,
    watchPath: watchPath,
    lastShotAt: lastShotAt ?? this.lastShotAt,
    suppressNotification: suppressNotification,
  );
}

class TetherSessionNotifier extends Notifier<TetherSession?> {
  StreamSubscription<File>? _sub;

  /// 与 state 里的相同；onDispose 里不能读 state，所以另存一份
  TetherWatcher? _watcher;

  /// 正在开始，[state] 还是 null。文件夹大时要等几秒，这时再来的一次不算：两个监听只有后一个停得掉
  bool _starting = false;

  @override
  TetherSession? build() {
    ref.onDispose(() async {
      final watcher = _watcher;
      _watcher = null;
      await _sub?.cancel();
      await watcher?.stop();
      watcher?.dispose();
    });
    return null;
  }

  Future<void> start(
    String watchPath, {
    bool suppressNotification = false,
  }) async {
    if (state != null || _starting) return;
    debugPrint('[Tether] Starting session: $watchPath');
    final watcher = TetherWatcher(watchPath);
    _starting = true;
    try {
      await watcher.start();
    } finally {
      _starting = false;
    }

    _sub = watcher.onShot.listen((file) {
      ref.read(shotsNotifierProvider.notifier).onNewShot(file);
      // 同步 lastShotAt
      final cur = state;
      if (cur != null) state = cur.copyWith(lastShotAt: DateTime.now());
    });

    _watcher = watcher;
    state = TetherSession(
      watcher: watcher,
      watchPath: watchPath,
      suppressNotification: suppressNotification,
    );

    // 通知
    if (!suppressNotification) {
      TetherNotificationService.instance.showWatcherOngoing(
        watchPath: watchPath,
      );
    }
  }

  Future<void> stop() async {
    final session = state;
    debugPrint('[Tether] Stopping session: ${session?.watchPath}');
    await _sub?.cancel();
    _sub = null;
    _watcher = null;
    state = null;
    session?.watcher.dispose();

    // 销毁通知
    if (session != null && !session.suppressNotification) {
      TetherNotificationService.instance.dismissWatcherOngoing();
    }
  }

  // Riverpod 通过 ref.onDispose 异步清理；此方法供同步场景调用
  void dispose() {
    _sub?.cancel();
    _sub = null;
  }
}

final tetherSessionNotifierProvider =
    NotifierProvider<TetherSessionNotifier, TetherSession?>(
      TetherSessionNotifier.new,
    );

/// 文档是怎么变的：同步模式里带不带给别的照片要看它（[ShotsNotifier.commitDocument]）
enum DocumentChange {
  /// 新做的修改
  edit,

  /// 不进历史的改写（污点修复写回源点）
  amend,

  /// 撤销、重做、点历史
  history,
}

// 照片列表
class ShotsNotifier extends Notifier<List<TetheredShot>> {
  bool _isDisposed = false;

  // O(1) path→shot 查找缓存，随每次 state 变更同步维护
  final Map<String, TetheredShot> _byPath = {};

  /// 正在读、还没进列表的路径（[addFiles] 和 [onNewShot] 共用）：同一个路径只读一次、只有一条
  final _reading = <String>{};

  /// 现在的文档是同步来的照片（同步模式）：没有单独调过，之后的修改继续跟着变。只在内存里
  final _following = <String>{};

  /// 同步模式最近一次修改里，还不知道尺寸、没有换上的照片，和要换上的文档：这一组现在的调整
  final _awaitingSource = <String>{};
  EditDocument? _syncing;

  /// [_syncing] 是哪张照片带来的。它可以是单独调过的
  String? _leader;

  /// 同步模式里自己改成没有编辑的照片（撤销、重置、批量同步）：不跟着变，也不换上这一组的
  final _undone = <String>{};

  /// 手还按着时来的照片，等手离开再选中：现在等着的那一次
  Object? _waitingSelect;

  /// 上一次说「新照片不合筛选」时的筛选条件
  (int, FlagFilter)? _toldHidden;

  /// 跟着变的照片的保存等这么久，从最后一次修改算：连着调的时候不会每松一次手就写几百个文件
  static const followerSaveDelay = Duration(seconds: 3);

  /// O(1) 按路径查找 shot，不存在返回 null
  TetheredShot? shotByPath(String path) => _byPath[path];

  /// 路径 → shot 映射
  Map<String, TetheredShot> get pathMap => Map.unmodifiable(_byPath);

  void _rebuildCache(List<TetheredShot> list) {
    _byPath.clear();
    for (final s in list) {
      _byPath[s.path] = s;
    }
  }

  @override
  List<TetheredShot> build() {
    _isDisposed = false;
    _byPath.clear();
    _reading.clear();
    _forgetGroup();
    ref.onDispose(() {
      _isDisposed = true;
      for (final s in _byPath.values) {
        try {
          s.disposeThumbnail();
        } catch (_) {}
      }
      _byPath.clear();
    });
    return const [];
  }

  void _setState(List<TetheredShot> next) {
    _rebuildCache(next);
    state = next;
  }

  List<TetheredShot> _replaceOne(List<TetheredShot> list, TetheredShot shot) {
    final result = List<TetheredShot>.of(list);
    for (int i = 0; i < result.length; i++) {
      if (result[i].path == shot.path) {
        result[i] = shot;
        break;
      }
    }
    return result;
  }

  /// 选中列表里的照片。还没进列表的不能选：它存过的编辑还没读到，显示不出来，再一改就盖掉了
  void _select(String path) {
    ref.read(activeShotPathProvider.notifier).set(path);
    ref.read(activeFilePathProvider.notifier).set(path);
  }

  /// 联机来的 [path]（已经在列表里）切不切过去。裁剪开着、不合现在的筛选时留在这一张，之后也不补切；
  /// 手还按着时等到手离开。返回切过去了没有
  Future<bool> _showNewShot(String path) async {
    final active = ref.read(activeShotPathProvider);
    if (active == null || active == path) {
      _select(path);
      return true;
    }
    return _canShow(path) && await _selectWhenHandsOff(path, _canShow);
  }

  /// 裁剪没有开着、[path] 还在列表里、合现在的筛选。不合筛选时提示一句，同一个筛选条件只说一次
  bool _canShow(String path) {
    final shot = _byPath[path];
    if (shot == null || ref.read(cropEditModeProvider)) return false;
    final filter = ref.read(shotFilterProvider);
    if (filter.matches(shot)) return true;
    final told = (filter.minRating, filter.flag);
    if (_toldHidden != told) {
      _toldHidden = told;
      EditNotices.add(EditNoticeKind.newShotHidden);
    }
    return false;
  }

  /// 用户自己导入了 [paths]：选中里面第一张看得见的，一张都看不见就把筛选清掉、选第一张；都还没有进列表时什么都不选。
  /// 手还按着时也等到手离开
  void _selectImported(List<String> paths) {
    final listed = paths.where(_byPath.containsKey);
    if (listed.isEmpty) return;
    final filter = ref.read(shotFilterProvider);
    final shown = listed.where((path) => filter.matches(_byPath[path]!)).firstOrNull;
    if (shown == null) ref.read(shotFilterProvider.notifier).reset();
    final path = shown ?? listed.first;
    if (ref.read(activeShotPathProvider) == null) {
      _select(path);
    } else {
      unawaited(_selectWhenHandsOff(path, _byPath.containsKey));
    }
  }

  /// 手没有按着、松开也有一会儿了：马上选中 [path]。不然等到那时，[allowed] 还成立才选。等着的只有一张，后来的
  /// 顶掉前面的；等的时候当前照片换过，就不选了。返回选中了没有
  Future<bool> _selectWhenHandsOff(String path, bool Function(String path) allowed) async {
    final active = ref.read(activeShotPathProvider.notifier);
    final mine = _waitingSelect = Object();
    final switches = active.switches;
    final handsOff = ref.read(renderSchedulerProvider).handsOff();
    if (handsOff != null) {
      await handsOff;
      if (_isDisposed || !identical(mine, _waitingSelect) || active.switches != switches || !allowed(path)) return false;
    }
    _select(path);
    return true;
  }

  /// 解码缩略图，补到列表里现在的那一条上：解码期间做的调整、打的星都在那一条里。
  /// 照片已经不在列表里（或者清出去又导入、有了缩略图）时，释放掉。返回照片还在不在列表里
  Future<bool> _loadThumbnail(String path) async {
    final loaded = await TetheredShot.loadThumbnail(path);
    final entry = _isDisposed ? null : _byPath[path];
    if (entry == null || entry.thumbnail != null) {
      loaded.thumbnail?.dispose();
      return entry != null;
    }
    _setState(_replaceOne(state, entry.copyWith(thumbnail: loaded.thumbnail, error: loaded.error)));
    return true;
  }

  /// 联机来的新照片：加进列表，切到它（[_showNewShot]）。已经在列表里的不再加一条
  Future<void> onNewShot(File file) async {
    final mode = ref.read(importModeProvider);
    final path = file.path;

    // 模式过滤 / 去重
    if (mode == ImportMode.rawOnly && !RawFormats.isRaw(path)) {
      return; // 仅 RAW，标准图直接忽略
    }
    if (!RawFormats.isSupported(path)) return; // 非图片忽略
    if (_byPath.containsKey(path)) {
      await _showNewShot(path);
      return;
    }

    final rawFirst = mode == ImportMode.rawPriority;
    if (rawFirst && _hasRawTwin(path)) return;

    if (!_reading.add(path)) return; // 正在读：由前一次加进列表
    final Future<bool> shown;
    try {
      var shot = await _read(path);
      if (_isDisposed) return;
      // 同步模式：没有自己的编辑的新照片沿用这一组现在的调整，按它的网格换过去；还没有照片跟着变时沿用
      // 当前照片的。到加进列表时才取：等的时候可能又改过
      final src = ref.read(preserveParamsProvider) && _follows(shot) ? await SourceProbe.of(path) : null;
      if (_isDisposed || rawFirst && _hasRawTwin(path)) return;
      final activePath = ref.read(activeShotPathProvider);
      // 被 RAW 顶掉的到这一刻才移出：先移出的话，当前照片有一阵不在列表里
      final replaced = rawFirst ? _standardTwins(path) : const <String>{};
      final replacesActive = replaced.contains(activePath);
      if (replacesActive) ref.read(documentProvider.notifier).commit();
      final group = _groupDocument;
      final source = group ?? (activePath == null ? null : _byPath[activePath]?.document);
      final inherits = src != null && !SidecarV2.isDefaultDocument(source);
      if (inherits) shot = shot.copyWith(document: _retargetTo(source!, src));
      // 被顶掉的那张的调整已经到了 RAW 上，不给列表外的照片再写一份。它单独调过、RAW 沿用的是别的照片带来的，就让它存完
      if (inherits &&
          replacesActive &&
          (group == null || activePath == _leader || _following.contains(activePath))) {
        ref.read(sidecarSyncProvider.notifier).cancelPending(activePath!);
      }
      for (final twin in replaced) {
        _byPath[twin]!.disposeThumbnail();
        _unfollow(twin);
      }
      final listed = _byPath.containsKey(path);
      _setState([
        for (final s in state)
          if (!replaced.contains(s.path)) s,
        if (!listed) shot,
      ]);
      if (replaced.isNotEmpty) _deselectHidden();
      if (inherits && !listed) {
        if (group == null) _leader = replacesActive ? path : activePath;
        _syncing = source;
        _markSynced([path]);
      }
      if (replacesActive) {
        // 当前这张刚被它顶掉，不在列表里了：马上切
        _select(path);
        shown = Future.value(true);
      } else {
        shown = _showNewShot(path);
      }
    } finally {
      _reading.remove(path);
    }

    final listed = await _loadThumbnail(path);
    if (await shown && listed && !_isDisposed) {
      ref.read(aiAutoNotifierProvider.notifier).onNewShotArrived(path);
    }
  }

  /// 「RAW 优先」里 [path] 是标准图，而同名的 RAW 已经在列表里，或者正在读
  bool _hasRawTwin(String path) =>
      RawFormats.isStandard(path) &&
      _byPath.keys
          .followedBy(_reading)
          .any((other) => RawFormats.isRaw(other) && RawFormats.baseKey(other) == RawFormats.baseKey(path));

  /// 「RAW 优先」里列表中由 [path]（RAW）顶掉的同名标准图
  Set<String> _standardTwins(String path) => {
    if (RawFormats.isRaw(path))
      for (final other in _byPath.keys)
        if (RawFormats.isStandard(other) && RawFormats.baseKey(other) == RawFormats.baseKey(path)) other,
  };

  /// 新照片的那一条，带上它存过的编辑
  Future<TetheredShot> _read(String path) async {
    final shot = TetheredShot(
      path: path,
      filename: p.basename(path),
      detectedAt: DateTime.now(),
    );
    final data = await ref.read(sidecarSyncProvider.notifier).load(path);
    if (data == null) return shot;
    return shot.copyWith(document: data.document, rating: data.rating, flag: data.flag);
  }

  /// 导入。已经在列表里的、正在读的不重复加。没有新的要读时，选中给的里面第一张在列表里的；
  /// 一张都没有就什么都不选，前一次读完会自己选中它的第一张。[anyMode]：不按导入模式筛（自己合成出来的）。
  /// [develop]：新加的、旁边没有编辑文件的，从这一套调色开始，并马上存下
  Future<void> addFiles(List<String> paths, {bool anyMode = false, DevelopParams? develop}) async {
    if (!anyMode) paths = filterByImportMode(paths, ref.read(importModeProvider));
    if (paths.isEmpty) return;

    final fresh = [
      for (final path in paths)
        if (!_byPath.containsKey(path) && _reading.add(path)) path,
    ];
    if (fresh.isEmpty) {
      _selectImported(paths);
      return;
    }

    try {
      final newShots = <TetheredShot>[];
      final developed = <String>[];
      for (final path in fresh) {
        var shot = await _read(path);
        if (_isDisposed) return;
        if (develop != null && shot.document == null && ref.read(sidecarSyncProvider.notifier).acceptsEdits(path)) {
          final source = await SourceProbe.of(path);
          if (_isDisposed) return;
          if (source != null) {
            shot = shot.copyWith(document: EditDocument(source: source, develop: develop));
            developed.add(path);
          }
        }
        newShots.add(shot);
      }
      _setState([
        ...state,
        for (final shot in newShots)
          if (!_byPath.containsKey(shot.path)) shot,
      ]);
      developed.forEach(ref.read(sidecarSyncProvider.notifier).saveNow);
      _selectImported(fresh);
    } finally {
      _reading.removeAll(fresh);
    }

    for (final path in fresh) {
      await _loadThumbnail(path);
      if (_isDisposed) return;
    }
  }

  /// 同步设置到选中的图，并立即保存它们。全局参数按分组合并；局部调整按目标图的网格
  /// retarget（§3.1.4）。目标图还没有文档时先探测它的网格，探测不出的、存不了编辑的
  /// （[SidecarSyncNotifier.acceptsEdits]）不换，返回值里点名。换上的都能撤销（[DocumentNotifier.recordSynced]）。
  /// 合出来和原来一样的不动它，张数照算：来源常常也在选中的里面，算成单独改过的话，同步模式里跟着它的就都停下了
  Future<SyncReport> syncToPaths(
    Set<String> paths,
    EditDocument src,
    Set<SyncItem> items,
  ) async {
    final probed = <String, SourceInfo?>{};
    for (final path in paths) {
      final shot = _byPath[path];
      if (shot != null && shot.document == null) probed[path] = await SourceProbe.of(path);
    }
    if (_isDisposed) return const SyncReport();

    // 尺寸都知道了才取各张现在的文档，后面不再等：等的时候可能改过
    final docs = ref.read(documentProvider.notifier);
    final active = ref.read(activeShotPathProvider);
    if (paths.contains(active)) docs.commit();
    final sidecar = ref.read(sidecarSyncProvider.notifier);
    final before = <String, EditDocument>{}, merged = <String, EditDocument>{};
    final skipped = <String>[];
    var aspectDiffers = 0, unchanged = 0;
    for (final path in paths) {
      final shot = _byPath[path];
      if (shot == null) continue;
      final info = probed[path];
      // 当前这张取画面上的：重新读取之后，它和列表里的 revision 不同
      final target =
          (path == active ? ref.read(documentProvider).doc : null) ??
          shot.document ??
          (info == null ? null : EditDocument.original(info));
      if (target == null || !sidecar.acceptsEdits(path)) {
        skipped.add(path);
        continue;
      }
      if (items.contains(SyncItem.locals) &&
          !_sameAspect(src.source, target.source)) {
        aspectDiffers++;
      }
      final next = mergeDocument(target, src, items);
      if (target.sameContent(next)) {
        unchanged++;
        continue;
      }
      before[path] = target;
      merged[path] = next.copyWith(revision: target.revision + 1);
    }
    final updated = [
      for (final s in state)
        if (merged.containsKey(s.path)) s.copyWith(document: merged[s.path]) else s,
    ];
    _setState(updated);
    for (final MapEntry(key: path, value: doc) in merged.entries) {
      _unfollow(path);
      // 不记的话，再打开它就换上这一组的，撤销回不到同步之前
      if (_syncModeOn && SidecarV2.isDefaultDocument(doc)) _undone.add(path);
    }
    for (final MapEntry(key: path, value: doc) in merged.entries) {
      sidecar.saveNow(path);
      docs.recordSynced(path, before[path]!, doc);
    }
    return SyncReport(synced: merged.length + unchanged, skipped: skipped, aspectDiffers: aspectDiffers);
  }

  static bool _sameAspect(SourceInfo a, SourceInfo b) =>
      (a.width * b.height - b.width * a.height).abs() <=
      (a.width * b.height) * 1e-3;

  static EditDocument _retargetTo(EditDocument doc, SourceInfo src) =>
      doc.source == src ? doc : doc.retarget(src);

  /// 用 sidecar 里读到的内容替换（重新读取时），不再写回。[document] 为 null：磁盘上没有
  /// sidecar
  void applySidecar(
    String shotPath,
    EditDocument? document,
    int rating,
    ShotFlag flag,
  ) {
    final entry = _byPath[shotPath];
    if (entry == null) return;
    _unfollow(shotPath);
    _undone.remove(shotPath);
    _setState(
      _replaceOne(
        state,
        entry.copyWith(
          document: document,
          clearDocument: document == null,
          rating: rating,
          flag: flag,
        ),
      ),
    );
    _deselectHidden();
  }

  /// 文档提交（由 [DocumentNotifier] 调用；[shotPath] 自己的保存由它安排）。联机会话中开着同步模式时，
  /// 跟着变的照片（[_follows]）也换上，并安排保存：空间数据按各自的网格 retarget，网格还不知道的先探测。
  ///
  /// 带给别的、成为带头的（[_leader]）：
  /// - 跟着变的，新做的修改和改写都带。
  /// - 单独调过的，新做的修改从它重新开始：原来跟着变的留着现在的调整，以后算单独调过的，不然它们的调整整份
  ///   换成这一张的，又撤销不回去；没有编辑的跟它。它自己以后仍然不跟着别的变。
  /// - 已经是带头的，怎么变都带：带过去的收得回来。
  ///
  /// 别的只改它自己：单独调过的重置、改写，不是带头的撤销、重做。存不了的照片（[SidecarSyncNotifier.acceptsEdits]）
  /// 也是：编辑读不出的显示成没有编辑，带给别的就把它们的换掉了
  void commitDocument(String shotPath, EditDocument doc, {DocumentChange change = DocumentChange.edit}) {
    final entry = _byPath[shotPath];
    if (entry == null) return;
    final follows = _follows(entry);
    final syncs = _syncModeOn && ref.read(sidecarSyncProvider.notifier).acceptsEdits(shotPath);
    final cleared = SidecarV2.isDefaultDocument(doc);
    final leads =
        syncs &&
        (shotPath == _leader ||
            switch (change) {
              DocumentChange.edit => follows || !cleared,
              DocumentChange.amend => follows,
              DocumentChange.history => false,
            });
    if (!leads) {
      _unfollow(shotPath);
      if (syncs && cleared) _undone.add(shotPath);
      _setState(_replaceOne(state, entry.copyWith(document: doc)));
      return;
    }
    if (!follows && shotPath != _leader) _following.clear();
    _leader = shotPath;
    _undone.remove(shotPath);
    if (follows) _following.add(shotPath);
    // 前一次还没换上的，由这一次重来
    _awaitingSource.clear();
    _syncing = doc;
    final synced = <String>[];
    final updated = [
      for (final s in state)
        if (s.path == shotPath) s.copyWith(document: doc) else _synced(s, doc, synced),
    ];
    _setState(updated);
    _markSynced(synced);
    if (_awaitingSource.isNotEmpty) _syncWhenProbed(doc);
  }

  /// 联机会话中开着同步模式
  bool get _syncModeOn => ref.read(tetherSessionNotifierProvider) != null && ref.read(preserveParamsProvider);

  /// 同步模式里这一组现在的调整。没有带头的、也没有照片跟着变（[_syncing] 可能是旧的），或者调整是空的时候为 null
  EditDocument? get _groupDocument =>
      _leader == null && _following.isEmpty || SidecarV2.isDefaultDocument(_syncing) ? null : _syncing;

  /// 同步模式里，没有编辑的照片看到的就是这一组现在的调整。[path] 是不是该换上、还没有换：
  /// 不换的话，在它上面一改，「没有编辑加这一下」就带给整组。尺寸还不知道、存不了的不换
  bool canJoinGroup(String path) {
    final entry = _byPath[path];
    return entry != null &&
        _syncModeOn &&
        _groupDocument != null &&
        SidecarV2.isDefaultDocument(entry.document) &&
        _follows(entry) &&
        (entry.document?.source ?? SourceProbe.peek(path)) != null;
  }

  /// [path] 该换上这一组现在的调整（[canJoinGroup]）时换上，以后跟着变。返回换没换。只换列表里的，
  /// 画面上的由 [DocumentNotifier] 换
  bool joinGroup(String path) {
    if (!canJoinGroup(path)) return false;
    final synced = <String>[];
    _awaitingSource.remove(path);
    _setState(_replaceOne(state, _synced(_byPath[path]!, _syncing!, synced)));
    _markSynced(synced);
    return true;
  }

  /// 同步模式里跟不跟着变：没有编辑的（[_undone] 除外），和现在的文档就是同步来的。存不了的（读取失败、对不上、
  /// 源图尺寸不符）不跟
  bool _follows(TetheredShot shot) =>
      (_following.contains(shot.path) ||
          SidecarV2.isDefaultDocument(shot.document) && !_undone.contains(shot.path)) &&
      ref.read(sidecarSyncProvider.notifier).acceptsEdits(shot.path);

  /// [path] 有了自己的文档（单独改了、批量同步了、重新读取了），或者移出了列表：等着换上的也不换了，也不再带头
  void _unfollow(String path) {
    if (path == _leader) _leader = null;
    _following.remove(path);
    _awaitingSource.remove(path);
  }

  void _forgetGroup() {
    _leader = null;
    _following.clear();
    _awaitingSource.clear();
    _undone.clear();
  }

  /// 跟着变的换上 [doc]，记进 [synced]；尺寸还不知道的记进 [_awaitingSource]
  TetheredShot _synced(TetheredShot shot, EditDocument doc, List<String> synced) {
    if (!_follows(shot)) return shot;
    final src = shot.document?.source ?? SourceProbe.peek(shot.path);
    if (src == null) {
      _awaitingSource.add(shot.path);
      return shot;
    }
    synced.add(shot.path);
    return shot.copyWith(document: _retargetTo(doc, src));
  }

  /// [paths] 换上了同步来的文档：以后继续跟着变，并安排保存
  void _markSynced(Iterable<String> paths) {
    _following.addAll(paths);
    final sidecar = ref.read(sidecarSyncProvider.notifier);
    for (final path in paths) {
      sidecar.schedule(path, delay: followerSaveDelay);
    }
  }

  /// 一张一张探测还不知道的尺寸，知道了就换上 [doc]。同步模式里又来了一次修改就停：新的那一次会重来。
  /// 探测不出的留着，打开它、解码完时换上（[syncOnSourceKnown]）
  Future<void> _syncWhenProbed(EditDocument doc) async {
    for (final path in _awaitingSource.toList()) {
      await SourceProbe.of(path);
      if (_isDisposed || !identical(_syncing, doc)) return;
      // 已经切到这一张、还没解码完：画面上还没有文档，现在有了
      if (_syncAwaited(path) && ref.read(activeShotPathProvider) == path) {
        ref.read(documentProvider.notifier).applyLoaded(_byPath[path]!.document);
      }
    }
  }

  /// [path] 解码完、知道尺寸了：等着它的那次同步、这一组现在的调整（[joinGroup]）现在换上。返回它现在的文档，
  /// 没有时为 null。不换的话它显示成没有编辑的，再一改，前面的修改就跟着没了
  EditDocument? syncOnSourceKnown(String path) {
    if (!_syncAwaited(path)) joinGroup(path);
    return _byPath[path]?.document;
  }

  /// 等着尺寸的 [path] 现在换上同步来的文档。返回换没换：不再跟着变的、尺寸还是不知道的不换
  bool _syncAwaited(String path) {
    final entry = _byPath[path];
    final doc = _syncing;
    if (entry == null || doc == null || !_awaitingSource.contains(path)) return false;
    final synced = <String>[];
    final next = _synced(entry, doc, synced);
    if (synced.isEmpty) return false;
    _awaitingSource.remove(path);
    _setState(_replaceOne(state, next));
    _markSynced(synced);
    return true;
  }

  /// 用户改星级：更新并立即保存
  void updateRating(String shotPath, int rating) {
    final entry = _byPath[shotPath];
    if (entry == null) return;
    _mark(entry, entry.copyWith(rating: rating.clamp(0, 5)));
  }

  /// 用户改旗标：更新并立即保存
  void updateFlag(String shotPath, ShotFlag flag) {
    final entry = _byPath[shotPath];
    if (entry == null) return;
    _mark(entry, entry.copyWith(flag: flag));
  }

  void _mark(TetheredShot was, TetheredShot now) {
    final shown = ref.read(shotFilterProvider).matches(was);
    _setState(_replaceOne(state, now));
    ref.read(sidecarSyncProvider.notifier).saveNow(now.path);
    _deselectHidden();
    if (shown && now.path == ref.read(activeShotPathProvider)) leaveHidden();
  }

  /// 换了筛选条件，或者当前这张刚改得不合条件：多选里看不见的拿掉；当前这张看不见，就换到近处看得见的一张，一张都看不见
  /// 时不换。在改的那一刻做，不放在 [filteredShotsProvider] 的监听里：监听到的时候，别的 provider 正重算到一半
  void leaveHidden() {
    _deselectHidden();
    final filter = ref.read(shotFilterProvider);
    final shot = _byPath[ref.read(activeShotPathProvider)];
    if (shot == null || filter.matches(shot)) return;
    final next = nearestVisible(state, state.where(filter.matches).toList(), shot.path);
    if (next != null) _select(next);
  }

  /// 多选里只留列表里有的、看得见的
  void _deselectHidden() {
    final filter = ref.read(shotFilterProvider);
    ref.read(exportSelectionNotifierProvider.notifier).retain((path) {
      final shot = _byPath[path];
      return shot != null && filter.matches(shot);
    });
  }

  void clear() {
    for (final s in _byPath.values) {
      s.disposeThumbnail();
    }
    _forgetGroup();
    _setState(const []);
  }
}

final shotsNotifierProvider =
    NotifierProvider<ShotsNotifier, List<TetheredShot>>(ShotsNotifier.new);

// Active shot
class ActiveShotPathNotifier extends Notifier<String?> {
  @override
  String? build() => null;

  int _switches = 0;

  /// 换过几次：要等一会儿再换照片的，拿它看这期间换过没有
  int get switches => _switches;

  void set(String? path) {
    if (path != state) _switches++;
    state = path;
  }
}

final activeShotPathProvider =
    NotifierProvider<ActiveShotPathNotifier, String?>(
      ActiveShotPathNotifier.new,
    );

/// 当前图。注意 [TetheredShot] 的 `==` 只比较路径，而 Riverpod 在新值 `==` 旧值时
/// 不通知：改星级 / 旗标 / 参数时 watch 它的界面不会重建。要显示星级 / 旗标，
/// watch [activeShotMarksProvider]
final activeShotProvider = Provider<TetheredShot?>((ref) {
  final path = ref.watch(activeShotPathProvider);
  if (path == null) return null;
  ref.watch(shotsNotifierProvider);
  return ref.read(shotsNotifierProvider.notifier).shotByPath(path);
});

/// 当前图的星级和旗标，与缩略图条读同一份 shots。record 按值比较，星级或旗标
/// 变了才通知（拖滑块改参数时不通知）
final activeShotMarksProvider =
    Provider<({String path, int rating, ShotFlag flag})?>((ref) {
      final path = ref.watch(activeShotPathProvider);
      if (path == null) return null;
      ref.watch(shotsNotifierProvider);
      final shot = ref.read(shotsNotifierProvider.notifier).shotByPath(path);
      if (shot == null) return null;
      return (path: path, rating: shot.rating, flag: shot.flag);
    });

final shotByPathProvider = Provider.family<TetheredShot?, String>((ref, path) {
  ref.watch(shotsNotifierProvider);
  return ref.read(shotsNotifierProvider.notifier).shotByPath(path);
});

// 更新 activeShotPath 和 activeFilePath
final selectShotProvider = Provider<void Function(TetheredShot)>((ref) {
  return (shot) {
    ref.read(activeShotPathProvider.notifier).set(shot.path);
    ref.read(activeFilePathProvider.notifier).set(shot.path);
  };
});

/// 同步模式（联机拍摄中有用）：改一张，没单独调过的照片都跟着变，见 [ShotsNotifier.commitDocument]
class PreserveParamsNotifier extends Notifier<bool> {
  @override
  bool build() => false; // 默认隔离模式，用户手动开启同步

  void set(bool v) => state = v;
  void toggle() => state = !state;
}

final preserveParamsProvider = NotifierProvider<PreserveParamsNotifier, bool>(
  PreserveParamsNotifier.new,
);

// ── 导入模式 ──

enum ImportMode { rawPriority, rawOnly, all }

final importModeProvider = NotifierProvider<StoredSetting<ImportMode>, ImportMode>(
  () => StoredSetting.ofEnum('import_mode', ImportMode.values, ImportMode.rawPriority),
);

/// 按导入模式过滤 + 去重文件列表
List<String> filterByImportMode(List<String> paths, ImportMode mode) {
  switch (mode) {
    case ImportMode.rawOnly:
      return paths.where(RawFormats.isRaw).toList();
    case ImportMode.all:
      return paths.where(RawFormats.isSupported).toList();
    case ImportMode.rawPriority:
      final supported = paths.where(RawFormats.isSupported).toList();
      final rawBases = <String>{};
      for (final pth in supported) {
        if (RawFormats.isRaw(pth)) rawBases.add(RawFormats.baseKey(pth));
      }
      return supported.where((pth) {
        if (RawFormats.isRaw(pth)) return true;
        return !rawBases.contains(RawFormats.baseKey(pth));
      }).toList();
  }
}

/// 选了却没有导入的原因：和一起选的 RAW 同名、导入模式不收、打不开的格式
enum ImportSkip { rawTwin, notRaw, unsupported }

/// [paths] 里被 [filterByImportMode] 筛掉的，每种原因几个。已经在列表里的（[listed]）不算；放在照片旁边的编辑文件也不算，
/// 整个文件夹全选时它们会一起选进来
Map<ImportSkip, int> importSkips(List<String> paths, ImportMode mode, {Set<String> listed = const {}}) {
  final kept = filterByImportMode(paths, mode).toSet();
  final editFile = RegExp(r'\.e4pix\.json|\.xmp$', caseSensitive: false);
  final counts = <ImportSkip, int>{};
  for (final path in paths) {
    if (kept.contains(path) || listed.contains(path) || editFile.hasMatch(p.basename(path))) continue;
    final why = !RawFormats.isSupported(path)
        ? ImportSkip.unsupported
        : (mode == ImportMode.rawOnly ? ImportSkip.notRaw : ImportSkip.rawTwin);
    counts[why] = (counts[why] ?? 0) + 1;
  }
  return counts;
}
