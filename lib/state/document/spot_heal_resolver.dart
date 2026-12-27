import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/document/document.dart';
import '../../core/geometry/vec.dart';
import '../../core/registry/spot_heal_edits.dart';
import '../../render/graph/shader_registry.dart';
import '../../render/graph/v2/doc_executor.dart';
import '../providers.dart';

/// 要告诉用户一声的事（界面上是提示条，与 `SidecarService.notices` 同一种）
enum EditNoticeKind {
  /// 污点修复搜不到合适的源点：这一笔已经从文档和历史里撤掉
  spotHealNoSource,

  /// 污点修复的搜索出错（重试之后仍然不行）：这一笔留在文档里、没有画出来，下次打开这张图时再搜
  spotHealFailed,

  /// 联机来的新照片不合现在的筛选：留在条里，没有切过去
  newShotHidden,

  /// 一批导完，有几张（[EditNotice.count]）没有导出
  exportFailed,

  /// 一批导完，有几张（[EditNotice.count]）导出了、选区数据缺失；只有一张时 [EditNotice.name] 是它的文件名
  exportSelectionMissing,
}

/// 一条提示（每条是一个新对象：连着两条同样的提示也各自送到）
class EditNotice {
  final EditNoticeKind kind;
  final int count;
  final String? name;
  EditNotice(this.kind, {this.count = 0, this.name});
}

class EditNotices {
  static final _controller = StreamController<EditNotice>.broadcast();

  static Stream<EditNotice> get stream => _controller.stream;

  static void add(EditNoticeKind kind, {int count = 0, String? name}) =>
      _controller.add(EditNotice(kind, count: count, name: name));
}

final editNoticesProvider = StreamProvider<EditNotice>((ref) => EditNotices.stream);

/// [SpotHealResolver] 的状态
@immutable
class SpotHealResolveState {
  /// 正在搜的那一笔
  final NodeId? searching;

  /// 搜完了、还没能写进文档的笔画数（事务开着、只读）
  final int waiting;

  const SpotHealResolveState({this.searching, this.waiting = 0});

  bool get idle => searching == null && waiting == 0;
}

/// 污点修复的源点：搜索和写回（阶段 7c；§3.1.8 resolveOnCommit）。
///
/// 没有源点（`SpotHealData.pending`）的污点修复在渲染里是跳过的，画面上等于没有这一笔：这里负责让每一笔这样的
/// 笔画都得到源点、写进文档，或者被撤掉。它看的是**当前文档**，不是「刚画完」这一个时刻：刚画的一笔、搜索回来之前
/// 就存了盘 / 应用被关掉的文档再打开、v1 迁移来的笔画，走的是同一条路。
///
/// - **搜**：当前文档里按顺序第一笔没有源点、也还没有结果的，搜一次（`DocRenderExecutor.searchSpotHeal`：只渲染
///   笔画周围、走渲染缓存、登记在调度器的整图预览那一档、在检查点上让路，打分在 isolate 里）。一次只搜一笔：
///   后面的一笔在前面的结果之上搜（与原来渲染时逐笔解析的顺序相同），所以连着画的几笔按画的顺序出现。
/// - **写回不能丢**：结果先记在这里。能写的时候（没有事务、不是只读）用 `DocumentNotifier.rewriteHistory` 写进
///   **那时的文档里的同一笔**（按笔画 id 找）和每一条带着它的历史；事务开着（搜索还没回来就开始了下一笔、拖着
///   滑块）、只读时留着，文档状态一变再试。那一笔已经不在当前文档里（被撤销、删除）时丢掉结果——重做之后它又是
///   没有源点的一笔，重新搜。
/// - **搜不到合适的源点**：提示一次（[EditNoticeKind.spotHealNoSource]），这一笔从当前文档和每一条历史里去掉（加它的
///   那一条历史回到没有它的内容、从历史里消失；它之后的编辑保留）。不再写回「偏移为 0」的源点。
/// - **出错**（shader 没备好、纹理太大、渲染失败）：隔半秒重试，一共 3 次；还不行就提示一次
///   （[EditNoticeKind.spotHealFailed]），这一笔留在文档里（没有画出来），画面上它的笔迹撤掉，这一次会话里不再试，
///   下次打开这张图时再搜。
/// - **换图**：在搜的那一次取消，没写进去的结果丢掉（文档里那一笔仍是没有源点的：切回来时重新搜）。
/// - **历史快照**（`doc.snapshots`，历史画笔和「恢复历史画面」共用）：同一笔（同一个 id）到处只有一个结果——写回、
///   撤掉都连同每一条历史里每个快照中的这一笔（[SpotHealEdits]；快照记的是那一刻的文档，那一刻这一笔已经画下了）。
///   只剩在快照里的一笔（它所在的层删了、快照是更早的版本存下的）照样搜：在那个快照那一刻的内容上搜；别处已经有
///   源点的一笔直接用那个源点，不再搜。
///
/// 导出不靠这里（它不经过界面）：`Exporter` 自己在导出的源图上先解析完再渲染（快照里的同样）
class SpotHealResolver extends Notifier<SpotHealResolveState> {
  static const _retryDelay = Duration(milliseconds: 500);
  static const _maxTries = 3;

  String? _path;

  /// 搜完了、还没写进文档的结果（按搜的先后）：偏移；搜不到时是 [_Found.none]
  final _results = <NodeId, _Found>{};

  /// 这一次会话里不再试的笔画（出错）
  final _gaveUp = <NodeId>{};
  final _tries = <NodeId, int>{};
  NodeId? _searching;

  /// 换图、销毁时加一：在途的搜索按它知道自己不作数了
  int _gen = 0;
  bool _pumpQueued = false;
  bool _disposed = false;
  Timer? _retry;

  DocRenderExecutor? _executor;
  ShaderRegistry? _executorShaders;

  /// 测试：搜完一笔（写回之前）调用
  @visibleForTesting
  void Function(NodeId stroke, Vec2? offset)? debugOnSearched;

  /// 测试：搜索开始之前等它（让结果在测试安排好的时刻回来）
  @visibleForTesting
  Future<void> Function(NodeId stroke)? debugBeforeSearch;

  @override
  SpotHealResolveState build() {
    ref.listen(documentProvider, (_, _) => _queuePump());
    ref.listen(previewSourceProvider, (_, _) => _queuePump());
    ref.listen(shaderRegistryProvider, (_, _) => _queuePump());
    ref.onDispose(() {
      _disposed = true;
      _gen++;
      _retry?.cancel();
    });
    _queuePump();
    return const SpotHealResolveState();
  }

  /// 文档、源图、shader 变了：下一拍看一遍（文档的监听里不直接改文档）
  void _queuePump() {
    if (_pumpQueued || _disposed) return;
    _pumpQueued = true;
    scheduleMicrotask(() {
      _pumpQueued = false;
      if (!_disposed) _pump();
    });
  }

  void _publish() {
    final next = SpotHealResolveState(searching: _searching, waiting: _results.length);
    if (next.searching != state.searching || next.waiting != state.waiting) state = next;
  }

  void _pump() {
    final st = ref.read(documentProvider);
    if (st.path != _path) {
      // 换图：在搜的取消；没写进去的结果丢掉（那张图的文档里它们仍是没有源点的）
      _path = st.path;
      _gen++;
      _searching = null;
      _results.clear();
      _gaveUp.clear();
      _tries.clear();
      _retry?.cancel();
    }
    final current = st.doc;
    if (current == null) {
      _publish();
      return;
    }
    // 同一笔在别处（当前修饰层、另一个快照）已经有源点：不用再搜，那就是它的结果（快照在源点回来之前拍下、回来之后
    // 才进文档；更早的版本只写回了当前修饰层）
    for (final id in current.pendingSpotHeals) {
      if (_results.containsKey(id)) continue;
      final known = current.spotHealOffsetOf(id);
      if (known != null) _results[id] = _Found(known);
    }
    if (_results.isNotEmpty && !st.readOnly && !st.inTransaction) _flush();
    _publish();
    if (_searching != null) return;
    // 只读（sidecar 记的网格与这张图对不上）时不搜：结果写不进去，文档也不在这张图的网格上
    final now = ref.read(documentProvider);
    final doc = now.doc;
    if (doc == null || now.readOnly) return;
    final next = _firstUnresolved(doc);
    if (next == null) return;
    final source = ref.read(previewSourceProvider);
    final shaders = ref.read(shaderRegistryProvider).value;
    if (source == null || shaders == null) return;
    // 换照片时文档先换、图后到：还不是这一张的图，拿它搜到的源点会写进这一张。图到了 previewSourceProvider
    // 会变，那时再来
    if (ref.read(activeSourceInfoProvider) == null) return;
    if (!identical(_executorShaders, shaders)) {
      _executorShaders = shaders;
      _executor = DocRenderExecutor(shaders, cache: ref.read(renderCacheProvider));
    }
    unawaited(_search(next, _withKnown(doc), source, _gen));
  }

  /// [doc] 里按顺序第一笔没有源点、这里也还没有结果的污点修复：先看当前修饰层，再看只在快照里的
  /// （[SpotHealEdits.pendingSpotHeals]）
  NodeId? _firstUnresolved(EditDocument doc) {
    for (final id in doc.pendingSpotHeals) {
      if (_results.containsKey(id) || _gaveUp.contains(id)) continue;
      return id;
    }
    return null;
  }

  /// [doc] 里已经搜到、还没写进去的源点先填上（当前修饰层和快照）：后面的一笔在它们的结果之上搜
  EditDocument _withKnown(EditDocument doc) {
    var out = doc;
    for (final e in _results.entries) {
      final o = e.value.offset;
      if (o != null) out = out.withSpotHealOffset(e.key, o);
    }
    return out;
  }

  Future<void> _search(NodeId id, EditDocument doc, ui.Image image, int gen) async {
    _searching = id;
    _publish();
    final ticket = ref.read(renderSchedulerProvider).begin(RenderLane.preview);
    try {
      final before = debugBeforeSearch;
      if (before != null) await before(id);
      await ticket.turn();
      if (gen != _gen) return;
      // 这一笔在当前修饰层里：在文档上搜；只在快照里：在那个快照那一刻的内容上搜
      final target = doc.spotHealSearchDocument(id) ?? doc;
      final offset = await _executor!.searchSpotHeal(
        target,
        id,
        CanonicalSource(image, doc.source),
        isCancelled: () => gen != _gen,
        pause: ticket.pause,
      );
      if (gen != _gen) return;
      debugOnSearched?.call(id, offset);
      _results[id] = _Found(offset);
    } on DocRenderCancelled {
      if (gen != _gen) return;
      // 还是这张照片，宽照片的那张图已经放掉了像素（切走又马上切回来：重新解码完之前仍是旧的那张）：新的图到了再搜
      _searching = null;
      _publish();
      if (!identical(ref.read(previewSourceProvider), image)) _queuePump();
      return;
    } catch (e, st) {
      if (gen != _gen) return;
      final n = (_tries[id] ?? 0) + 1;
      _tries[id] = n;
      debugPrint('[SpotHealResolver] search failed ($n/$_maxTries): $e\n$st');
      if (n >= _maxTries) {
        _gaveUp.add(id);
        EditNotices.add(EditNoticeKind.spotHealFailed);
        // 这一笔不会画出来了：它的笔迹不留在画面上
        ref.read(viewportRenderProvider.notifier).dropKeptTrace(id);
      } else {
        _retry?.cancel();
        _retry = Timer(_retryDelay, _queuePump);
        // 重试之前不接着搜别的（后面的笔画要在这一笔的结果之上搜）
        _searching = null;
        _publish();
        return;
      }
    } finally {
      ticket.end();
    }
    if (gen != _gen) return;
    _searching = null;
    _publish();
    _queuePump();
  }

  /// 用 [f] 改写当前修饰层、每一条历史和它们的每个快照，历史面板里设着的源跟着改；现在不能改时什么都不做，返回 false
  bool _rewrite(EditDocument Function(EditDocument d) f) {
    final moved = <int, int>{};
    if (!ref.read(documentProvider.notifier).rewriteHistory(f, moved: moved)) return false;
    ref.read(historyPanelProvider.notifier).followRewrite(f, moved);
    return true;
  }

  /// 把搜完的结果写进文档（现在能写）。按搜的先后；哪一笔写不进去（文档这时又不能改了）就停在那里
  void _flush() {
    for (final id in [..._results.keys]) {
      final found = _results[id]!;
      final st = ref.read(documentProvider);
      final doc = st.doc;
      if (doc == null) return;
      if (!doc.hasPendingSpotHeal(id)) {
        // 那一笔已经不在当前文档里（撤销、删除了，快照里也没有），或者已经有了源点：结果丢掉
        _results.remove(id);
        continue;
      }
      // 同一笔到处一个结果：别处已经有源点时用它（搜的结果回来之前别处已经填上了的少见情形），否则用搜到的
      final offset = doc.spotHealOffsetOf(id) ?? found.offset;
      final bool ok;
      if (offset != null) {
        ok = _rewrite((d) => d.withSpotHealOffset(id, offset));
      } else {
        final layer = _layerAddedWith(st.history, id);
        ok = _rewrite((d) => d.withoutPendingSpotHeal(id, layer: layer));
        if (ok) EditNotices.add(EditNoticeKind.spotHealNoSource);
      }
      if (!ok) return;
      _results.remove(id);
    }
  }

  /// 笔画 [id] 是不是连同它所在的修饰层一起加进文档的（画它的时候文档里还没有可以放的层）：是的话给出那一层的
  /// id。看历史里第一条带着它的和它前面的一条
  static NodeId? _layerAddedWith(List<DocHistoryEntry> history, NodeId id) {
    NodeId? layerOf(EditDocument d) {
      for (final l in d.retouch.layers) {
        if (!l.isPlaceholder && l.strokes.any((s) => s.id == id)) return l.id;
      }
      return null;
    }

    for (var i = 0; i < history.length; i++) {
      final layer = layerOf(history[i].doc);
      if (layer == null) continue;
      if (i == 0) return null;
      final before = history[i - 1].doc;
      return before.retouch.layers.any((l) => l.id == layer) ? null : layer;
    }
    return null;
  }
}

class _Found {
  /// 搜到的偏移；搜不到合适的源点时为 null
  final Vec2? offset;
  const _Found(this.offset);
}

final spotHealResolverProvider = NotifierProvider<SpotHealResolver, SpotHealResolveState>(SpotHealResolver.new);
