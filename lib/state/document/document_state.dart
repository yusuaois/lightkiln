import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/constants/raw_formats.dart';
import '../../core/document/document.dart';
import '../../core/models/adjustment_params.dart';
import '../../core/models/v1_document_interop.dart';
import '../../persistence/codec_v2/sidecar_v2.dart';
import '../../persistence/migrations/v1_locals.dart';
import '../../services/image/source_probe.dart';
import '../../utils/debouncer.dart';
import '../../utils/monotonic.dart';
import '../providers.dart';

export 'edit_labels.dart';

/// 一条历史（§3.1.11）：撤销栈和历史面板是同一个列表
@immutable
class DocHistoryEntry {
  /// 会话内唯一（历史缩略图的键）
  final int id;
  final EditDocument doc;

  /// 改了什么（翻译键，显示时翻译；见 [describeChange]）。空 = 打开时的版本
  final List<String> labelKeys;
  final DateTime time;

  const DocHistoryEntry({
    required this.id,
    required this.doc,
    required this.labelKeys,
    required this.time,
  });
}

/// 当前图的文档、事务和历史
@immutable
class DocumentState {
  /// 当前图（`activeShotPathProvider`）；没有图时为 null
  final String? path;

  /// 当前文档（事务进行中时是预览的版本）。还不知道源图网格时为 null（没有 sidecar 的图在
  /// 解码完成之前）
  final EditDocument? doc;

  /// 是否有进行中的事务（滑块按下、拖手柄……）
  final bool inTransaction;

  /// 历史：第 0 条是打开时的版本。撤销 / 重做在条目之间移动，不产生新条目
  final List<DocHistoryEntry> history;
  final int index;

  /// 几何不匹配（Q8，sidecar 记录的 S0 与这张图不符）：只能看，不能改，不写 sidecar
  final bool readOnly;

  const DocumentState({
    this.path,
    this.doc,
    this.inTransaction = false,
    this.history = const [],
    this.index = 0,
    this.readOnly = false,
  });

  bool get canUndo => !readOnly && index > 0;
  bool get canRedo => !readOnly && index < history.length - 1;

  DocumentState copyWith({
    EditDocument? doc,
    bool? inTransaction,
    List<DocHistoryEntry>? history,
    int? index,
    bool? readOnly,
  }) => DocumentState(
    path: path,
    doc: doc ?? this.doc,
    inTransaction: inTransaction ?? this.inTransaction,
    history: history ?? this.history,
    index: index ?? this.index,
    readOnly: readOnly ?? this.readOnly,
  );
}

/// 文档与事务式历史（§3.1.11），取代 v1 的 `CurrentParamsNotifier` + `HistoryNotifier`。
///
/// - 提交边界是显式的：[begin] / [preview] / [commit] / [cancel]；离散操作用 [apply]。
///   滑块用 [edit]：拖动中（`isUserDraggingSliderProvider`）预览，松手时提交。
///   不再有 300 ms 防抖，快速连续的两笔是两步撤销
/// - 一次拖动只属于一张照片，只在一个事务里。按着滑块时文档换了（换照片、撤销、重新读取），[edit] 不写剩下的；
///   自己开事务的控件（曲线）拿着 [begin] 给的编号，用 [previewIn]、[commitIn] 写，事务不是它的了就不写
/// - 提交：revision + 1、追加一条历史、写回这张图（`ShotsNotifier.commitDocument`，同步模式里
///   跟着变的照片也换上）、安排写 sidecar。事务中的预览只参与渲染，不进历史、不写盘
/// - 每张图的历史只在内存里；「保留编辑历史」打开时切图保留，批量同步过的照片不看这个开关（[recordSynced]）
class DocumentNotifier extends Notifier<DocumentState> {
  static const maxHistory = 100;

  EditDocument? _txBase;
  List<String>? _txLabels;

  /// 上一次开的事务的编号
  int _txId = 0;

  /// 按着滑块时文档换了：这次拖动剩下的不写。下一次拖动重新算
  bool _dragVoided = false;
  int _entryCounter = 0;
  final _saved = <String, (List<DocHistoryEntry>, int)>{};

  /// 批量同步过的照片：「保留编辑历史」关着也留着历史，不然切过去撤销不了
  final _keptAfterSync = <String>{};

  bool _keepsHistory(String path) => ref.read(preserveHistoryProvider) || _keptAfterSync.contains(path);

  @override
  DocumentState build() {
    ref.listen<String?>(activeShotPathProvider, (prev, next) {
      if (prev != next) _switchTo(prev, next);
    });
    ref.listen<SourceInfo?>(activeSourceInfoProvider, (prev, next) {
      if (next != null) _onSourceKnown(next);
    });
    ref.listen<bool>(isUserDraggingSliderProvider, (prev, next) {
      final released = prev == true && !next;
      if (released) commit();
      _dragVoided = false;
      if (released) joinGroup();
    });
    // 同步模式刚生效。联机会话每来一张照片就换一次，只听有没有
    ref.listen<bool>(tetherSessionNotifierProvider.select((s) => s != null), (_, _) => joinGroup());
    ref.listen<bool>(preserveParamsProvider, (_, _) => joinGroup());
    return _stateFor(ref.read(activeShotPathProvider), building: true);
  }

  // ── 切图 ──

  /// [building]：在 [build] 里，不能改别的 provider，不换上同步来的
  DocumentState _stateFor(String? path, {bool building = false}) {
    if (path == null) return const DocumentState();
    final doc = _docFor(path, building: building);
    final saved = _keepsHistory(path) ? _saved[path] : null;
    if (saved != null && doc != null && identical(saved.$1[saved.$2].doc, doc)) {
      return DocumentState(
        path: path,
        doc: doc,
        history: saved.$1,
        index: saved.$2,
        readOnly: _readOnlyFor(path, doc),
      );
    }
    return DocumentState(
      path: path,
      doc: doc,
      history: doc == null ? const [] : [_entry(doc, const [])],
      readOnly: doc != null && _readOnlyFor(path, doc),
    );
  }

  EditDocument? _docFor(String path, {required bool building}) {
    final shot = ref.read(shotsNotifierProvider.notifier).shotByPath(path);
    final doc = shot?.document;
    if (doc != null) return doc;
    final src = ref.read(activeSourceInfoProvider);
    return src == null ? null : _firstDocFor(path, src, building: building);
  }

  /// 知道了 [path] 的网格，它还没有文档：同步模式里该换上的现在换上（[ShotsNotifier.syncOnSourceKnown]），
  /// 没有就是原始文档
  EditDocument _firstDocFor(String path, SourceInfo source, {bool building = false}) {
    SourceProbe.remember(path, source);
    final synced = building ? null : ref.read(shotsNotifierProvider.notifier).syncOnSourceKnown(path);
    return synced ?? EditDocument.original(source);
  }

  void _switchTo(String? prev, String? next) {
    _voidDrag();
    commit();
    if (prev != null && state.history.isNotEmpty) {
      if (_keepsHistory(prev)) {
        _saved[prev] = (state.history, state.index);
      } else {
        _saved.remove(prev);
      }
    }
    // activeSourceInfoProvider 也在等这次通知，现在读到的还是前一张的网格：先让它重算
    ref.invalidate(activeSourceInfoProvider);
    if (next != null) ref.read(shotsNotifierProvider.notifier).joinGroup(next);
    state = _stateFor(next);
  }

  /// 同步模式：当前这张没有编辑、这一组有（[ShotsNotifier.canJoinGroup]）时换上，历史从换上的那一份开始。
  /// 正在拖的时候不换：下一个事件写的是换之前的整套参数，松手时会带给整组。等事务结束、松手时再来
  void joinGroup() {
    final path = state.path;
    if (path == null || state.inTransaction || ref.read(isUserDraggingSliderProvider)) return;
    if (ref.read(shotsNotifierProvider.notifier).joinGroup(path)) state = _stateFor(path);
  }

  /// 当前图解码完成，还没有文档时建一份（[_firstDocFor]；不算编辑）
  void _onSourceKnown(SourceInfo source) {
    final path = state.path;
    // 正在切图（[_switchTo] 里重算时通知到这里）：网格是新的一张的，由 [_stateFor] 用
    if (path == null || path != ref.read(activeShotPathProvider)) return;
    if (state.doc == null) {
      final doc = _firstDocFor(path, source);
      state = DocumentState(
        path: path,
        doc: doc,
        history: [_entry(doc, const [])],
      );
    } else {
      SourceProbe.remember(path, source);
      _refreshReadOnly();
    }
  }

  bool _readOnlyFor(String path, EditDocument doc) {
    final status = ref.read(sidecarSyncProvider.notifier).statusOf(path);
    if (status is SidecarLoaded && status.sourceMismatch) return true;
    final src = ref.read(activeSourceInfoProvider);
    return src != null && !doc.source.sameGrid(src);
  }

  /// sidecar 状态变了（`SidecarSyncNotifier` 调用：它读这里，这里不能反过来监听它）
  void refreshReadOnly() => _refreshReadOnly();

  void _refreshReadOnly() {
    final path = state.path, doc = state.doc;
    if (path == null || doc == null) return;
    final ro = _readOnlyFor(path, doc);
    if (ro != state.readOnly) state = state.copyWith(readOnly: ro);
  }

  // ── 编辑 ──

  /// 现在能不能改（有文档、不是只读）
  bool get canEdit => state.doc != null && !state.readOnly;

  /// 开始一个事务（滑块按下 / 落笔 / 开始拖手柄）。已有事务时先提交它。返回它的编号，现在不能改时返回 null
  int? begin({List<String>? labelKeys}) {
    if (!canEdit) return null;
    if (state.inTransaction) commit();
    _txBase = state.doc;
    _txLabels = labelKeys;
    state = state.copyWith(inTransaction: true);
    return ++_txId;
  }

  bool _isOpen(int id) => state.inTransaction && _txId == id;

  /// 在编号是 [id] 的事务里 [preview]。返回这个事务还在不在（不是有没有变）；不在了什么都不做
  bool previewIn(int id, EditDocument Function(EditDocument doc) f) {
    if (!_isOpen(id)) return false;
    preview(f);
    return true;
  }

  /// 提交编号是 [id] 的事务；开着的不是它时什么都不做
  void commitIn(int id) {
    if (_isOpen(id)) commit();
  }

  /// 文档要换成别的了：按着滑块的话，这次拖动剩下的不写
  void _voidDrag() {
    if (ref.read(isUserDraggingSliderProvider)) _dragVoided = true;
  }

  /// 事务内的中间状态：参与渲染，不进历史，不写盘。没有事务时什么都不做
  void preview(EditDocument Function(EditDocument doc) f) {
    final base = _txBase;
    final cur = state.doc;
    if (!state.inTransaction || base == null || cur == null) return;
    final next = f(cur);
    if (identical(next, cur)) return;
    // 预览时就带上这次提交的 revision：提交后的文档与最后一次预览是同一个对象，不会多渲染一次
    state = state.copyWith(doc: next.copyWith(revision: base.revision + 1));
  }

  /// 松手：没有变化时只结束事务；否则 revision + 1、生成一条历史、写回、安排保存。
  /// 事务中间同步模式生效、当前这张该换上这一组的调整时丢掉这一下：它是在「没有编辑」上改的，提交了就带给整组
  void commit() {
    if (!state.inTransaction) return;
    final path = state.path;
    if (path != null && ref.read(shotsNotifierProvider.notifier).canJoinGroup(path)) return cancel();
    final base = _txBase;
    final labels = _txLabels;
    _txBase = null;
    _txLabels = null;
    final cur = state.doc;
    // 事务里预览后又拖回原值，内容也一样
    if (base == null || cur == null || base.sameContent(cur)) {
      state = state.copyWith(doc: base, inTransaction: false);
      return;
    }
    _record(cur, labels ?? describeChange(base, cur), save: true);
  }

  /// 自己 [begin] 了事务（编号 [id]）的控件在拖动中被卸载时调用（在它的 dispose 里；notifier 要事先取好，
  /// dispose 里不能 `ref.read`）：没有人会再来 [commitIn]，事务会一直开着、修改不进历史也不保存。
  /// dispose 发生在控件树锁着的时候，那时不能改 provider：延后一拍提交
  void commitAfterUnmount(int id) => scheduleMicrotask(() {
    if (ref.mounted) commitIn(id);
  });

  /// Esc：回到事务开始前
  void cancel() {
    if (!state.inTransaction) return;
    _dropTransaction();
    joinGroup();
  }

  void _dropTransaction() {
    if (!state.inTransaction) return;
    final base = _txBase;
    _txBase = null;
    _txLabels = null;
    state = state.copyWith(doc: base, inTransaction: false);
  }

  /// 离散操作 = begin + preview + commit
  void apply(
    EditDocument Function(EditDocument doc) f, {
    List<String>? labelKeys,
  }) {
    if (!canEdit) return;
    begin(labelKeys: labelKeys);
    preview(f);
    commit();
  }

  /// 等过之后（对话框、选文件、读 LUT）才写的 [apply]：[path] 是开始等的时候的照片，现在不是它了就不写，返回 false
  bool applyTo(
    String? path,
    EditDocument Function(EditDocument doc) f, {
    List<String>? labelKeys,
  }) {
    if (state.path != path) return false;
    apply(f, labelKeys: labelKeys);
    return true;
  }

  /// 滑块类的修改：拖动中（`isUserDraggingSliderProvider`）放进事务预览，松手时提交；
  /// 不在拖动时与 [apply] 相同。拖着的时候文档换了（换照片、撤销、重新读取）：剩下的不写
  void edit(
    EditDocument Function(EditDocument doc) f, {
    List<String>? labelKeys,
  }) {
    if (!canEdit) return;
    if (state.inTransaction) {
      preview(f);
    } else if (ref.read(isUserDraggingSliderProvider)) {
      if (_dragVoided) return;
      begin(labelKeys: labelKeys);
      preview(f);
    } else {
      apply(f, labelKeys: labelKeys);
    }
  }

  /// 还在产出 v1 形状全局参数的修改（预设、XMP 导入、AI 建议）：在文档的 v1 全局视图上执行 [f]，
  /// 全局部分写回文档（局部调整、修饰层不动）；[f] 新加的 v1 局部调整（输出归一化坐标，例如 AI
  /// 建议的渐变）按当前几何换到 C 后追加
  void applyV1Global(
    AdjustmentParams Function(AdjustmentParams g) f, {
    List<String>? labelKeys,
  }) {
    apply((d) {
      final g = f(d.v1Global);
      final next = d.withV1Global(g);
      if (g.locals.isEmpty) return next;
      return next.copyWith(
        locals: [...next.locals, ...convertV1Locals(d, g.locals)],
      );
    }, labelKeys: labelKeys);
  }

  /// 重新读取 sidecar 后载入（[doc] 为 null：磁盘上没有 sidecar，回到原图）：算一次可以撤销的
  /// 编辑，但不写回（图的文档已由调用方换成读到的内容）。开着的事务丢掉：再提交，图的文档又成了旧的那份。
  ///
  /// 载入的没有编辑、而同步模式里这一组有时，换成这一组的（[ShotsNotifier.joinGroup]）。原来也没有编辑的不进历史：
  /// 撤销一下，「没有编辑」就带给整组
  void applyLoaded(EditDocument? doc, {List<String> labelKeys = const ['sidecarReload']}) {
    _voidDrag();
    _dropTransaction();
    final path = state.path;
    if (path == null) return;
    final shots = ref.read(shotsNotifierProvider.notifier);
    if (SidecarV2.isDefaultDocument(doc) && shots.joinGroup(path)) {
      if (SidecarV2.isDefaultDocument(state.doc)) {
        state = _stateFor(path);
        return;
      }
      doc = shots.shotByPath(path)!.document;
    }
    final next = doc ?? _originalFor(path);
    if (next == null) {
      state = _stateFor(path);
      return;
    }
    final readOnly = _readOnlyFor(path, next);
    if (state.doc == null) {
      state = DocumentState(
        path: path,
        doc: next,
        history: [_entry(next, const [])],
        readOnly: readOnly,
      );
      return;
    }
    _record(next, labelKeys, save: false, writeShot: false);
    if (readOnly != state.readOnly) state = state.copyWith(readOnly: readOnly);
  }

  /// 批量同步把 [path] 的 [before] 换成了 [after]（revision 是 [before] 的 + 1；列表里的已由调用方换成同一个
  /// 对象）：算一次可以撤销的编辑，不看「保留编辑历史」开没开。原来留着历史、正停在 [before] 上的接在后面，
  /// 不然就是「之前、之后」两条
  void recordSynced(String path, EditDocument before, EditDocument after) {
    const labels = ['sync'];
    _keptAfterSync.add(path);
    if (path == state.path && state.doc != null) {
      applyLoaded(after, labelKeys: labels);
      return;
    }
    final saved = _saved[path];
    final history = _appended(
      saved != null && identical(saved.$1[saved.$2].doc, before)
          ? saved.$1.take(saved.$2 + 1)
          : [_entry(before, const [])],
      _entry(after, labels),
    );
    _saved[path] = (history, history.length - 1);
    // 切到了这一张、还没解码完：画面上还没有文档，现在有了
    if (path == state.path) state = _stateFor(path);
  }

  /// 不进历史地改写文档（污点修复搜到的源点写回、搜不到源点的那一笔撤掉：都是加那一笔的那一次编辑的一部分）：
  /// 当前版本和**每一条历史**里的文档都过一遍 [f]（没有要改的时它返回原来的对象）。
  ///
  /// - 改过的条目换新的 id（历史缩略图按 id 认：原来那张是改之前的内容）；标签、时间不变；revision 不变。
  /// - 改过之后与前一条内容相同的条目去掉——[f] 把那一条历史做的事整个撤掉了（搜不到源点的那一笔）：那一步不再
  ///   存在，不留一条什么都不做的历史。它之后的编辑照旧，撤销 / 重做在剩下的条目之间走；当前正好在被去掉的
  ///   那一条上时退到它前面的一条（内容相同）。
  /// - 当前版本变了就写回并安排保存。
  ///
  /// 事务开着、只读、没有文档时什么都不改，返回 false：**调用方要留着结果，等能改的时候再来**（事务结束、
  /// 只读解除时这里的状态会变）。以前的 `amend` 在这两种情况下静默地什么都不做，污点修复的源点就丢了。
  /// 能改时返回 true（哪一条都没有变也是 true）。[moved]：改过的条目的旧 id → 现在的 id 记在这里（去掉的那一条是它
  /// 前面那一条的）
  bool rewriteHistory(EditDocument Function(EditDocument doc) f, {Map<int, int>? moved}) {
    final path = state.path, cur = state.doc;
    if (path == null || cur == null || state.readOnly || state.inTransaction) return false;
    final old = state.history;
    final next = <DocHistoryEntry>[];
    var index = state.index;
    var changed = false;
    for (var i = 0; i < old.length; i++) {
      final e = old[i];
      final d = f(e.doc);
      if (identical(d, e.doc)) {
        next.add(e);
      } else {
        changed = true;
        // 这一条做的事被撤掉了（内容回到前一条）：去掉；当前就是它时退到前一条
        if (next.isEmpty || !next.last.doc.sameContent(d)) {
          next.add(DocHistoryEntry(id: _entryCounter++, doc: d, labelKeys: e.labelKeys, time: e.time));
        }
        moved?[e.id] = next.last.id;
      }
      if (i == state.index) index = next.length - 1;
    }
    if (!changed) return true;
    final doc = next[index].doc;
    state = state.copyWith(doc: doc, history: next, index: index);
    if (!identical(doc, cur)) _writeBack(path, doc, save: true, change: DocumentChange.amend);
    return true;
  }

  EditDocument? _originalFor(String path) {
    final src = ref.read(activeSourceInfoProvider) ?? SourceProbe.peek(path);
    return src == null ? null : EditDocument.original(src);
  }

  // ── 撤销 / 重做 ──

  /// 事务开着时先提交，再按提交之后的位置走：撤销只退掉这一次的修改
  void undo() {
    commit();
    jumpTo(state.index - 1);
  }

  void redo() {
    commit();
    jumpTo(state.index + 1);
  }

  /// 跳到第 [i] 条历史（历史面板点条目）。后面的条目保留，直到下一次新的编辑
  void jumpTo(int i) {
    commit();
    final path = state.path;
    if (path == null || state.readOnly) return;
    if (i < 0 || i >= state.history.length || i == state.index) return;
    _voidDrag();
    final doc = state.history[i].doc;
    state = state.copyWith(doc: doc, index: i);
    _writeBack(path, doc, save: true, change: DocumentChange.history);
  }

  /// 清空历史（只留当前版本）
  void clearHistory() {
    commit();
    final doc = state.doc;
    if (doc == null) return;
    final path = state.path;
    if (path != null) {
      _saved.remove(path);
      _keptAfterSync.remove(path);
    }
    state = state.copyWith(history: [_entry(doc, const [])], index: 0);
  }

  // ── 内部 ──

  DocHistoryEntry _entry(EditDocument doc, List<String> labels) =>
      DocHistoryEntry(
        id: _entryCounter++,
        doc: doc,
        labelKeys: labels,
        time: DateTime.now(),
      );

  void _record(
    EditDocument doc,
    List<String> labels, {
    required bool save,
    bool writeShot = true,
  }) {
    final path = state.path;
    if (path == null) return;
    final prevRevision = state.history.isEmpty
        ? 0
        : state.history[state.index].doc.revision;
    final next = doc.revision == prevRevision + 1
        ? doc
        : doc.copyWith(revision: prevRevision + 1);
    final history = _appended(state.history.take(state.index + 1), _entry(next, labels));
    state = state.copyWith(
      doc: next,
      inTransaction: false,
      history: history,
      index: history.length - 1,
    );
    if (writeShot) _writeBack(path, next, save: save);
  }

  /// 最多 [maxHistory] 条，满了去掉最老的
  static List<DocHistoryEntry> _appended(Iterable<DocHistoryEntry> history, DocHistoryEntry entry) {
    final next = [...history, entry];
    final drop = next.length - maxHistory;
    if (drop > 0) next.removeRange(0, drop);
    return next;
  }

  void _writeBack(
    String path,
    EditDocument doc, {
    required bool save,
    DocumentChange change = DocumentChange.edit,
  }) {
    ref.read(shotsNotifierProvider.notifier).commitDocument(path, doc, change: change);
    if (save) ref.read(sidecarSyncProvider.notifier).schedule(path);
  }
}

final documentProvider = NotifierProvider<DocumentNotifier, DocumentState>(
  DocumentNotifier.new,
);

/// 当前图解码出的源图网格（规范空间 C，§3.1.2）。RAW：`e4pix_decode_preview` 的元数据里的
/// S0 与 LibRaw flip；标准图：解码出的网格。不是当前图、或还没解码完时为 null。
/// [DocumentNotifier] 只从这里知道「当前图解码好了、网格是多少」（测试覆盖它代替真实解码）
final activeSourceInfoProvider = Provider<SourceInfo?>((ref) {
  final st = ref.watch(imageNotifierProvider).value;
  final path = ref.watch(activeShotPathProvider);
  if (st == null || st.path != path) return null;
  return decodedSourceInfo(st);
});

/// 解码结果的源图描述。文档记录的解码器是导出用的 AHD（网格与预览的 PPG 相同，S4）
SourceInfo decodedSourceInfo(DecodedImageState st) {
  final m = st.metadata;
  final info = RawFormats.isStandard(st.path)
      ? m?.standardSourceInfo()
      : m?.rawSourceInfo(
          librawVersion: SourceProbe.librawVersion(),
          demosaic: Demosaic.ahd,
        );
  return info ?? SourceInfo(st.width, st.height);
}

// ── 对比原图 ──

class CompareBypassNotifier extends Notifier<bool> {
  @override
  bool build() => false;
  void set(bool v) => state = v;
}

final compareBypassProvider = NotifierProvider<CompareBypassNotifier, bool>(
  CompareBypassNotifier.new,
);

/// 预览实际渲染的文档：按住对比时是原图；几何不匹配（只读）时按比例换到解码出的网格上显示
/// （不保存，「按比例重映射」之后才写回）
final renderDocumentProvider = Provider<EditDocument?>((ref) {
  final doc = ref.watch(documentProvider.select((s) => s.doc));
  if (doc == null) return null;
  final src = ref.watch(activeSourceInfoProvider);
  final shown = src != null && !doc.source.sameGrid(src) ? doc.retarget(src) : doc;
  if (ref.watch(compareBypassProvider) ||
      ref.watch(compareViewModeProvider) == CompareViewMode.hold) {
    return EditDocument.original(shown.source);
  }
  return shown;
});

/// 对 [renderDocumentProvider] 做拖拽感知的节流（渲染组件专用）：滑块拖动中最多 33 ms 更新一次，
/// 松手时立即给出最终值
class _DebouncedDocumentNotifier extends Notifier<EditDocument?> {
  final _debouncer = Debouncer();

  /// 拖动中上一次给出文档的时刻（单调时钟，[monotonicNow]）；null = 下一步马上给。不按系统时间记：系统时间
  /// 往回调之后「离上一次还不到 33 ms」会一直成立，每一步都被推迟到「33 ms + 调回去的那么久」之后——预览在松手
  /// 之前不再更新（阶段 6 审查的收尾）
  Duration? _lastEmit;
  bool _isDragging = false;

  static const _interval = Duration(milliseconds: 33);

  @override
  EditDocument? build() {
    ref.onDispose(_debouncer.dispose);
    ref.listen<bool>(isUserDraggingSliderProvider, (prev, next) {
      _isDragging = next;
      if (prev == true && !next) {
        _debouncer.cancel();
        _lastEmit = null;
        state = ref.read(renderDocumentProvider);
      }
    });
    ref.listen<EditDocument?>(renderDocumentProvider, (prev, next) {
      if (identical(prev, next)) return;
      if (!_isDragging) {
        _lastEmit = null;
        state = next;
        return;
      }
      final last = _lastEmit;
      final elapsed = last == null ? _interval : monotonicNow() - last;
      if (elapsed >= _interval) {
        _lastEmit = monotonicNow();
        state = next;
        return;
      }
      _debouncer.run(_interval - elapsed, () {
        _lastEmit = monotonicNow();
        state = ref.read(renderDocumentProvider);
      });
    });
    return ref.read(renderDocumentProvider);
  }
}

final debouncedDocumentProvider =
    NotifierProvider<_DebouncedDocumentNotifier, EditDocument?>(
      _DebouncedDocumentNotifier.new,
    );
