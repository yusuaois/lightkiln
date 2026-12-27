// 阶段 7（无极画笔交互）的基线：`"s7": true` 时 s8_perf_main.dart 打开合成文档之后跑这里的场景，
// 不跑原来的 1 / 4 / 7（5、2、6 照旧跑：文档先旋转 90° 并带拉直，与阶段 6 的数字同一个条件）。
//
// 只用公开的 provider 和 overlay 的 painter 上公开给测试看的字段。**局部画笔从阶段 7b 起没有示意**（涂抹中画面上是
// 真实的效果，由预览区的实时会话出）：它的「示意」各项量的是**真实结果**——画面上的实时结果里这一笔已经有几个点
// （`ViewportRenderNotifier.debugLiveShownPoints`）。字段名不变（hintLatency…、downToFirstHintFrameMs、
// strokeFirstHintFrameMs），与 7b 之前的基线（它自己那一版脚本，量示意）按同一个名字对照。修饰工具到 7c 之前仍是示意。
// 量的东西（`docs/plan/07-stage7-plan.md` 第 1 节「基线」）：
//   1 画一笔的延迟：指针事件 → **包含这个点的示意 / 真实结果**上屏（不是「下一帧」）；
//   2 涂抹期间界面线程 / 栅格线程的帧时间；
//   3 松手 → 最终画面上屏（局部画笔、仿制、修复、污点修复；污点修复的搜索单列）；
//   4 松手前最后一帧示意与提交后最终画面的差（`"s7Diff": true`，截屏比较）；
//   5 拖渐变手柄时蒙版提示落后手柄多少；
//   6 界面线程上的准备（CPU 采样：连画、按住撤销、连续平移这三段里界面线程的时间花在哪些函数上）；
//   7 拖滑块时粗一层的第一步：刚平移完 / 刚改完 / 空闲之后；
//   8 连画 10 笔、按住撤销。
part of 's8_perf_main.dart';

final bool _s7 = (_cfg['s7'] as bool?) ?? const bool.fromEnvironment('S7');

/// `"s7Only": "stroke,gradient"`：只跑这些子项（stroke / gradient / coarse / multi / undo / ready / prep / pan / fit / diff /
/// afterpan / hold / clone / clonepan / heal / healpan / spot / spotmax / spotgeom / history）。diff、pan、afterpan、hold、
/// clonepan、heal、healpan、spot、spotmax、spotgeom、history 要点名才跑（修复的那两组是 7c 第二个会话加的：不进默认的一套，原来各行的先后和落笔时的文档不变；
/// 污点修复的四组是第三个会话加的：`spot` = 脚本原来的那一笔，1:1 和适应窗口各一笔；`spotmax` = 放到最大、半径
/// ≤ 8 个 C 像素（搜索的 frame 是全尺寸），一笔短的、一笔脚本原来那样的；`spotdrag` = 1:1 松手之后马上拖曝光，
/// 对照同一份里没有在途搜索的拖动；`spot5` = 1:1 连着画 5 笔。每一笔 / 每一组量完就撤销；`history` 是第四个会话上半加的
/// 历史画笔，照仿制那几组：1:1 和适应窗口各有选中后的第一笔、备好的笔每份 8 笔、连画 10 笔——源是「改曝光之前」那一条
/// 历史，开始时改一次曝光、之后不改回；`spotgeom` 是同一次加的带几何校正的污点修复（几何由 `"s7Geom"` 选：`persp` /
/// `lens` / 默认的旋转 + 拉直），1:1 和 4 倍各点一下 ×5、0.5 s 一笔 ×5）；`restore`：恢复历史画面的画笔（[_restore1to1]、
/// [_restoreFit]），要点名才跑，与同一份里的 `stroke`、`multi`、`ready` 比；`resize`：改大小之后的下一笔（[_resizeGroup]），
/// 要点名才跑，`"s7ResizeTools": "dodge,local"` 只跑这几支画笔；`long`：一笔画很久，每 200 个点一段的帧时间
/// （[_longGroup]），要点名才跑；`range`：拖范围组件的滑块（[s7Range]：明亮度范围的上端、颜色范围的「范围」1 个 /
/// 4 个颜色，1:1 和适应窗口各一遍），要点名才跑；`restroke`：改画过的一笔的大小，和拖「数量」对照（[s7Restroke]，
/// 1:1 和适应窗口各 `"s7RestrokeReps"` 遍，默认 3），要点名才跑；`gate`：自动蒙版关着、开着各画同样的几笔（[_gateGroup]），
/// 要点名才跑
final Set<String> _s7Only = ((_cfg['s7Only'] as String?) ?? '').split(',').where((e) => e.isNotEmpty).toSet();
bool _s7Has(String k) => _s7Only.isEmpty
    ? !const {'diff', 'pan', 'afterpan', 'fitb', 'fitprep', 'clonepan', 'heal', 'healpan', 'history', 'restore'}
          .contains(k)
    : _s7Only.contains(k);

/// `"s7Geom": "none"`：不先旋转 90° + 拉直（默认与 S8 相同：先跑场景 5）；`"persp"` / `"lens"`：换成透视（垂直、水平各 25）/
/// 镜头的畸变校正（k1 = −0.08）
final String _s7Geom = (_cfg['s7Geom'] as String?) ?? 's8';

/// `"s7ArmWaitMs": 1000`：画一笔的场景（`s7_stroke_*`）里，选中 / 切换到工具之后多等这么久再落笔。默认 0：选中后 4 帧
/// 就落笔——量到的是「刚选中 / 刚切换工具后的第一笔」，这时界面线程还在做选中触发的准备（阶段 7a：Windows 上这一笔的
/// 第一帧比稳定下来的笔晚一两帧）。**默认的做法保留，不要为了数字好看改成多等**；带这个开关再跑一遍得到的是
/// 「稳定下来的笔」，两种分开报
final int _s7ArmWaitMs = (_cfg['s7ArmWaitMs'] as int?) ?? 0;

// ── 每帧的钩子：这一帧画完之后看 painter 手里是什么 ──

void Function(int t)? _frameHook;
bool _frameHookInstalled = false;

void _installFrameHook() {
  if (_frameHookInstalled) return;
  _frameHookInstalled = true;
  // 排在 WidgetsBinding 自己的持久回调（build / layout / paint）之后：这一帧的 painter 已经换好
  SchedulerBinding.instance.addPersistentFrameCallback((_) => _frameHook?.call(_now()));
}

/// 帧回调里记的时刻 [t] 所在的那一帧栅格化完成的时刻；那一帧没有报上来（构建了但没有栅格化：被丢掉）时为 null。
///
/// 帧回调排在 `drawFrame` 之后，而引擎记的 buildFinish 是 `render()` 那一刻：之后还有 flushSemantics 和
/// finalizeTree（这一帧有控件卸载 / 换掉时不止 0.3 ms，手机上常见）。原来按「t 落在 [buildStart, buildFinish] ± 0.3 ms」
/// 找，这种帧就找不到，`downToFirstHintFrameMs` 成了 null（7a 的手机 / 平板轮次里约三分之一）。现在取「buildStart 不晚于
/// t 的最后一帧」，它的 buildFinish 比 t 早 [_frameTailMaxUs] 以上才算 t 那一帧没有报上来。[tailUs] 给出 t − buildFinish
int? _rasterDoneOfFrameAt(int t, {void Function(int tailUs)? tailUs}) {
  ui.FrameTiming? best;
  var bestStart = -1 << 62;
  for (final f in _timings) {
    final b = f.timestampInMicroseconds(ui.FramePhase.buildStart) + _clockOffset;
    if (b <= t + 300 && b > bestStart) {
      best = f;
      bestStart = b;
    }
  }
  if (best == null) return null;
  final tail = t - (best.timestampInMicroseconds(ui.FramePhase.buildFinish) + _clockOffset);
  tailUs?.call(tail);
  if (tail > _frameTailMaxUs) return null;
  return best.timestampInMicroseconds(ui.FramePhase.rasterFinish) + _clockOffset;
}

/// 帧回调比那一帧的 buildFinish 最多晚多少还算同一帧（微秒）。120 Hz 下相邻两帧的 buildFinish 隔 8.3 ms
const _frameTailMaxUs = 4000;

// ── overlay ──

/// 局部调整 / 修饰工具 overlay 里那个 CustomPaint 的渲染对象（它的本地坐标就是 overlay 的显示坐标）
RenderCustomPaint? _overlayPaint({required bool retouch}) {
  RenderCustomPaint? found;
  void inner(Element e) {
    if (found != null) return;
    final ro = e.renderObject;
    if (e.widget is CustomPaint && ro is RenderCustomPaint) {
      final p = ro.painter;
      if (retouch ? p is RetouchOverlayPainter : p is LocalMaskOverlayPainter) {
        found = ro;
        return;
      }
    }
    e.visitChildren(inner);
  }

  void outer(Element e) {
    if (found != null) return;
    final w = e.widget;
    if (retouch ? w is RetouchOverlay : w is LocalMaskOverlay) {
      e.visitChildren(inner);
      return;
    }
    e.visitChildren(outer);
  }

  WidgetsBinding.instance.rootElement?.visitChildren(outer);
  return found;
}

Rect _globalRectOf(RenderBox box) => MatrixUtils.transformRect(box.getTransformTo(null), Offset.zero & box.size);

/// 全局坐标 → 规范空间 C（与 overlay 自己的 `_toC` 相同的换算）
Vec2? _globalToCanon(RenderBox paintBox, Offset global) {
  final chain = c.read(documentProvider).doc!.chain;
  final view = ViewTransform(outputSize: chain.sizeOf(GeoSpace.output), displaySize: paintBox.size);
  return chain.toCanonical(view.displayToOutput(paintBox.globalToLocal(global)));
}

/// 这一帧的示意盖到 overlay 本地坐标的哪个 x（合成的笔画 x 单调增）；没有示意时为 null。
/// 局部画笔（阶段 7b 起）：画面上的真实结果里这一笔已经有几个点，换成第几个事件的 x（[localX]：各个事件的 x）
/// 与 [_hintMaxX] 相同，但局部画笔看的是画面上的**反馈**（真实结果或者笔迹，7b 第四段）包含到第几个点
double? _feedbackMaxX(CustomPainter? painter, List<double> localX) {
  if (painter is LocalMaskOverlayPainter || _retouchIsLive(painter)) {
    final n = c.read(viewportRenderProvider.notifier).debugFeedbackShownPoints;
    return n <= 0 || localX.isEmpty ? null : localX[math.min(n, localX.length) - 1];
  }
  return _hintMaxX(painter, localX);
}

/// 修饰工具的这一笔正由预览区的实时会话出画面（阶段 7c 起的仿制、历史画笔：落笔到松手占着实时那一档，overlay 不画
/// 示意）。7c 之前的代码、修复和污点修复：不是，看 overlay 自己画的示意
bool _retouchIsLive(CustomPainter? painter) =>
    // ignore: invalid_use_of_visible_for_testing_member
    painter is RetouchOverlayPainter && c.read(viewportRenderProvider.notifier).debugHoldsLiveLane;

/// [recs] 里第一帧有内容的那一帧画完，距 [down] 多少毫秒（与「刚平移完」的口径相同）
double? _firstFrameMs(List<(int, double?)> recs, int down) {
  for (final r in recs) {
    if (r.$2 == null) continue;
    final done = _rasterDoneOfFrameAt(r.$1);
    if (done != null) return _r((done - down) / 1000);
  }
  return null;
}

double? _hintMaxX(CustomPainter? painter, List<double> localX) {
  if (painter is LocalMaskOverlayPainter || _retouchIsLive(painter)) {
    final n = c.read(viewportRenderProvider.notifier).debugLiveShownPoints;
    return n <= 0 || localX.isEmpty ? null : localX[math.min(n, localX.length) - 1];
  }
  // 修饰工具的 overlay 自己不画这一笔（阶段 7c 起由预览区画）：没有交给预览区时没有示意
  return null;
}

// ── 合成指针事件 ──

typedef _Synth = ({List<int> at, List<double> lagMs, int down, int up});

PointerDeviceKind get _strokeKind => _s7Stylus ? PointerDeviceKind.stylus : PointerDeviceKind.touch;

/// 120 Hz 合成触摸事件画一笔（`"s7Stylus": true` 时是笔的事件）：[n] 个事件，第 i 个在全局坐标 [pos]`(i)`。落下后
/// 立即移动。[beforeUp]：最后一个事件之后、抬笔之前做的事（手指还按着）
Future<_Synth> _synthStroke(
  Offset Function(int i) pos,
  int n, {
  int pointer = 7,
  Future<void> Function()? beforeUp,
}) async {
  final at = <int>[], lag = <double>[];
  // 压力的场景（`"s7Pressure"`）：一笔里 0.2 → 0.8 → 0.2，范围 [0, 1]；否则照旧是 1、范围 [1, 1]（没有压力的设备）
  final pressed = _s7Pressure != null;
  final pMin = pressed ? 0.0 : 1.0;
  double pressure(int i) => pressed ? 0.2 + 0.6 * (1 - (2 * i / math.max(1, n - 1) - 1).abs()) : 1.0;
  _recPointer?.call('down', pos(0));
  final down = _now();
  GestureBinding.instance.handlePointerEvent(PointerDownEvent(
      pointer: pointer, position: pos(0), kind: _strokeKind, pressure: pressure(0), pressureMin: pMin, pressureMax: 1,
      timeStamp: Duration(microseconds: down)));
  at.add(down);
  final start = _now();
  var sent = 1;
  final done = Completer<void>();
  Timer.periodic(const Duration(milliseconds: 2), (timer) {
    final now = _now();
    while (sent < n && start + (sent * 1e6 / 120).round() <= now) {
      final want = start + (sent * 1e6 / 120).round();
      final prev = pos(sent - 1), cur = pos(sent);
      _recPointer?.call('move', cur);
      GestureBinding.instance.handlePointerEvent(PointerMoveEvent(
          pointer: pointer, position: cur, delta: cur - prev, kind: _strokeKind,
          pressure: pressure(sent), pressureMin: pMin, pressureMax: 1, timeStamp: Duration(microseconds: want)));
      at.add(_now());
      lag.add((_now() - want) / 1000);
      sent++;
    }
    if (sent >= n) {
      timer.cancel();
      done.complete();
    }
  });
  await done.future;
  if (beforeUp != null) await beforeUp();
  _recPointer?.call('up', pos(n - 1));
  final up = _now();
  GestureBinding.instance.handlePointerEvent(PointerUpEvent(
      pointer: pointer, position: pos(n - 1), kind: _strokeKind, timeStamp: Duration(microseconds: up)));
  return (at: at, lagMs: lag, down: down, up: up);
}

/// 每个事件 → 包含它的示意上屏：帧回调记下的 [recs]（时刻、示意盖到的 x）里第一帧「晚于事件、而且盖到了这个点」
List<double> _hintLatency(List<int> eventAt, List<double> localX, List<(int, double?)> recs) {
  final out = <double>[];
  var j = 0;
  for (var i = 0; i < eventAt.length; i++) {
    while (j < recs.length) {
      final (t, x) = recs[j];
      if (t >= eventAt[i] && x != null && x >= localX[i] - 0.05) break;
      j++;
    }
    if (j >= recs.length) break;
    // 那一帧被丢掉了（没有栅格化）：这个点是随后第一帧真正画出来的帧上屏的
    int? done;
    for (var k = j; k < recs.length && done == null; k++) {
      final x = recs[k].$2;
      if (x == null || x < localX[i] - 0.05) continue;
      done = _rasterDoneOfFrameAt(recs[k].$1);
    }
    if (done == null) break;
    out.add((done - eventAt[i]) / 1000);
  }
  return out;
}

/// 原来的口径（S8 场景 3）：每个事件之后第一个 vsync 的那一帧栅格化完成（示意里有没有这个点不管）
List<double> _nextFrameLatency(List<int> eventAt) {
  final fs = [..._timings]..sort((a, b) => a.timestampInMicroseconds(ui.FramePhase.vsyncStart)
      .compareTo(b.timestampInMicroseconds(ui.FramePhase.vsyncStart)));
  final lat = <double>[];
  var j = 0;
  for (final te in eventAt) {
    while (j < fs.length && fs[j].timestampInMicroseconds(ui.FramePhase.vsyncStart) + _clockOffset < te) {
      j++;
    }
    if (j >= fs.length) break;
    lat.add((fs[j].timestampInMicroseconds(ui.FramePhase.rasterFinish) + _clockOffset - te) / 1000);
  }
  return lat;
}

// ── 文档里有没有这一笔 ──

enum S7Tool { local, clone, heal, spotHeal, history, restore, dodge }

/// 画进局部调整的蒙版的画笔：局部画笔、恢复历史画面和减淡走同一条路（同一个 overlay）
bool _paintsLocal(S7Tool t) => t == S7Tool.local || t == S7Tool.restore || t == S7Tool.dodge;

RetouchToolKind _kindOf(S7Tool t) => switch (t) {
  S7Tool.clone => RetouchToolKind.clone,
  S7Tool.heal => RetouchToolKind.heal,
  S7Tool.spotHeal => RetouchToolKind.spotHeal,
  S7Tool.history => RetouchToolKind.history,
  S7Tool.local || S7Tool.restore || S7Tool.dodge => throw StateError(t.name),
};

int _retouchCount(EditDocument? d) => d == null ? -1 : d.retouchStrokes.length;

int _localStrokes(EditDocument? d, NodeId id) {
  if (id == _byTool) {
    final made = _madeByTool(d);
    return made == null ? 0 : _localStrokes(d, made);
  }
  final l = d?.localById(id);
  if (l == null) return -1;
  return l.components.whereType<BrushComponent>().fold(0, (n, b) => n + b.strokes.length);
}

/// 最后一条修饰笔画是不是还没选定源点的污点修复
bool _lastSpotPending(EditDocument? d) {
  if (d == null) return false;
  RetouchStroke? last;
  for (final s in d.retouchStrokes) {
    last = s;
  }
  return last != null && last.data == SpotHealData.pending;
}

/// 等画面上完整显示的文档（`shownDoc`）满足 [has]；返回状态变成这样的时刻（Timeline 微秒），超时 0
Future<int> _whenShown(bool Function(EditDocument d) has, {int timeoutMs = 60000}) async {
  bool ok() {
    final d = c.read(viewportRenderProvider).shownDoc;
    return d != null && has(d);
  }

  if (ok()) return _now();
  var at = 0;
  final sub = c.listen(viewportRenderProvider.select((s) => s.shownDoc), (_, d) {
    if (at == 0 && d != null && has(d)) at = _now();
  });
  await waitFor(() => at != 0, timeoutMs: timeoutMs);
  sub.close();
  return at;
}

int? _msFrom(int t0, int? t) => t == null || t == 0 ? null : ((t - t0) / 1000).round();

/// 状态在 [change] 变了之后，显示它的那一帧画完，距 [t0] 多少毫秒
int? _onScreenMs(int t0, int change) {
  if (change == 0) return null;
  final r = firstFrameDoneAfter(change);
  return r == null ? null : ((r - t0) / 1000).round();
}

// ── 1 / 2 / 3：画一笔 ──

/// 选好工具、算出可画的区域。局部画笔选第 [localIndex] 个带画笔的局部调整；仿制 / 修复顺便取好样
Future<({RenderCustomPaint paint, Rect area, NodeId? local, DevelopTool toolBefore})?> _armTool(
  S7Tool tool, {
  int localIndex = 0,
}) async {
  final toolBefore = c.read(developToolProvider);
  NodeId? local;
  if (_paintsLocal(tool)) {
    final page = tool == S7Tool.restore && _placeByToolNext ? _restoreTool : null;
    if (tool == S7Tool.dodge) {
      // 减淡，没有选中的项：每一笔都由工具新建一个局部调整
      final st = c.read(documentProvider);
      _placed = (local: local = _byTool, index: st.index, before: st.doc!);
      c.read(developToolProvider.notifier).set(DevelopTool.dodgeBurn);
      c.read(selectedLocalIdProvider.notifier).set(null);
    } else if (page != null) {
      local = _sourceForTool();
      c.read(developToolProvider.notifier).set(page);
      c.read(selectedLocalIdProvider.notifier).set(null);
    } else {
      local = tool == S7Tool.restore || _placeParamsNext ? _placeLocal(tool) : _brushLocal(localIndex);
      if (local == null) return null;
      c.read(developToolProvider.notifier).set(DevelopTool.local);
      c.read(selectedLocalIdProvider.notifier).set(local);
    }
  } else {
    if (tool == S7Tool.history) _ensureHistorySource();
    c.read(developToolProvider.notifier).set(_kindOf(tool).tool);
  }
  await frames(4);
  final paint = _overlayPaint(retouch: !_paintsLocal(tool));
  final vr = _viewerGlobalRect();
  if (paint == null || vr == null) {
    _disarmTool(toolBefore);
    return null;
  }
  return (paint: paint, area: _globalRectOf(paint).intersect(vr).deflate(40), local: local, toolBefore: toolBefore);
}

/// 历史画笔的源：还没有选时，先改一次曝光（+0.5，进历史），把改之前的那一条设为源——画上去的是没改曝光的样子，
/// 与当前的画面不同。这一次改动之后不改回（`history` 只在点名时跑，排在 1:1 和适应窗口各自的最后）
void _ensureHistorySource() {
  if (c.read(historyPanelProvider).brushSource != null) return;
  final docs = c.read(documentProvider.notifier);
  docs.apply((d) => d.copyWith(develop: d.develop.copyWith(exposure: d.develop.exposure + 0.5)));
  final n = c.read(documentProvider).history.length;
  c.read(historyPanelProvider.notifier).selectBrushSource(n - 2);
}

void _disarmTool(DevelopTool before) {
  c.read(selectedLocalIdProvider.notifier).set(null);
  c.read(developToolProvider.notifier).set(before);
}

/// 仿制 / 修复的取样点：落点往图里偏一段（C 像素）
void _setSourceNear(RenderCustomPaint paint, Offset firstGlobal) {
  final c0 = _globalToCanon(paint, firstGlobal);
  final doc = c.read(documentProvider).doc!;
  if (c0 == null) return;
  final w = doc.source.width.toDouble(), h = doc.source.height.toDouble();
  final dx = c0.x < w / 2 ? 0.06 * w : -0.06 * w, dy = c0.y < h / 2 ? 0.05 * h : -0.05 * h;
  c.read(retouchToolProvider.notifier).setSource(Vec2(c0.x + dx, c0.y + dy));
}

/// 画一笔（[seconds] 秒、横向占可画区域的 [span]），量延迟、帧时间、松手 → 最终画面。
///
/// [waitReady]（局部画笔，7b 后半段加的，你 2026-11-26 定的）：选中之后**等实时会话备好**再落笔（按会话的状态等，
/// 不按固定的时间）——这是「稳定下来的笔」（判据：手机 ≤ 50 ms、Windows ≤ 33 ms）。不等的（选中 4 帧后落笔）是
/// 「刚选中工具后的第一笔」（7b 的判据：手机 ≤ 100 ms、Windows ≤ 50 ms）。[afterReady]：备好之后、落笔之前做的事
/// 缓存现在多大（MB）：预算、总量、画笔覆盖率、其中画笔工具指着的组件留着的那几块（7b 第四段，办法 1）
Map<String, Object?> _cacheStats() {
  final cache = c.read(renderCacheProvider);
  double mb(int b) => _r(b / (1 << 20));
  return {
    'budgetMb': mb(cache.budgetBytes),
    'mb': mb(cache.bytes),
    'coverageMb': mb(cache.bytesOf(CacheKind.coverage)),
    'heldMb': mb(cache.heldCoverageBytes),
    // 画笔工具指着时留着的检查点（实时会话各个目标的 `warp` 结果、别的组件在输出空间的覆盖率）
    'heldCkMb': mb(cache.heldEntryBytes),
  };
}

/// 备好的 / 正在用的效果会话里，检查点还没备好的目标数和目标数（`[缺的, 一共]`；没有会话时 null）
List<int>? _unpinned() {
  final s = c.read(viewportRenderProvider.notifier).debugLiveSession;
  return s == null ? null : [s.debugUnpinnedTargets, s.debugTargets];
}

Future<Map<String, Object?>> s7Stroke(
  S7Tool tool, {
  required double seconds,
  required double span,
  bool waitReady = false,
  String suffix = '',
  Offset shift = Offset.zero,
}) => scenario('s7_stroke_${tool.name}$suffix', () async {
  final arm = await _armTool(tool);
  if (arm == null) return {'error': 'overlay not found'};
  final row = await _strokeOnce(tool, arm, seconds: seconds, span: span, waitReady: waitReady, shift: shift);
  _disarmTool(arm.toolBefore);
  return row;
});

typedef _Armed = ({RenderCustomPaint paint, Rect area, NodeId? local, DevelopTool toolBefore});

/// 污点修复的一笔（7c 第三个会话）：松手 → 最终画面各段花在哪里。量完就撤销：各笔都画在原来的文档上、后面的场景看到的
/// 文档不变，而且同一处没有上一笔留在缓存里的补丁。
///
/// [shortRadii]：给了就是画面中间一条短直线，长 = 这么多个笔的半径（屏幕上）；不给是 `_strokeOnce` 原来的那条正弦线
/// （横向占可画区域的 [span]）。[maxRadiusC]：落进文档的半径（C 像素）超过它时，把污点修复的笔刷调小到落在它以内
/// （放到最大的那一种要半径 ≤ 8：搜索的 frame 才是全尺寸），量完改回去。
///
/// 多出来的字段：`zoom`、`brushRadius`（用的笔刷大小，相对输出宽度）、`strokeRadiusC`（落进文档的半径）、
/// `searchToFinalOnScreenMs`（源点写回 → 最终画面上屏）、`spotSearches`（这一笔引出的每一次搜索：起止相对松手的毫秒、
/// 搜索的 frame、渲染 / 读回 / 打分各多久——经垫片 `spot_probe.dart` 读，产品代码没有打点时是空的）、`undone`、
/// `searchFrames`（松手 → 最终画面上屏这段时间里的帧：帧数、build / raster / 合计 p90、最长帧——「搜索期间的帧时间」）
Future<Map<String, Object?>> s7SpotStroke(
  String suffix, {
  required double seconds,
  double span = 0.15,
  double? shortRadii,
  double? maxRadiusC,
}) => scenario('s7_stroke_spotHeal$suffix', () async {
  final arm = await _armTool(S7Tool.spotHeal);
  if (arm == null) return {'error': 'overlay not found'};
  final tools = c.read(retouchToolProvider.notifier);
  final brush0 = c.read(retouchToolProvider).brushOf(RetouchToolKind.spotHeal);
  var brush = brush0;
  final zoom = c.read(zoomScaleProvider);
  final doc = c.read(documentProvider).doc!;
  final chain = doc.chain;
  // 落进文档的半径（overlay 的算法）：相对输出宽度 ÷ 缩放 → 输出像素 → C 像素（按画面中间的局部尺度估）
  final mid = _globalToCanon(arm.paint, arm.area.center);
  final scale = mid == null ? 1.0 : (chain.similarityAt(mid)?.scale ?? 1.0);
  double radiusC(RetouchBrush b) => b.radius / zoom * chain.outputSize.width / math.max(scale, 1e-9);
  final want = maxRadiusC;
  if (want != null && radiusC(brush) > want) {
    brush = brush.copyWith(radius: math.max(0.002, brush.radius * 0.94 * want / radiusC(brush)));
    tools.setBrush(RetouchToolKind.spotHeal, brush);
    await frames(2);
  }
  final box = c.read(hiResDisplaySizeProvider)!;
  final probe0 = spotSearchProbe().length;
  final layer0 = spotLayerProbe().length;
  Map<String, Object?> row;
  Map<String, Object?>? searchFrames;
  bool? undone;
  try {
    row = await _strokeOnce(
      S7Tool.spotHeal,
      arm,
      seconds: seconds,
      span: span,
      waitReady: false,
      // 屏幕上笔的半径 = 相对大小 × 图在画面里的宽度（缩放之前）× 缩放 ÷ 缩放
      shortPx: shortRadii == null ? null : shortRadii * brush.radius * box.width,
    );
    // 松手 → 最终画面上屏这段时间里的帧（搜索、写回、写回之后的渲染都在这里面）
    final up0 = row['upUs'] as int?, fin0 = row['upToFinalOnScreenMs'] as int?;
    if (up0 != null && fin0 != null) {
      final fs = frameStats(up0, up0 + fin0 * 1000);
      searchFrames = {
        for (final k in ['frames', 'build_p90', 'raster_p90', 'total_p90', 'maxFrame', 'maxTotal', 'overBudget', 'longFrames'])
          k: fs[k],
        // 这一段里的帧、大的 pass、上传、界面线程被占住的时段（时间从松手算）：看最长的那几帧在做什么
        'timeline': timelineBetween(up0, up0 + fin0 * 1000, up0),
      };
    }
    // 别的渲染循环（直方图、缩略图……）各自引出的搜索可能还没完：等到 1.5 s 里没有新的一条记下来（最多 20 s）
    var seen = spotSearchProbe().length, quietSince = _now();
    final limit = _now() + 20000000;
    while (_now() < limit && _now() - quietSince < 1500000) {
      await sleep(100);
      final n = spotSearchProbe().length;
      if (n != seen) {
        seen = n;
        quietSince = _now();
      }
    }
    if (row['strokeCommitted'] == true) undone = await _undoStroke(S7Tool.spotHeal, null);
  } finally {
    if (!identical(brush, brush0)) tools.setBrush(RetouchToolKind.spotHeal, brush0);
    _disarmTool(arm.toolBefore);
  }
  final up = row['upUs'] as int?;
  final done = row['upToSearchDoneMs'] as int?, fin = row['upToFinalOnScreenMs'] as int?;
  RetouchStroke? last;
  for (final s in doc.retouchStrokes) {
    last = s;
  }
  // 这一笔已经撤销了：半径从笔刷设置算（与 overlay 同一个式子，局部尺度按画面中间）
  return {
    ...row,
    'zoom': _r(zoom),
    'brushRadius': brush.radius,
    'brushRadiusDefault': brush0.radius,
    'strokeRadiusC': _r(radiusC(brush)),
    'retouchStrokesBelow': doc.retouchStrokes.length,
    'lastStrokeBelowTool': last?.toolId,
    'searchToFinalOnScreenMs': done == null || fin == null ? null : fin - done,
    'spotSearches': [
      for (final e in spotSearchProbe().skip(probe0))
        {
          for (final k in e.keys)
            if (k != 't0Us' && k != 't1Us') k: e[k],
          if (up != null && e['t0Us'] is int) 'startMs': _r(((e['t0Us'] as int) - up) / 1000),
          if (up != null && e['t1Us'] is int) 'endMs': _r(((e['t1Us'] as int) - up) / 1000),
        },
    ],
    'undone': undone,
    'searchFrames': searchFrames,
    // 写回之后整层修饰结果的合成（适应窗口的基层、直方图……各自一条）
    'layerReuses': spotLayerProbe().skip(layer0).toList(),
  };
});

/// 拖曝光 1 s（与 [_dragAfter] 同一种拖法），马上开始，不等画面清晰：拖动开始 → 第一次画面更新（可见的 tile 换了）
/// 要多久、1 s 里更新了几次、拖动中的帧
Future<Map<String, Object?>> _dragNow(String what, {int? since}) async {
  final docs = c.read(documentProvider.notifier);
  var updates = 0;
  int? first;
  var lastTiles = tileState(c).tiles;
  final tDrag = _now();
  final close = listenTiles(c, (tiles) {
    if (tiles.isNotEmpty && !identical(tiles, lastTiles)) {
      updates++;
      first ??= _now();
    }
    lastTiles = tiles;
  });
  c.read(isUserDraggingSliderProvider.notifier).set(true);
  final dev = c.read(documentProvider).doc!.develop;
  final sw = Stopwatch()..start();
  while (sw.elapsedMilliseconds < 1000) {
    final t = sw.elapsedMilliseconds / 1000;
    docs.edit((d) => d.copyWith(develop: dev.copyWith(exposure: dev.exposure + 0.5 * math.sin(2 * math.pi * t))));
    await SchedulerBinding.instance.endOfFrame;
    SchedulerBinding.instance.scheduleFrame();
  }
  final tEnd = _now();
  docs.edit((d) => d.copyWith(develop: dev));
  c.read(isUserDraggingSliderProvider.notifier).set(false);
  close();
  final firstTime = first;
  final fs = frameStats(tDrag, tEnd);
  return {
    'case': what,
    'firstUpdateMs': _msFrom(tDrag, firstTime),
    'firstUpdateOnScreenMs': firstTime == null ? null : _onScreenMs(tDrag, firstTime),
    'updatesIn1s': updates,
    'frames': fs['frames'], 'raster_p90': fs['raster_p90'], 'total_p90': fs['total_p90'],
    'maxFrame': fs['maxFrame'], 'maxTotal': fs['maxTotal'],
    'work': workBetween(tDrag, tEnd),
    // 从 [since]（松手）到第一次更新之后 100 ms 的时间线，时间从拖动开始算
    if (since != null) 'timeline': timelineBetween(since, (firstTime ?? tEnd) + 100000, tDrag),
  };
}

/// 回到第 [index] 条历史（画这几笔之前），等画面上的文档回到 [count] 笔修饰、可见区域清晰
Future<void> _backTo(int index, int count) async {
  final docs = c.read(documentProvider.notifier);
  if (c.read(documentProvider).index != index) docs.jumpTo(index);
  await _whenShown((d) => _retouchCount(d) == count, timeoutMs: 30000);
  if (tileState(c).tiles.isNotEmpty) await waitFor(_hiResReady, timeoutMs: 30000);
  await frames(2);
}

/// [d] 里 id 为 [id] 的污点修复已经有源点了
bool _spotResolvedIn(EditDocument d, NodeId id) {
  for (final s in d.retouchStrokes) {
    if (s.id == id) return !(s.data is SpotHealData && (s.data as SpotHealData).isPending);
  }
  return false;
}

/// 污点修复松手之后、源点写回之前马上拖曝光（7c 第三个会话；1:1）：拖动开始 → 第一次画面更新要多久。同一份里等这一笔
/// 修好之后再拖一次作对照（没有在途的搜索）。判据：有搜索时不比没有时晚一帧以上。7c 之前的代码里每个渲染都先等这一笔
/// 的搜索，拖动的第一次更新跟着它晚；拖动中写回被拒绝时源点就丢了（`resolvedAfterDrag`：15 s 里等没等到修好的画面）。
/// 量完回到画之前
Future<Map<String, Object?>> s7SpotDrag() => scenario('s7_spot_drag', () async {
  final arm = await _armTool(S7Tool.spotHeal);
  if (arm == null) return {'error': 'overlay not found'};
  final i0 = c.read(documentProvider).index;
  final before = _retouchCount(c.read(documentProvider).doc);
  final brush = c.read(retouchToolProvider).brushOf(RetouchToolKind.spotHeal);
  final box = c.read(hiResDisplaySizeProvider)!;
  final len = 5 * brush.radius * box.width;
  final area = arm.area;
  Offset pos(int i) => Offset(area.center.dx - len / 2 + len * i / 19, area.center.dy);
  Map<String, Object?>? withSearch, without;
  bool? resolvedAfter;
  int? upToResolvedOnScreenMs;
  bool? committed;
  try {
    await waitFor(_hiResReady, timeoutMs: 30000);
    await sleep(800);
    final synth = await _synthStroke(pos, 20, pointer: 61);
    committed = _retouchCount(c.read(documentProvider).doc) > before;
    // 松手之后的下一帧开始拖
    SchedulerBinding.instance.scheduleFrame();
    await SchedulerBinding.instance.endOfFrame;
    final probe0 = spotSearchProbe().length;
    withSearch = await _dragNow('with pending search', since: synth.up - 50000);
    bool resolved(EditDocument d) => _retouchCount(d) > before && !_lastSpotPending(d);
    final at = await _whenShown(resolved, timeoutMs: 15000);
    resolvedAfter = at != 0;
    upToResolvedOnScreenMs = at == 0 ? null : _onScreenMs(synth.up, at);
    // 这一笔的搜索各段（时间从松手算）
    withSearch['spotSearches'] = [
      for (final e in spotSearchProbe().skip(probe0))
        {
          for (final k in e.keys)
            if (k != 't0Us' && k != 't1Us') k: e[k],
          if (e['t0Us'] is int) 'startFromUpMs': _r(((e['t0Us'] as int) - synth.up) / 1000),
          if (e['t1Us'] is int) 'endFromUpMs': _r(((e['t1Us'] as int) - synth.up) / 1000),
        },
    ];
    await waitFor(_hiResReady, timeoutMs: 30000);
    await sleep(1300);
    without = await _dragNow('no search', since: _now() - 50000);
    await waitFor(_hiResReady, timeoutMs: 30000);
    await sleep(800);
  } finally {
    await _backTo(i0, before);
    _disarmTool(arm.toolBefore);
  }
  final a = withSearch['firstUpdateOnScreenMs'] as int?, b = without['firstUpdateOnScreenMs'] as int?;
  return {
    'strokeCommitted': committed,
    'withSearch': withSearch,
    'withoutSearch': without,
    'firstUpdateDiffMs': a == null || b == null ? null : a - b,
    'resolvedAfterDrag': resolvedAfter,
    'upToResolvedOnScreenMs': upToResolvedOnScreenMs,
  };
});

/// 连着画 5 笔污点修复（7c 第三个会话；1:1）：每笔 20 个事件（0.17 s）、笔与笔之间隔 200 ms、位置分开。记每一笔
/// 「松手 → 那一笔修好的画面上屏」（`upToResolvedOnScreenMs`，按画的先后）、修好的先后（`order`：第几笔先出来）。
/// 量完回到画之前
Future<Map<String, Object?>> s7Spot5() => scenario('s7_spot5', () async {
  final arm = await _armTool(S7Tool.spotHeal);
  if (arm == null) return {'error': 'overlay not found'};
  final i0 = c.read(documentProvider).index;
  final before = _retouchCount(c.read(documentProvider).doc);
  final brush = c.read(retouchToolProvider).brushOf(RetouchToolKind.spotHeal);
  final box = c.read(hiResDisplaySizeProvider)!;
  final len = 5 * brush.radius * box.width;
  final area = arm.area;
  final ids = <NodeId>[];
  final ups = <int>[];
  final shownAt = <NodeId, int>{};
  final probe0 = spotSearchProbe().length;
  final sub = c.listen(viewportRenderProvider.select((s) => s.shownDoc), (_, d) {
    if (d == null) return;
    for (final id in ids) {
      if (!shownAt.containsKey(id) && _spotResolvedIn(d, id)) shownAt[id] = _now();
    }
  });
  var allShown = false;
  try {
    await waitFor(_hiResReady, timeoutMs: 30000);
    await sleep(800);
    const centers = [Offset(0.22, 0.38), Offset(0.4, 0.62), Offset(0.56, 0.36), Offset(0.72, 0.64), Offset(0.86, 0.45)];
    for (var k = 0; k < centers.length; k++) {
      final o = Offset(area.left + area.width * centers[k].dx, area.top + area.height * centers[k].dy);
      Offset pos(int i) => Offset(o.dx - len / 2 + len * i / 19, o.dy);
      final n0 = _retouchCount(c.read(documentProvider).doc);
      final synth = await _synthStroke(pos, 20, pointer: 81 + k);
      ups.add(synth.up);
      final d = c.read(documentProvider).doc!;
      if (_retouchCount(d) > n0) ids.add(d.retouchStrokes.last.id);
      if (k < centers.length - 1) await sleep(200);
    }
    allShown = await waitFor(() => ids.every(shownAt.containsKey), timeoutMs: 60000) != null;
    if (tileState(c).tiles.isNotEmpty) await waitFor(_hiResReady, timeoutMs: 30000);
    await sleep(1300);
  } finally {
    sub.close();
    await _backTo(i0, before);
    _disarmTool(arm.toolBefore);
  }
  final order = [...ids.where(shownAt.containsKey)]..sort((a, b) => shownAt[a]!.compareTo(shownAt[b]!));
  final orderIdx = [for (final id in order) ids.indexOf(id) + 1];
  return {
    'strokes': ids.length,
    'allShown': allShown,
    'upToResolvedOnScreenMs': [
      for (var k = 0; k < ids.length; k++) shownAt[ids[k]] == null ? null : _onScreenMs(ups[k], shownAt[ids[k]]!),
    ],
    'upToResolvedStateMs': [for (var k = 0; k < ids.length; k++) _msFrom(ups[k], shownAt[ids[k]])],
    'order': orderIdx,
    'inOrder': orderIdx.length == ids.length && [for (var k = 0; k < orderIdx.length; k++) orderIdx[k] == k + 1].every((e) => e),
    'lastUpToAllShownMs': ups.isEmpty || !allShown
        ? null
        : _onScreenMs(ups.last, [for (final id in ids) shownAt[id]!].reduce(math.max)),
    // 各笔的搜索（按搜的先后；时间从第一笔松手算）：同一缩放下第 2 笔起源图那一层在不在缓存里、各段多久
    'spotSearches': [
      for (final e in spotSearchProbe().skip(probe0))
        {
          for (final k in e.keys)
            if (k != 't0Us' && k != 't1Us') k: e[k],
          if (ups.isNotEmpty && e['t0Us'] is int) 'startMs': _r(((e['t0Us'] as int) - ups.first) / 1000),
          if (ups.isNotEmpty && e['t1Us'] is int) 'endMs': _r(((e['t1Us'] as int) - ups.first) / 1000),
        },
    ],
  };
});

/// 带几何校正时的污点修复（第四个会话上半的测量，只量）：同一缩放下在不同位置连着 5 笔，每一笔等它修好上屏、
/// 再停 0.8 s 才画下一笔（各笔的各段分得开）；量完撤回到画之前。[seconds] 0.1 = 点一下（4 个半径长的短线）、
/// 0.5 = 脚本原来那样的一笔（5 个半径长）。几何由 `"s7Geom"` 定（`persp` 透视、`lens` 镜头校正、默认旋转 + 拉直）。
///
/// 每一笔：落进文档的半径和搜索的 frame、搜之前那一层在不在缓存里、各段（渲染 / 其中源图那一层 / 补丁数、读回、
/// 打分）、松手 → 修好上屏；之后缓存里「搜索用的源图层」（尺寸不是金字塔某一层的源图条目）的个数和字节数、这一笔
/// 期间的淘汰数；松手 → 修好上屏这段里各类条目的未命中 / 存入（视口重画的 tile 有没有因为被挤掉而重算）；可用内存
Future<Map<String, Object?>> s7SpotGeom(String tag, {required double seconds}) => scenario('s7_spotgeom_$tag', () async {
  final arm = await _armTool(S7Tool.spotHeal);
  if (arm == null) return {'error': 'overlay not found'};
  final i0 = c.read(documentProvider).index;
  final before = _retouchCount(c.read(documentProvider).doc);
  final brush = c.read(retouchToolProvider).brushOf(RetouchToolKind.spotHeal);
  final box = c.read(hiResDisplaySizeProvider)!;
  final len = (seconds < 0.3 ? 4 : 5) * brush.radius * box.width;
  final n = seconds < 0.3 ? 6 : 20;
  final area = arm.area;
  final cache = c.read(renderCacheProvider);
  final src = c.read(documentProvider).doc!.source;
  // 金字塔各层的尺寸：不在里面的源图条目是搜索用的（frame 由半径定）
  final levels = <(int, int)>{
    for (var m = 0, w = src.width, h = src.height; m < 12; m++, w = (w + 1) ~/ 2, h = (h + 1) ~/ 2) (w, h),
  };
  Map<String, Object?> searchLevels() {
    final l = [
      // ignore: invalid_use_of_visible_for_testing_member
      for (final e in cache.sizesOf(CacheKind.sourceLevel))
        if (!e.region && !levels.contains((e.width, e.height))) e,
    ];
    return {
      'count': l.length,
      'MB': _r(l.fold(0, (a, e) => a + e.bytes) / (1 << 20)),
      'sizes': [for (final e in l) '${e.width}x${e.height} ${e.priority.name}'],
    };
  }

  int? memMB() {
    try {
      final m = RegExp(r'MemAvailable:\s+(\d+)').firstMatch(File('/proc/meminfo').readAsStringSync());
      return m == null ? null : int.parse(m.group(1)!) ~/ 1024;
    } catch (_) {
      return null;
    }
  }

  Map<String, int> diff(Map<CacheKind, int> a, Map<CacheKind, int> b) => {
    for (final k in CacheKind.values)
      if ((a[k] ?? 0) != (b[k] ?? 0)) k.name: (a[k] ?? 0) - (b[k] ?? 0),
  };
  final rows = <Map<String, Object?>>[];
  // 各笔松手的时刻、修好的画面进状态的时刻：上屏的帧要等帧时间送到才算得出，最后一起算
  final shownAt = <(int, int)>[];
  try {
    await waitFor(_hiResReady, timeoutMs: 30000);
    await sleep(800);
    const centers = [Offset(0.22, 0.32), Offset(0.4, 0.66), Offset(0.58, 0.34), Offset(0.74, 0.68), Offset(0.86, 0.42)];
    for (var k = 0; k < centers.length; k++) {
      final o = Offset(area.left + area.width * centers[k].dx, area.top + area.height * centers[k].dy);
      Offset pos(int i) => Offset(o.dx - len / 2 + len * i / (n - 1), o.dy);
      final n0 = _retouchCount(c.read(documentProvider).doc);
      final probe0 = spotSearchProbe().length;
      final ev0 = cache.evictions;
      final synth = await _synthStroke(pos, n, pointer: 91 + k);
      final d = c.read(documentProvider).doc!;
      if (_retouchCount(d) <= n0) {
        rows.add({'k': k, 'error': 'not committed'});
        continue;
      }
      final rs = d.retouchStrokes.last;
      final id = rs.id;
      // 搜索做完（源点写回文档）的那一刻起，到修好的画面上屏：这一段里视口重画的未命中 / 存入
      var resolvedAt = 0;
      Map<CacheKind, int>? miss0, put0;
      final sub = c.listen(documentProvider.select((s) => s.doc), (_, doc) {
        if (resolvedAt == 0 && doc != null && _spotResolvedIn(doc, id)) {
          resolvedAt = _now();
          miss0 = Map.of(cache.misses);
          put0 = Map.of(cache.puts);
        }
      });
      final shown = await _whenShown((doc) => _spotResolvedIn(doc, id), timeoutMs: 30000);
      shownAt.add((synth.up, shown));
      sub.close();
      final miss1 = Map.of(cache.misses), put1 = Map.of(cache.puts);
      if (tileState(c).tiles.isNotEmpty) await waitFor(_hiResReady, timeoutMs: 30000);
      final searches = [
        for (final e in spotSearchProbe().skip(probe0))
          {
            for (final key in ['radius', 'frameW', 'frameH', 'windowW', 'windowH', 'wholeLayer', 'levelFits',
                'levelCachedBefore', 'levelCachedAfter', 'renderMs', 'sourceMs', 'patchesComputed', 'readbackMs',
                'scoreMs', 'found'])
              key: e[key],
          },
      ];
      rows.add({
        'k': k,
        'radiusC': _r(rs.stroke.radius),
        'searches': searches,
        'upToFinalStateMs': _msFrom(synth.up, shown),
        'searchLevels': searchLevels(),
        'evictions': cache.evictions - ev0,
        'cacheMB': _r(cache.bytes / (1 << 20)),
        'missesAfterWriteBack': miss0 == null ? null : diff(miss1, miss0!),
        'putsAfterWriteBack': put0 == null ? null : diff(put1, put0!),
        'memAvailMB': memMB(),
      });
      await sleep(800);
    }
  } finally {
    await _backTo(i0, before);
    _disarmTool(arm.toolBefore);
  }
  await sleep(1200);
  var j = 0;
  for (final r in rows) {
    if (r.containsKey('error') || j >= shownAt.length) continue;
    final (up, shown) = shownAt[j++];
    r['upToFinalOnScreenMs'] = shown == 0 ? null : _onScreenMs(up, shown);
  }
  return {'zoom': _r(c.read(zoomScaleProvider)), 'seconds': seconds, 'strokes': rows, 'geom': _s7Geom};
});

/// `"s7ReadyStrokes": 8`：备好的笔（`s7_stroke_local_ready` / `_ready_fit`）每份画几笔
final int _s7ReadyStrokes = (_cfg['s7ReadyStrokes'] as int?) ?? 8;

/// 备好的笔，每份 [count] 笔（2026-12-07 起；之前每份一笔，一个样本定不了「第一帧 ≤ 50 ms」这一行）。
///
/// 每一笔都是：等「备好」成立并稳住两帧 → 落笔 → 画完 → 等最终画面上屏。**第 1 笔与原来的单笔完全一样**（同样的等法、
/// 同一条路径），这一行原有的字段（`downToFirstHintFrameMs`、`during`、`ms`、`work`、帧的统计……）仍是它的数，旧的出表
/// 脚本照常读。**每一笔量完就撤销、再画下一笔，只有最后一笔留在文档里**（撤之前先等这一笔之后的备料做完）：落笔时的
/// 文档都是原来的那一份；第 2 笔起前面都是「撤销 → 重新备好」，各笔之间只差先后和 [_readyShift] 那几个像素。场景结束时文档是
/// 「原来的 + 最后一笔」、历史里多一条——与原来的单笔之后相同，后面的场景看到的不变。
/// （留第 1 笔、撤后面的也试过：第 2 笔前面没有撤销，它落下时已经空闲了两秒、预加载正在交活，与另外几笔不是一种情形。）
///
/// **第 2–8 笔各自错开几个像素**（[_readyShift]，2026-12-10 起）：之前各笔走同一条路径，撤销之后重画的一笔与上一笔只差
/// 每个点的 dt（整毫秒），常常完全相同——指纹相同，松手之后补存覆盖率（`LivePromotion.coverageStored`）就整块命中上一笔
/// 存下的那一块、不用画，「松手 → 下一笔能备好」量到的是命中的比例。真实的使用里下一笔从来不会与上一笔指纹相同。每一笔记下
/// 「补存那一段」（`storeMs`：松手之后第一个 `promoted` 到它之后的 `liveEnd`）和那一段里提交的渲染工作（`storeWork`）：
/// 命中时那一段约为 0、里面什么也没交
///
/// 合起来的数在 `readyStrokes` 里：各笔的第一帧（落笔 → 第一帧真实结果上屏）、头 6 个事件的延迟、落笔时备好了没有、
/// 视口在忙什么（备料 / 预加载 / 晋升）、落笔前 100 ms 里交了多少 GPU 的活、落笔距各种空闲任务上一次开始 / 做完多久；
/// 中位数、最大值、≤ 33 / ≤ 50 ms 的笔数、> 50 / > 66 ms 的笔数（判据：手机中位数 ≤ 50、> 66 的不多于 1 笔；
/// Windows 33 / 50）
///
/// [tool]：`S7Tool.clone`（阶段 7c）——**仿制的取样偏移已经定下来**（之前画过一笔，`s7_stroke_clone_sampled`）时的笔：
/// 不重新取样，其余同上。7c 之前的代码里仿制没有实时会话，「备好」永远不成立：等不到就照常落笔（[_readyTimeoutMs]），
/// 那几行量的是示意
///
/// [base]：整组再错开多少（全局逻辑像素）
Future<Map<String, Object?>> s7ReadyStrokes({
  required String suffix,
  int? count,
  S7Tool tool = S7Tool.local,
  Offset base = Offset.zero,
}) async {
  final total = math.max(1, count ?? _s7ReadyStrokes);
  _Armed? arm;
  final first = await scenario('s7_stroke_${tool.name}$suffix', () async {
    arm = await _armTool(tool);
    if (arm == null) return {'error': 'overlay not found'};
    return _strokeOnce(tool, arm!, seconds: 2, span: 0.7, waitReady: true, sample: false, shift: base);
  });
  final a = arm;
  if (a == null) return first;
  final rows = [first];
  // 每一笔之后撤掉了没有（最后一笔留着：null）
  final undone = <bool?>[];
  // 撤销之后画面上的效果、蒙版提示各是第几笔的文档（每次状态更新记一条）：撤销 → 效果换上、撤销 → 蒙版提示换上
  final undoAt = <(int, int)>[];
  final shownLog = <(int, int?, int?)>[];
  final vpn = c.read(viewportRenderProvider.notifier);
  final sub = c.listen(viewportRenderProvider, (_, s) {
    if (!_paintsLocal(tool)) return;
    final t = _now();
    void note() =>
        shownLog.add((t, _strokesOrNull(tool, s.shownDoc, a.local), _strokesOrNull(tool, _maskShownDoc(vpn, s), a.local)));
    note();
    // 蒙版 tile 换上的那一次通知之后，同一段同步代码里才记下它们是哪份文档的（之后不再通知）：这一段走完再读一次，
    // 时刻仍是通知的那一刻
    scheduleMicrotask(note);
  });
  try {
    for (var k = 1; k < total; k++) {
      undone.add(rows.last['strokeCommitted'] == true && await _undoStroke(tool, a.local, log: undoAt));
      rows.add(await _strokeOnce(
          tool, a,
          seconds: 2, span: 0.7, waitReady: true, sample: false, pointer: 70 + k, shift: base + _readyShift(k)));
    }
    undone.add(null);
  } finally {
    sub.close();
    _disarmTool(a.toolBefore);
  }
  await sleep(1200);
  // 每次撤销：到效果 / 蒙版提示换成撤销之后的文档上屏多久（ms；下一笔落笔之前没有换上的为 null），到下一笔的会话
  // 备好（之后两帧里没有重开的那一次）多久
  final undoEffect = <int?>[], undoMask = <int?>[], undoReady = <int?>[];
  for (final (tU, want) in undoAt) {
    final next = rows.map((r) => r['tDownUs'] as int?).whereType<int>().where((t) => t > tU).firstOrNull;
    final ready = rows.map((r) => r['tReadyUs'] as int?).whereType<int>().where((t) => t > tU).firstOrNull;
    undoReady.add(ready == null ? null : ((ready - tU) / 1000).round());
    final win = [for (final e in shownLog) if (e.$1 >= tU && (next == null || e.$1 < next)) e];
    final te = win.where((e) => e.$2 == want).map((e) => e.$1).firstOrNull;
    final tm = win.where((e) => e.$3 == want).map((e) => e.$1).firstOrNull;
    undoEffect.add(te == null ? null : _onScreenMs(tU, te));
    undoMask.add(tm == null ? null : _onScreenMs(tU, tm));
  }
  return {
    ...first,
    'readyStrokes': {
      ..._readySummary(rows),
      'undoneAfter': undone,
      if (_paintsLocal(tool)) 'undoToEffectOnScreenMs': undoEffect,
      if (_paintsLocal(tool)) 'undoToMaskOnScreenMs': undoMask,
      'undoToReadyMs': undoReady,
    },
  };
}

int? _strokesOrNull(S7Tool tool, EditDocument? d, NodeId? local) => d == null ? null : _strokesOf(tool, d, local);

/// 画面上的蒙版提示是哪份文档的：放大着、显示蒙版 tile（不是只按整图）时是 tile 上一次全是当前内容时的那一份，否则是
/// 整图的那一份（晋升出来的、涂抹中的为 null）。之前的产品代码读不到：null
EditDocument? _maskShownDoc(ViewportRenderNotifier vpn, ViewportRenderState s) {
  if (_noMaskApi) return null;
  try {
    final dynamic d = vpn, st = s;
    if (st.maskLocal == null) return null;
    final tiles = (st.maskTiles as Map).isNotEmpty;
    return (tiles && d.debugMaskWhole != true ? d.debugMaskTilesDoc : d.debugMaskBaseDoc) as EditDocument?;
  } on NoSuchMethodError {
    _noMaskApi = true;
    return null;
  }
}

/// 这份产品代码读不到 7d 的蒙版提示的结构（基线）：第一次读不到之后不再试（每次状态更新都抛一次异常，落在量的笔里）
bool _noMaskApi = false;

/// 备好的笔的第 [k] 笔（从 0 起）相对第 1 笔错开多少（全局逻辑像素）：第 1 笔不动，之后每笔向右下多错开 3 / 2 px（第 8 笔
/// 21 / 14 px）。各笔的点在 C 里因此都不同，指纹互不相同。可画的区域（[_armTool]：画面与预览区的交集再缩 40 px）里笔左右
/// 各留 15 %、上下各留 20 %，错开的量远小于它：笔仍在可见的区域里，仍在落笔前备好的那一块里
Offset _readyShift(int k) => Offset(3.0 * k, 2.0 * k);

/// `"s7OverLocals": 1` / `2`：备好的笔落笔之前，给排在第一个画笔局部调整后面的这么多个局部调整各加一笔（不计时），
/// 盖住备好的笔要走的那一片：这一笔的补丁上压着这么多个别的局部调整。每个视图（1:1、适应窗口）各加一次
final int _s7OverLocals = (_cfg['s7OverLocals'] as int?) ?? 0;

/// 盖住备好的笔要走的那一片的一笔（C 坐标的点、半径）。备好的笔走可画区域宽度的 15–85 %、上下 ±0.3 高度的正弦
/// （[_strokeOnce]），之后几笔再错开 [_readyShift]：沿中线从 10 % 到 90 % 画一笔，半径是 0.45 个区域高度
Future<({List<Vec2> points, double radius, String? error})> _readyPathCover() async {
  final arm = await _armTool(S7Tool.local);
  if (arm == null) return (points: const <Vec2>[], radius: 0.0, error: 'overlay not found');
  final area = arm.area;
  final pts = <Vec2>[
    for (var i = 0; i <= 32; i++)
      ?_globalToCanon(arm.paint, Offset(area.left + area.width * (0.1 + 0.8 * i / 32), area.center.dy + 7)),
  ];
  final mid = _globalToCanon(arm.paint, area.center);
  final top = _globalToCanon(arm.paint, Offset(area.center.dx, area.center.dy - 0.45 * area.height));
  _disarmTool(arm.toolBefore);
  await frames(2);
  if (pts.length < 2 || mid == null || top == null) {
    return (points: const <Vec2>[], radius: 0.0, error: 'path outside the image');
  }
  return (points: pts, radius: mid.distanceTo(top), error: null);
}

/// [_s7OverLocals]：给后面的几个局部调整各加一笔（[_readyPathCover]）
Future<Map<String, Object?>> _overReadyPath() async {
  final (points: pts, :radius, :error) = await _readyPathCover();
  if (error != null) return {'error': error};
  final added = <String>[];
  for (var k = 1; k <= _s7OverLocals; k++) {
    final local = _brushLocal(k);
    if (local == null) break;
    final stroke = Stroke(id: NodeId.generate(NodeId.stroke), radius: radius, points: StrokePoints.fromVecs(pts));
    c.read(documentProvider.notifier).apply((d) => d.updateLocal(local, (l) {
      final b = l.components.whereType<BrushComponent>().first;
      return l.updateComponent(b.id, (_) => b.copyWith(strokes: [...b.strokes, stroke]));
    }));
    added.add(local.value);
  }
  await frames(2);
  await waitFor(() => _hiResReady() || c.read(viewportRenderProvider).tiles.isEmpty, timeoutMs: 60000);
  await sleep(2000);
  return {'overLocals': added, 'overRadiusC': _r(radius), 'overPoints': pts.length};
}

/// 等「备好」最多等多久：局部画笔 30 s（N 大的时候备已提交的覆盖率要几秒）；修饰工具 3 s——备的只是一张合成图，
/// 而 7c 之前的代码里它没有实时会话、永远等不到。等不到过一次之后只等 300 ms（基线的轮次里每一笔都要等）
int _readyTimeoutMs(S7Tool tool) => _paintsLocal(tool) ? 30000 : (_retouchNeverReady ? 300 : 3000);
bool _retouchNeverReady = false;

int _strokesOf(S7Tool tool, EditDocument? d, NodeId? local) =>
    _paintsLocal(tool) ? _localStrokes(d, local!) : _retouchCount(d);

/// 撤掉刚画的那一笔：先等它之后的备料做完，撤销，等画面回到没有它的文档。返回文档里是不是少了这一笔。
/// [log]：记下撤销的时刻和撤销之后的笔数
Future<bool> _undoStroke(S7Tool tool, NodeId? local, {List<(int, int)>? log}) async {
  final vpn = c.read(viewportRenderProvider.notifier);
  final ready = await waitFor(() => vpn.debugLiveReady, timeoutMs: _readyTimeoutMs(tool));
  if (!_paintsLocal(tool) && ready == null) _retouchNeverReady = true;
  final n = _strokesOf(tool, c.read(documentProvider).doc, local);
  log?.add((_now(), n - 1));
  c.read(documentProvider.notifier).undo();
  final ok = _strokesOf(tool, c.read(documentProvider).doc, local) == n - 1;
  await _whenShown((d) => _strokesOf(tool, d, local) == n - 1, timeoutMs: 30000);
  if (tileState(c).tiles.isNotEmpty) await waitFor(_hiResReady, timeoutMs: 30000);
  await frames(2);
  return ok;
}

double? _median(Iterable<double> values) {
  final s = values.toList()..sort();
  if (s.isEmpty) return null;
  return _r(s.length.isOdd ? s[s.length ~/ 2] : (s[s.length ~/ 2 - 1] + s[s.length ~/ 2]) / 2);
}

Map<String, Object?> _readySummary(List<Map<String, Object?>> rows) {
  final first = [for (final r in rows) (r['downToFirstHintFrameMs'] as num?)?.toDouble()];
  final got = [for (final v in first) ?v];
  List<Object?> col(String k) => [for (final r in rows) r[k]];
  return {
    'count': rows.length,
    // 落笔 → 第一帧真实结果上屏，各笔（null：整笔没有出真实结果，算进 > 66）
    'firstFrameMs': first,
    'median': _median(got), 'max': got.isEmpty ? null : _r(got.reduce(math.max)),
    'le33': got.where((v) => v <= 33).length, 'le50': got.where((v) => v <= 50).length,
    'gt50': first.where((v) => v == null || v > 50).length, 'gt66': first.where((v) => v == null || v > 66).length,
    'missing': first.where((v) => v == null).length,
    'firstFeedbackMs': col('downToFirstFeedbackMs'),
    'firstEvents': col('firstEventsHintLatency'),
    'latency_p50': col('hintLatency_p50'), 'latency_p90': col('hintLatency_p90'),
    'frameTime_p90': [
      for (final r in rows)
        switch (r['during']) {
          {'build_p90': final num b, 'raster_p90': final num ra} => math.max(b, ra),
          _ => null,
        },
    ],
    'traceFrames': col('traceFrames'),
    'readyAtDown': col('liveReadyAtDown'), 'readyWaitMs': col('readyWaitMs'), 'unpinnedAtDown': col('unpinnedAtDown'),
    'underlayWaitMs': col('underlayWaitMs'), 'underlaysAtDown': col('underlaysAtDown'),
    // 落笔那一刻视口里还没完的工作（`debugBusy`：备料 = 选中的覆盖率 / 实时会话的准备；预加载（安排了还没结束的也算）；晋升）
    'busyAtDown': col('busyAtDown'),
    'workBeforeDown': col('workBeforeDown'), 'lastWorkBeforeDownMs': col('lastWorkBeforeDownMs'),
    'sinceJobMs': col('sinceJobMs'),
    'eventsAroundDown': col('eventsAroundDown'),
    'upToFinalOnScreenMs': col('upToFinalOnScreenMs'), 'promotionMs': col('promotionMs'),
    'realAtUp': col('realAtUp'), 'upToNextReadyMs': col('upToNextReadyMs'),
    // 2026-12-10 起：各笔错开多少（[_readyShift]）、松手之后「补存那一段」（ms）和那一段里的渲染工作、松手之后的事件
    'shiftPx': col('shiftPx'), 'storeMs': col('storeMs'), 'storeWork': col('storeWork'),
    'eventsAfterUp': col('eventsAfterUp'),
    'realUpdates': col('realUpdates'),
    'realUpdateGap_p50': col('realUpdateGap_p50'), 'realUpdateGap_p90': col('realUpdateGap_p90'),
    'feedbackLatency_p50': col('feedbackLatency_p50'), 'feedbackLatency_p90': col('feedbackLatency_p90'),
    // 7d 开头的 a：各笔每帧两个会话的工作（[_frameWorkSummary]）
    'perFrame': col('perFrame'), 'maskShown': col('maskShown'), 'liveWork': col('liveWork'),
    if (_s7Only.contains('restore')) ...{'firstFrames': col('firstFrames'), 'cacheAtDown': col('cacheAtDown')},
  };
}

/// 画面上的真实结果换了几次（结果里这一笔的点数变多的帧，[recs] 是帧回调记的）、相邻两次上屏的间隔。逐帧出结果的
/// 笔这就是帧间隔；结果不逐帧的修复（7c 第二个会话：上一次算完再算下一次）是**两次更新的间隔**
Map<String, Object?> _realUpdateStats(List<(int, double?)> recs) {
  final at = <int>[];
  double? last;
  for (final r in recs) {
    final x = r.$2;
    if (x == null || (last != null && x <= last)) continue;
    last = x;
    final done = _rasterDoneOfFrameAt(r.$1);
    if (done != null) at.add(done);
  }
  final gaps = [for (var i = 1; i < at.length; i++) (at[i] - at[i - 1]) / 1000];
  return {
    'realUpdates': at.length,
    'realUpdateGap_p50': _r(_pct(gaps, .5)), 'realUpdateGap_p90': _r(_pct(gaps, .9)),
    'realUpdateGap_max': gaps.isEmpty ? null : _r(gaps.reduce(math.max)),
  };
}

/// 「松手 → 下一笔能备好」：从建出来那一刻（抬笔事件刚派发完）起每 4 ms 看一次「备好」（`debugLiveReady`：同一工具
/// 在同一处再开的会话 `readyToStart` 成立），[stableAt] 是第一段**稳住两帧**（34 ms）的「备好」开始的时刻。与「稳定
/// 下来的笔」落笔前的等法是同一个判断（那里是等到成立、再走两帧、仍然成立）；这里不另外催帧，免得改变松手之后的帧
class _ReadyWatch {
  _ReadyWatch(this.vpn) {
    _timer = Timer.periodic(const Duration(milliseconds: 4), (_) => _tick());
    _tick();
  }

  final ViewportRenderNotifier vpn;
  late final Timer _timer;
  int? _runStart;

  /// 第一段稳住的「备好」开始的时刻（Timeline 微秒）；还没有时为 null
  int? stableAt;

  /// 「备好」成立之后又不成立了几次（会话重开）
  var flips = 0;

  /// 7d 第二个会话：这期间「为什么还不算备好」（`debugNotReadyWhy`）每次变了的时刻和新的原因
  final trail = <(int, String?)>[];

  void _tick() {
    if (stableAt != null) return;
    final now = _now();
    final why = _notReadyWhy(vpn);
    if (trail.isEmpty || trail.last.$2 != why) trail.add((now, why));
    if (vpn.debugLiveReady) {
      final start = _runStart ??= now;
      if (now - start >= 34000) stableAt = start;
    } else {
      if (_runStart != null) flips++;
      _runStart = null;
    }
  }

  void stop() => _timer.cancel();
}

/// 7d 第二个会话：这时落笔为什么不算备好（`ViewportRenderNotifier.debugNotReadyWhy`；之前的产品代码没有：`?`）
String? _notReadyWhy(ViewportRenderNotifier vpn) {
  try {
    final dynamic d = vpn;
    return d.debugNotReadyWhy as String?;
  } on NoSuchMethodError {
    return '?';
  }
}

/// 新建一个局部调整的那一笔，各个目标的底图在落笔之前备好没有（`LiveSession.lacksUnderlays`；不换底的会话总是备好）；
/// 没有备好的会话、产品代码里没有这个标志时为 null
bool? _underlaysReady(ViewportRenderNotifier vpn) {
  try {
    final dynamic s = vpn.debugLiveSession;
    return s == null ? null : !(s.lacksUnderlays as bool);
  } on NoSuchMethodError {
    return null;
  }
}

/// 一共出了几帧「真实结果留着、它之后新加的那一段画成笔迹」（`ViewportRenderNotifier.debugTailFrames`）；产品代码里
/// 没有这个数时为 null
int? _tailFramesNow(ViewportRenderNotifier vpn) {
  try {
    final dynamic d = vpn;
    return d.debugTailFrames as int?;
  } on NoSuchMethodError {
    return null;
  }
}

/// 7d 第二个会话：正在用的效果 / 蒙版提示的会话一共整块画了几个目标（`LiveSession.debugFullTargets`，「还没有底图的
/// 目标」）；之前的产品代码读不到蒙版那一个：null
(int?, int?) _fullTargetsNow(ViewportRenderNotifier vpn) {
  final e = vpn.debugLiveSession?.debugFullTargets;
  int? m;
  try {
    final dynamic d = vpn;
    m = (d.debugLiveMaskSession as LiveSession?)?.debugFullTargets;
  } on NoSuchMethodError {
    m = null;
  }
  return (e, m);
}

Future<Map<String, Object?>> _strokeOnce(
  S7Tool tool,
  _Armed arm, {
  required double seconds,
  required double span,
  required bool waitReady,
  int pointer = 7,
  bool sample = true,
  double? shortPx,
  Offset shift = Offset.zero,
  Future<void> Function()? afterReady,
}) async {
  int? readyWaitMs, readyAtUs, underlayWaitMs;
  if (waitReady) {
    final vpn0 = c.read(viewportRenderProvider.notifier);
    final t0 = _now();
    final limit = _readyTimeoutMs(tool);
    // 备好的那一刻可能正好有一帧在等它：再走两帧。这两帧里会话可以又重开一次（overlay 的蒙版提示换了一张图、重新报
    // 上来）：那就接着等——要量的是落笔时备好的笔，落在重开的那几帧里的不是
    for (var i = 0; i < 40; i++) {
      final ready = await waitFor(() => vpn0.debugLiveReady, timeoutMs: limit);
      if (!_paintsLocal(tool) && ready == null) _retouchNeverReady = true;
      readyAtUs = _now();
      readyWaitMs = ((readyAtUs - t0) / 1000).round();
      await frames(2);
      if (vpn0.debugLiveReady || readyWaitMs >= limit) break;
    }
    // 底图排在「备好」之后备：再等它，至多 2 秒
    if (_underlaysReady(vpn0) == false) {
      final t1 = _now();
      await waitFor(() => _underlaysReady(vpn0) != false, timeoutMs: 2000);
      underlayWaitMs = ((_now() - t1) / 1000).round();
    }
  }
  await afterReady?.call();
  final paint = arm.paint, area = arm.area, local = arm.local;
  final n = math.max(8, (seconds * 120).round());
  // [shift]：整笔错开（[_readyShift]）
  Offset pos(int i) {
    final t = i / (n - 1);
    // [shortPx]：画面中间一条这么长（屏幕上的逻辑像素）的短直线（擦一个灰尘点那样的一笔）
    if (shortPx != null) return Offset(area.center.dx - shortPx / 2 + shortPx * t, area.center.dy) + shift;
    return Offset(
      area.left + area.width * (0.15 + span * t),
      area.center.dy + area.height * 0.3 * (span / 0.7) * math.sin(2 * math.pi * t),
    ) + shift;
  }

  // [sample] 为 false：仿制的取样偏移已经定下来（对齐），不重新取样
  if (sample && (tool == S7Tool.clone || tool == S7Tool.heal)) {
    _setSourceNear(paint, pos(0));
    await frames(2);
  }
  if (_s7ArmWaitMs > 0) await sleep(_s7ArmWaitMs);
  final docBefore = c.read(documentProvider).doc;
  final before = _paintsLocal(tool) ? _localStrokes(docBefore, local!) : _retouchCount(docBefore);
  bool has(EditDocument d) => (_paintsLocal(tool) ? _localStrokes(d, local!) : _retouchCount(d)) > before;

  final localX = [for (var i = 0; i < n; i++) paint.globalToLocal(pos(i)).dx];
  final recs = <(int, double?)>[];
  _installFrameHook();
  final fb = <(int, double?)>[];
  final vpnF = c.read(viewportRenderProvider.notifier);
  final frameWork = <_FrameWork>[];
  var workPrev = _liveWorkNow(vpnF);
  Object? rectsPrev = vpnF.debugLiveSession?.debugLastRects;
  // 7d 第二个会话：涂抹中两个会话整块画了几个目标（取每帧看到的最大值：会话是这一笔的）
  int? fullEff, fullMask;
  _frameHook = (t) {
    recs.add((t, _hintMaxX(paint.painter, localX)));
    fb.add((t, _feedbackMaxX(paint.painter, localX)));
    final (fe, fm) = _fullTargetsNow(vpnF);
    if (fe != null) fullEff = math.max(fullEff ?? 0, fe);
    if (fm != null) fullMask = math.max(fullMask ?? 0, fm);
    // 7d 开头的 a：这一帧两个会话各自的工作，效果那一侧这一次画了几块补丁（脏矩形碰到几个目标）
    final now = _liveWorkNow(vpnF);
    final rects = vpnF.debugLiveSession?.debugLastRects;
    final pieces = rects != null && !identical(rects, rectsPrev) ? rects.length : null;
    rectsPrev = rects;
    frameWork.add(_FrameWork(t, _minus(now.effect, workPrev.effect), _minus(now.mask, workPrev.mask), pieces));
    workPrev = now;
  };
  final hiAtDown = tileState(c);
  final vpn = c.read(viewportRenderProvider.notifier);
  final liveFrames0 = vpn.debugLiveFrames, liveLate0 = vpn.debugLiveLateFrames;
  final tip0 = vpn.debugTipBlockMs.length;
  final readyAtDown = vpn.debugLiveReady;
  final unpinnedAtDown = _unpinned();
  final underlaysAtDown = _underlaysReady(vpn);
  final cacheAtDown = _cacheStats();
  final trace0 = vpn.debugTraceFrames, tail0 = _tailFramesNow(vpn);
  final work0 = {for (final e in vpn.debugLiveWork.entries) e.key: List.of(e.value)};
  final asm0 = LiveSession.debugAssembles, asmPx0 = LiveSession.debugAssemblePixels;
  final skips0 = vpn.debugMaskSkips;
  final checks0 = LiveSession.debugKeptChecks, checkMs0 = LiveSession.debugKeptCheckMs;
  final marks0 = LiveSession.debugKeptMarks;
  vpn.debugLastPromotionMs = null;
  // 落笔那一刻：视口里还没完的工作、调度器里登记着的渲染任务数
  // ignore: invalid_use_of_visible_for_testing_member
  final busyAtDown = vpn.debugBusy;
  // ignore: invalid_use_of_visible_for_testing_member
  final tasksAtDown = c.read(renderSchedulerProvider).debugActiveTasks;
  final whyAtDown = _notReadyWhy(vpn);
  final synth = await _synthStroke(pos, n, pointer: pointer);
  final up = synth.up;
  // 松手那一刻画面上是不是真实结果（2026-12-08 起的口径）：抬笔事件已经派发（overlay 调过 `liveCommit`）。是 = 这一笔
  // 出过实时会话的帧，而且松手时没有留着的笔迹（留着笔迹的、修复的结果还差一截而末尾是笔迹的、不走会话的工具都不是）。
  // 是的笔，松手时画面不变，「松手 → 最终画面」量到的只是状态包含这一笔之后碰巧构建的下一帧：出表时那一行只报，
  // 另看「松手 → 下一笔能备好」
  final tracesAtUp = c.read(viewportRenderProvider).liveTraces.length;
  final realAtUp = tracesAtUp == 0 && vpn.debugLiveFrames - liveFrames0 > 0;
  final nextReady = realAtUp ? _ReadyWatch(vpn) : null;
  final g0 = _gen;
  await frames(2);
  _frameHook = null;
  final committed = has(c.read(documentProvider).doc!);

  // 松手之后：画面上完整显示的文档里有这一笔（污点修复：先是没选定源点的，再是选定之后的）
  int? resolvedAt;
  var shownPending = 0, shownFinal = 0;
  int? previewMs;
  if (committed) {
    final previewWait = nextPreview(g0, timeoutMs: 30000).then((w) => w == null ? null : ((_now() - up) / 1000).round());
    if (tool == S7Tool.spotHeal) {
      final pendingWait = _whenShown(has, timeoutMs: 30000);
      await waitFor(() => !_lastSpotPending(c.read(documentProvider).doc), timeoutMs: 30000);
      resolvedAt = _lastSpotPending(c.read(documentProvider).doc) ? null : _now();
      shownFinal = await _whenShown((d) => has(d) && !_lastSpotPending(d), timeoutMs: 30000);
      shownPending = await pendingWait;
    } else {
      shownFinal = await _whenShown(has, timeoutMs: 30000);
    }
    previewMs = await previewWait;
  }
  final work = workBetween(up, _now());
  await sleep(1300);
  // 松手 → 下一笔能备好：多数时候上面那 1.3 s 里已经有了；备料慢的（N 大、适应窗口）接着等
  if (nextReady != null && committed && nextReady.stableAt == null) {
    final left = _readyTimeoutMs(tool) - ((_now() - up) / 1000).round();
    if (left > 0) await waitFor(() => nextReady.stableAt != null, timeoutMs: left);
  }
  nextReady?.stop();
  final hint = _hintLatency(synth.at, localX, recs);
  final next = _nextFrameLatency(synth.at);
  final during = frameStats(synth.down, up);
  // 松手那一帧：松手之后 150 ms 里最长的帧（晋升、整张另存都在这里）
  final release = frameStats(up, up + 150000);
  final firstHint = recs.where((r) => r.$2 != null).map((r) => r.$1).firstOrNull;
  // 第一次画出示意的那一帧上屏；那一帧被丢掉时是随后第一帧画出来的（带着示意的）帧
  int? firstHintDone;
  final firstHintTails = <int>[];
  var hintFramesDropped = 0;
  for (final r in recs) {
    if (r.$2 == null) continue;
    firstHintDone = _rasterDoneOfFrameAt(r.$1, tailUs: firstHintTails.add);
    if (firstHintDone != null) break;
    hintFramesDropped++;
  }
  // 落笔前 100 ms 里交给 GPU 的活、最后一次交活距落笔多久；预览区的时间线里各种空闲任务上一次开始 / 做完距落笔多久
  // （`start` / `resume` / `done`：选中的覆盖率；`ckstart` / `ckdone`：检查点；`open`：会话开出来；`promoted` /
  // `liveEnd`：上一笔的晋升），落笔前 3 s 到落笔后 0.3 s 的事件（毫秒，相对落笔）
  final before100 = workBetween(synth.down - 100000, synth.down);
  int? lastWork;
  for (final e in _passes) {
    if (e.$3 <= synth.down && (lastWork == null || e.$3 > lastWork)) lastWork = e.$3;
  }
  final off = _now() - monotonicNow().inMicroseconds;
  double rel(Duration at) => (at.inMicroseconds + off - synth.down) / 1000;
  final sinceJob = <String, int>{};
  final around = <String>[];
  for (final e in vpn.debugSelEvents) {
    final ms = rel(e.$2);
    if (ms <= 0) sinceJob[e.$1.split(' ').first] = (-ms).round();
    if (ms >= -3000 && ms <= 300) around.add('${e.$1}@${ms.toStringAsFixed(1)}');
  }
  // 松手之后的事件（毫秒，相对松手；头 24 个）。「补存那一段」= 松手之后第一个 `promoted`（晋升换进画面）到它之后第一个
  // `liveEnd`（实时那一档放开）：局部画笔在规范层上补画这一笔、存回覆盖率，修饰工具存规范空间那一侧（都是
  // `LivePromotion.coverageStored`）。要存的在缓存里整块命中时这一段约为 0，`storeWork` 里没有笔画光栅化、没有 pass
  final afterUp = <String>[];
  double? promotedAt, liveEndAt;
  for (final e in vpn.debugSelEvents) {
    final ms = (e.$2.inMicroseconds + off - up) / 1000;
    if (ms < 0) continue;
    if (afterUp.length < 24) afterUp.add('${e.$1}@${ms.toStringAsFixed(1)}');
    final name = e.$1.split(' ').first;
    if (name == 'promoted') promotedAt ??= ms;
    if (name == 'liveEnd' && promotedAt != null) liveEndAt ??= ms;
  }
  final storeWork = promotedAt == null || liveEndAt == null
      ? null
      : workBetween(up + (promotedAt * 1000).round(), up + (liveEndAt * 1000).round());
  return {
    'shiftPx': [_r(shift.dx), _r(shift.dy)],
    // 落笔的时刻（Timeline 微秒；[s7ReadyStrokes] 用它给撤销之后的「换上」划界）
    'tDownUs': synth.down,
    'eventsAfterUp': afterUp,
    'storeMs': promotedAt == null || liveEndAt == null ? null : _r(liveEndAt - promotedAt),
    'storeWork': storeWork == null
        ? null
        : {for (final k in ['passes', 'passMP', 'strokeRasters', 'strokesDrawn', 'uploads']) k: storeWork[k]},
    'tool': tool.name, 'events': n, 'seconds': seconds, 'strokeCommitted': committed, 'armWaitMs': _s7ArmWaitMs,
    'waitReady': waitReady, 'readyWaitMs': readyWaitMs, 'tReadyUs': readyAtUs, 'liveReadyAtDown': readyAtDown,
    'busyAtDown': busyAtDown, 'activeTasksAtDown': tasksAtDown,
    'workBeforeDown': {for (final k in ['passes', 'passMP', 'strokeRasters', 'uploads']) k: before100[k]},
    'lastWorkBeforeDownMs': lastWork == null ? null : _r((synth.down - lastWork) / 1000),
    'sinceJobMs': sinceJob, 'eventsAroundDown': around,
    // 落笔时会话里检查点不全的目标：[缺的, 一共]。「备好」成立时缺的应当是 0
    'unpinnedAtDown': unpinnedAtDown,
    // 底图：「备好」之后又等了多久（等「备好」的那两帧里就备完了时为 null），落笔时备好没有
    'underlayWaitMs': underlayWaitMs, 'underlaysAtDown': underlaysAtDown,
    'cacheAtDown': cacheAtDown,
    // 7b 第四段：落笔 → 第一帧反馈（真实结果或者笔迹）、反馈的延迟、这一笔出了几帧笔迹
    'downToFirstFeedbackMs': _firstFrameMs(fb, synth.down),
    'feedbackLatency_p50': _r(_pct(_hintLatency(synth.at, localX, fb), .5)),
    'feedbackLatency_p90': _r(_pct(_hintLatency(synth.at, localX, fb), .9)),
    'traceFrames': vpn.debugTraceFrames - trace0,
    // 真实结果出过之后、只有末尾一段是笔迹的帧（不算在 traceFrames 里）
    'tailFrames': tail0 == null ? null : _tailFramesNow(vpn)! - tail0,
    'release': {for (final k in ['frames', 'maxFrame', 'maxTotal']) k: release[k]},
    'promotionMs': vpn.debugLastPromotionMs == null ? null : _r(vpn.debugLastPromotionMs!),
    // 留下来的图查栅格化失败：松手时等了几次、一共多少毫秒；涂抹中定底图时排了几个标记（不等）
    'keptChecks': LiveSession.debugKeptChecks - checks0, 'keptCheckMs': _r(LiveSession.debugKeptCheckMs - checkMs0),
    'keptMarks': LiveSession.debugKeptMarks - marks0,
    'areaPx': '${area.width.round()}x${area.height.round()}',
    'dispatchLag_p50': _r(_pct(synth.lagMs, .5)), 'dispatchLag_p90': _r(_pct(synth.lagMs, .9)),
    // 包含这个点的示意上屏（新口径）
    'hintLatency_p50': _r(_pct(hint, .5)), 'hintLatency_p90': _r(_pct(hint, .9)),
    'hintLatency_max': hint.isEmpty ? null : _r(hint.reduce(math.max)), 'hintLatencyEvents': hint.length,
    // 事件之后的下一帧（S8 场景 3 的口径，光标圈）
    'latency_p50': _r(_pct(next, .5)), 'latency_p90': _r(_pct(next, .9)),
    // 落笔 → 第一帧示意上屏（拖动阈值、第一次光栅化）
    'downToFirstHintMs': firstHint == null ? null : _onScreenMs(synth.down, firstHint - 1),
    // 同一件事的精确口径：第一次画出示意的**那一帧**栅格化完成。上面那个取的是「那一帧之后才开始构建的第一帧」，多算一帧
    // （60 Hz 下约 16.7 ms）；留着是为了与阶段 7 之前的基线可比。再记下头几个事件各自的延迟（事件 → 包含它的示意上屏）
    'downToFirstHintFrameMs': firstHintDone == null ? null : _r((firstHintDone - synth.down) / 1000),
    // 第一次画出示意的那一帧之前丢了几帧（构建了没栅格化）；帧回调比那一帧的 buildFinish 晚多少（ms，见 _rasterDoneOfFrameAt）
    'firstHintFramesDropped': hintFramesDropped,
    'firstHintFrameTailMs': firstHintTails.isEmpty ? null : _r(firstHintTails.first / 1000),
    'firstEventsHintLatency': [for (final v in hint.take(6)) _r(v)],
    'during': {
      for (final k in ['frames', 'build_p50', 'build_p90', 'raster_p50', 'raster_p90', 'total_p90', 'maxFrame', 'maxTotal', 'overBudget'])
        k: during[k],
    },
    'hiResTilesAtDown': hiAtDown.tiles.length, 'hiResCompleteAtDown': hiAtDown.complete,
    // 局部画笔：实时会话出了几帧，其中几帧的结果没有赶上发起它的那一帧（晚一帧上屏）
    'liveFrames': vpn.debugLiveFrames - liveFrames0, 'liveLateFrames': vpn.debugLiveLateFrames - liveLate0,
    // 这一笔在笔尖周围备了几块已提交的覆盖率、每块那一帧多等了多少毫秒
    'tipBlockMs': [for (final v in vpn.debugTipBlockMs.skip(tip0)) _r(v)],
    'upToFinalStateMs': _msFrom(up, shownFinal), 'upToFinalOnScreenMs': _onScreenMs(up, shownFinal),
    // 松手那一刻画面上是不是真实结果、那一刻画面上的笔迹数；是的笔：松手 → 同一工具在同一处再开的会话备好并稳住两帧
    // （null：没有等到，或者这一笔没有提交成），这期间「备好」成立又不成立了几次
    'realAtUp': realAtUp, 'tracesAtUp': tracesAtUp,
    'upToNextReadyMs': !committed || nextReady?.stableAt == null ? null : _r((nextReady!.stableAt! - up) / 1000),
    'nextReadyFlips': nextReady?.flips,
    'upToPreviewMs': previewMs,
    if (tool == S7Tool.spotHeal) ...{
      'upToSearchDoneMs': _msFrom(up, resolvedAt),
      'upToPendingOnScreenMs': _onScreenMs(up, shownPending),
      // 松手的时刻（Timeline 微秒）：[s7SpotStroke] 把各次搜索的起止换成相对松手的毫秒
      'upUs': up,
    },
    'workUpToFinal': work,
    // 7b 第六段 b：两个会话各自 update 了几次、提交了几个 pass、多少 MP（含拼整图）；拼整图的次数和 MP；涂抹期间的工作
    'liveWork': {
      for (final e in vpn.debugLiveWork.entries)
        e.key: [e.value[0] - work0[e.key]![0], e.value[1] - work0[e.key]![1], _r((e.value[2] - work0[e.key]![2]) / 1e6)],
    },
    'assembles': LiveSession.debugAssembles - asm0,
    'assembleMP': _r((LiveSession.debugAssemblePixels - asmPx0) / 1e6),
    'workDuring': workBetween(synth.down, up),
    ..._realUpdateStats(recs),
    'maskSkips': vpn.debugMaskSkips - skips0,
    'maskShown': c.read(maskOverlayVisibleProvider),
    'perFrame': _frameWorkSummary(frameWork, synth.down, up),
    // 7d 第二个会话：落笔时为什么不算备好；两个会话整块画了几个目标（效果、蒙版提示）；头几帧两侧的 pass 和界面线程上
    // 提交它们用的时间；松手之后「为什么还不算备好」的变化（相对松手，ms）；落笔前后、松手之后视口的每一批
    'notReadyAtDown': whyAtDown,
    'fullTargets': [fullEff, fullMask],
    'firstFrames': [
      for (final f in frameWork.where((f) => f.t >= synth.down && (f.effect[0] > 0 || f.mask[0] > 0)).take(3))
        '@${_r((f.t - synth.down) / 1000)} e${f.effect[1]}p/${_r(f.effect[3] / 1000)}ms '
            'm${f.mask[1]}p/${_r(f.mask[3] / 1000)}ms',
    ],
    'notReadyTrail': [for (final (t, w) in nextReady?.trail ?? const <(int, String?)>[]) '$w@${_r((t - up) / 1000)}'],
    'vpAroundDown': _vpBatches(synth.down - 1500000, synth.down + 500000),
    'vpAfterUp': _vpBatches(up, nextReady?.stableAt ?? up + 1000000),
  };
}

/// 一帧里实时会话的工作（帧回调时与上一帧的差）：`effect` / `mask` 各是 [update 次数, pass 数, 像素, 界面线程上提交
/// pass 的微秒]；[pieces]：效果的会话这一帧画了几块（`LiveSession.debugLastRects`；没有新的一次 update 时为 null）
class _FrameWork {
  final int t;
  final List<int> effect, mask;
  final int? pieces;
  const _FrameWork(this.t, this.effect, this.mask, this.pieces);
}

({List<int> effect, List<int> mask}) _liveWorkNow(ViewportRenderNotifier vpn) {
  List<int> of(String slot) => [...vpn.debugLiveWork[slot]!, _liveSlotUs[slot] ?? 0];
  return (effect: of('effect'), mask: of('mask'));
}

List<int> _minus(List<int> a, List<int> b) => [for (var i = 0; i < a.length; i++) a[i] - b[i]];

/// 帧回调时刻 [t] 所在的那一帧的 `FrameTiming`（与 [_rasterDoneOfFrameAt] 同一个找法）；没有报上来时为 null
ui.FrameTiming? _frameTimingAt(int t) {
  ui.FrameTiming? best;
  var bestStart = -1 << 62;
  for (final f in _timings) {
    final b = f.timestampInMicroseconds(ui.FramePhase.buildStart) + _clockOffset;
    if (b <= t + 300 && b > bestStart) {
      best = f;
      bestStart = b;
    }
  }
  if (best == null) return null;
  final tail = t - (best.timestampInMicroseconds(ui.FramePhase.buildFinish) + _clockOffset);
  return tail > _frameTailMaxUs ? null : best;
}

/// 7d 开头的 a：落笔到松手之间每帧两个会话的 pass（每次 update 几个、多少 MP、界面线程上提交用了多久）、效果那一侧每帧
/// 画了几块补丁（脏矩形碰到几个目标），以及「这一帧蒙版那一侧也更新了 / 没有更新」两类帧的栅格化时间
Map<String, Object?> _frameWorkSummary(List<_FrameWork> fw, int t0, int t1) {
  final frames = [for (final f in fw) if (f.t >= t0 && f.t <= t1) f];
  Map<String, Object?> side(List<int> Function(_FrameWork f) of) {
    final up = [for (final f in frames) if (of(f)[0] > 0) of(f)];
    final passes = [for (final w in up) w[1].toDouble()];
    final mp = [for (final w in up) w[2] / 1e6];
    final ms = [for (final w in up) w[3] / 1000];
    return {
      'frames': up.length,
      'passes_p50': _r(_pct(passes, .5)), 'passes_p90': _r(_pct(passes, .9)),
      'passes_max': passes.isEmpty ? null : _r(passes.reduce(math.max)),
      'mp_p50': _r(_pct(mp, .5)), 'submitMs_p50': _r(_pct(ms, .5)), 'submitMs_p90': _r(_pct(ms, .9)),
    };
  }

  final pieces = [for (final f in frames) if (f.pieces != null && f.effect[0] > 0) f.pieces!.toDouble()];
  final hist = <String, int>{};
  for (final p in pieces) {
    final k = p >= 4 ? '4+' : '${p.round()}';
    hist[k] = (hist[k] ?? 0) + 1;
  }
  List<double> raster(bool maskUpdated) => [
    for (final f in frames)
      if (f.effect[0] > 0 && (f.mask[0] > 0) == maskUpdated)
        if (_frameTimingAt(f.t) case final ft?) ft.rasterDuration.inMicroseconds / 1000,
  ];
  final rm = raster(true), re = raster(false);
  return {
    'effect': side((f) => f.effect),
    'mask': side((f) => f.mask),
    'pieces_p50': _r(_pct(pieces, .5)), 'pieces_max': pieces.isEmpty ? null : _r(pieces.reduce(math.max)),
    'piecesHist': hist,
    'rasterWithMask_p50': _r(_pct(rm, .5)), 'rasterWithMask_p90': _r(_pct(rm, .9)), 'framesWithMask': rm.length,
    'rasterEffectOnly_p50': _r(_pct(re, .5)), 'rasterEffectOnly_p90': _r(_pct(re, .9)), 'framesEffectOnly': re.length,
  };
}

// ── 松手的探针：松手 → 晋升换进画面这一段，逐帧记画面上有没有这一笔 ──

/// `"s7Only": "rel"` 才跑（次数 `"s7RelReps"`）；只读状态，不改 app 的行为。[where]：`1to1`（tile）/ `fit`（只有基层）。
/// [secondAfterMs]：松手之后这么多毫秒落下第二笔（上一笔还在晋升时落笔）。
///
/// 判据：`hiddenFramesOnScreen`（松手之后 500 ms 里上了屏、画面上却没有这一笔的帧）= 0。涂抹中的实时画面被撤掉、
/// 晋升出来的还没有换上的那几帧就是它（Windows 适应窗口量到过每次松手 1–3 帧）。
///
/// 每一帧画完（持久的帧回调，排在 build / paint 之后）记下这一帧构建时的状态；状态每变一次另记一次。状态的代码：
/// L = `liveBase` 不为 null（涂抹中的那一张，或者晋升之后留着的那一张：都带着这一笔）；B = 基层的文档里有这一笔；
/// T = `liveTiles` 不空；A = `tiles` 这张表在落笔之后换过（晋升换进去了）；S = `shownDoc` 里有这一笔；
/// M = `liveMask` 不为 null；t = 有笔迹；`p<n>` = 画面上的反馈（笔迹或者真实结果）包含这一笔的前 n 个点。
/// 画面上有这一笔：适应窗口 = L 或 B；1:1 = T 或 A 或 S
Future<Map<String, Object?>> s7ReleaseProbe(String where, bool mask, int rep, {int? secondAfterMs}) => scenario(
  's7_release_probe_${where}_${mask ? 'm' : 'e'}${secondAfterMs == null ? '' : '_2nd$secondAfterMs'}_$rep',
  () async {
    final maskBefore = c.read(maskOverlayVisibleProvider);
    c.read(maskOverlayVisibleProvider.notifier).set(mask);
    await frames(3);
    final arm = await _armTool(S7Tool.local);
    if (arm == null) return {'error': 'overlay not found'};
    final vpn = c.read(viewportRenderProvider.notifier);
    final readyWaitMs = await waitFor(() => vpn.debugLiveReady, timeoutMs: 30000);
    await frames(2);
    final area = arm.area, local = arm.local!;
    const n = 72; // 0.6 s
    Offset pos(int i) {
      final t = i / (n - 1);
      return Offset(
        area.left + area.width * (0.2 + 0.4 * t),
        area.center.dy + area.height * 0.2 * math.sin(2 * math.pi * t),
      );
    }

    final before = _localStrokes(c.read(documentProvider).doc, local);
    bool has(EditDocument? d) => d != null && _localStrokes(d, local) > before;
    final tilesAtDown = c.read(viewportRenderProvider).tiles;
    String code(ViewportRenderState s) =>
        '${s.liveBase != null ? 'L' : ''}${has(s.baseDoc) ? 'B' : ''}${s.liveTiles.isNotEmpty ? 'T' : ''}'
        '${identical(s.tiles, tilesAtDown) ? '' : 'A'}${has(s.shownDoc) ? 'S' : ''}'
        '${s.liveMask != null ? 'M' : ''}${s.liveTraces.isNotEmpty ? 't' : ''}p${vpn.debugFeedbackShownPoints}';
    final fit = where == 'fit';
    bool vis(String k) => fit ? (k.contains('L') || k.contains('B')) : (k.contains('T') || k.contains('A') || k.contains('S'));
    final states = <(int, String)>[];
    final sub = c.listen(viewportRenderProvider, (_, s) {
      final k = code(s);
      if (states.isEmpty || states.last.$2 != k) states.add((_now(), k));
    });
    final recs = <(int, String)>[];
    _installFrameHook();
    _frameHook = (t) => recs.add((t, code(c.read(viewportRenderProvider))));
    final clockOff = _now() - monotonicNow().inMicroseconds;
    final m0 = monotonicNow();
    final readyAtDown = vpn.debugLiveReady;
    final hiAtDown = tileState(c);
    vpn.debugLastPromotionMs = null;
    final synth = await _synthStroke(pos, n);
    final up = synth.up;
    int? secondDown;
    if (secondAfterMs != null) {
      if (secondAfterMs > 0) await sleep(secondAfterMs);
      final s2 = await _synthStroke((i) => pos(i * 2) + const Offset(0, 36), 24, pointer: 8);
      secondDown = s2.down;
    }
    // 不另外催帧：只看 app 自己出的帧
    await sleep(600);
    _frameHook = null;
    sub.close();
    final promotionMs = vpn.debugLastPromotionMs;
    await sleep(1500); // FrameTiming 批量送达
    String rel(int t) => ((t - up) / 1000).toStringAsFixed(1);
    final events = [
      for (final e in vpn.debugSelEvents)
        if (e.$2 >= m0 && e.$1.length < 12) '${e.$1}@${rel(e.$2.inMicroseconds + clockOff)}',
    ];
    final frameLog = <String>[];
    var hidden = 0, hiddenShown = 0;
    int? hiddenFrom, hiddenTo;
    var lastVisBeforeUp = false;
    for (final r in recs) {
      if (r.$1 < up) {
        lastVisBeforeUp = vis(r.$2);
        if (r.$1 < up - 40000) continue;
      }
      final done = _rasterDoneOfFrameAt(r.$1);
      frameLog.add('${rel(r.$1)}${done == null ? 'x' : '>${rel(done)}'}:${r.$2.isEmpty ? '-' : r.$2}');
      if (r.$1 < up || r.$1 > up + 500000) continue;
      if (!vis(r.$2)) {
        hidden++;
        if (done != null) {
          hiddenShown++;
          hiddenFrom ??= done;
        }
      } else if (hiddenFrom != null && hiddenTo == null && done != null) {
        hiddenTo = done;
      }
    }
    // 第二笔：落下之后第一帧画面上有它的点（笔迹或真实结果）/ 有它的点、没有笔迹（真实结果），距落下的毫秒数
    double? secondFirst({required bool real}) {
      if (secondDown == null) return null;
      for (final r in recs) {
        if (r.$1 < secondDown) continue;
        final m = RegExp(r'p(\d+)$').firstMatch(r.$2);
        if (m == null || int.parse(m.group(1)!) <= 0 || (real && r.$2.contains('t'))) continue;
        final done = _rasterDoneOfFrameAt(r.$1);
        if (done != null) return _r((done - secondDown) / 1000);
      }
      return null;
    }

    _disarmTool(arm.toolBefore);
    c.read(maskOverlayVisibleProvider.notifier).set(maskBefore);
    return {
      'where': where, 'mask': mask, 'rep': rep, 'secondAfterMs': secondAfterMs,
      'secondDownAfterUpMs': secondDown == null ? null : _r((secondDown - up) / 1000),
      'secondFirstFeedbackMs': secondFirst(real: false), 'secondFirstRealMs': secondFirst(real: true),
      'readyWaitMs': readyWaitMs, 'liveReadyAtDown': readyAtDown,
      'hiResTilesAtDown': hiAtDown.tiles.length, 'hiResCompleteAtDown': hiAtDown.complete,
      'strokeCommitted': has(c.read(documentProvider).doc),
      'promotionMs': promotionMs == null ? null : _r(promotionMs),
      'visibleBeforeUp': lastVisBeforeUp,
      // 松手之后 500 ms 里，构建时画面上没有这一笔的帧数；其中真的栅格化了（上屏了）的；这一段在屏幕上持续了多久
      'hiddenFrames': hidden, 'hiddenFramesOnScreen': hiddenShown,
      'hiddenOnScreenMs': hiddenFrom == null || hiddenTo == null ? null : _r((hiddenTo - hiddenFrom) / 1000),
      'selEvents': events,
      // 状态的变化（相对松手的毫秒：代码）；各帧（帧回调的时刻 > 那一帧栅格化完成的时刻：代码；x = 没有栅格化）
      'states': [for (final s in states) if (s.$1 >= up - 40000) '${rel(s.$1)}:${s.$2.isEmpty ? '-' : s.$2}'],
      'framesAroundUp': frameLog.take(60).toList(),
    };
  },
);

/// 连着点三下（局部画笔，1:1，等会话备好再点第一下；每一下按住约 60 ms、动不到 3 px，抬起之后隔 [gapMs] 点下一下）：
/// 每一下落下 → 第一帧画面上有它的点的毫秒数、那一帧是不是笔迹（下一下落下之前没有出来的为 null）。
/// `"s7Only": "rel"` 的最后跑，只记
Future<Map<String, Object?>> s7TripleTap(int rep, {int gapMs = 60}) => scenario('s7_triple_tap_$rep', () async {
  await frames(3);
  final arm = await _armTool(S7Tool.local);
  if (arm == null) return {'error': 'overlay not found'};
  final vpn = c.read(viewportRenderProvider.notifier);
  final readyWaitMs = await waitFor(() => vpn.debugLiveReady, timeoutMs: 30000);
  await frames(2);
  final readyAtDown = vpn.debugLiveReady;
  final area = arm.area;
  final before = _localStrokes(c.read(documentProvider).doc, arm.local!);
  final recs = <(int, int, bool)>[];
  _installFrameHook();
  _frameHook = (t) => recs.add((t, vpn.debugFeedbackShownPoints, c.read(viewportRenderProvider).liveTraces.isNotEmpty));
  final downs = <int>[];
  for (var k = 0; k < 3; k++) {
    final p = Offset(area.left + area.width * (0.3 + 0.15 * k), area.center.dy + area.height * (0.1 * rep - 0.05));
    downs.add((await _synthStroke((i) => p + Offset(0.4 * i, 0), 8, pointer: 50 + k)).down);
    if (k < 2) await sleep(gapMs);
  }
  await sleep(600);
  _frameHook = null;
  await sleep(1500); // FrameTiming 批量送达
  final first = <double?>[], trace = <bool?>[];
  for (var k = 0; k < 3; k++) {
    final from = downs[k], to = k < 2 ? downs[k + 1] : null;
    (double, bool)? hit;
    for (final r in recs) {
      if (r.$1 < from || (to != null && r.$1 >= to) || r.$2 <= 0) continue;
      final done = _rasterDoneOfFrameAt(r.$1);
      if (done == null) continue;
      hit = (_r((done - from) / 1000), r.$3);
      break;
    }
    first.add(hit?.$1);
    trace.add(hit?.$2);
  }
  _disarmTool(arm.toolBefore);
  return {
    'rep': rep, 'gapMs': gapMs, 'readyWaitMs': readyWaitMs, 'liveReadyAtDown': readyAtDown,
    'strokesCommitted': _localStrokes(c.read(documentProvider).doc, arm.local!) - before,
    'tapFirstFeedbackMs': first, 'tapFirstIsTrace': trace,
  };
});

/// M3「紧跟着换」：1:1、蒙版提示开，局部画笔指着带画笔的局部调整，等备好画一笔；之后 [count] 次：等会话备好，改一处让
/// 可见的蒙版 tile 全都换键、缓存里没有的（这个局部调整反转一次、第一个画笔组件的不透明度每次不同），记下改完 → 下一笔的
/// 会话备好（与「撤销 → 下一笔备好」同一个口径），再画那一笔（之后撤掉）。`"s7Only": "m3inv"` 点名才跑
Future<Map<String, Object?>> s7InvertThenReady({int count = 6}) => scenario('s7_invert_then_ready', () async {
  final maskBefore = c.read(maskOverlayVisibleProvider);
  c.read(maskOverlayVisibleProvider.notifier).set(true);
  await frames(3);
  final arm = await _armTool(S7Tool.local);
  if (arm == null) return {'error': 'overlay not found'};
  final local = arm.local!;
  final vpn = c.read(viewportRenderProvider.notifier);
  final docs = c.read(documentProvider.notifier);
  final editToReady = <int?>[], first = <double?>[], readyAtDown = <bool?>[];
  try {
    var row = await _strokeOnce(S7Tool.local, arm, seconds: 1, span: 0.5, waitReady: true, sample: false, pointer: 110);
    if (row['strokeCommitted'] == true) await _undoStroke(S7Tool.local, local);
    for (var k = 1; k <= count; k++) {
      await waitFor(() => vpn.debugLiveReady, timeoutMs: 30000);
      await frames(2);
      await sleep(500);
      final tEdit = _now();
      docs.apply((d) => d.updateLocal(local, (l) {
        final i = l.components.indexWhere((x) => x is BrushComponent);
        return l.copyWith(
          invert: !l.invert,
          components: [
            for (final (j, x) in l.components.indexed)
              j == i ? (x as BrushComponent).copyWith(opacity: 1 - 0.02 * k) : x,
          ],
        );
      }));
      row = await _strokeOnce(
          S7Tool.local, arm, seconds: 1, span: 0.5, waitReady: true, sample: false, pointer: 110 + k, shift: _readyShift(k));
      final tr = row['tReadyUs'] as int?;
      editToReady.add(tr == null ? null : ((tr - tEdit) / 1000).round());
      first.add((row['downToFirstHintFrameMs'] as num?)?.toDouble());
      readyAtDown.add(row['liveReadyAtDown'] as bool?);
      if (row['strokeCommitted'] == true) await _undoStroke(S7Tool.local, local);
    }
  } finally {
    _disarmTool(arm.toolBefore);
    c.read(maskOverlayVisibleProvider.notifier).set(maskBefore);
  }
  return {'count': count, 'editToReadyMs': editToReady, 'downToFirstHintFrameMs': first, 'liveReadyAtDown': readyAtDown};
});

// ── 改大小之后的下一笔（`"s7Only"` 里点名 `resize`）──

double _toolRadius(S7Tool tool) => _paintsLocal(tool)
    ? c.read(brushSettingsProvider).radius
    : c.read(retouchToolProvider).brushes[_kindOf(tool)]!.radius;

void _setToolRadius(S7Tool tool, double radius) {
  if (_paintsLocal(tool)) {
    c.read(brushSettingsProvider.notifier).setRadius(radius);
  } else {
    final kind = _kindOf(tool);
    c.read(retouchToolProvider.notifier).setBrush(kind, c.read(retouchToolProvider).brushes[kind]!.copyWith(radius: radius));
  }
}

/// [tool] 在手、备好之后：不改大小、改一步（×1.2 / ÷1.2，再走两帧）各落 [count] 笔，两种交替；每一笔之后撤销，大小改回来，
/// 等备好再画下一笔。落笔时还算不算备好、落笔 → 第一帧反馈、其中出了几帧笔迹。开头的一笔不计（仿制、修复由它定下取样的偏移）
Future<Map<String, Object?>> s7ResizeThenStroke(S7Tool tool, String view, {int count = 5}) =>
    scenario('s7_resize_${tool.name}_$view', () async {
      _retouchNeverReady = false;
      final maskBefore = c.read(maskOverlayVisibleProvider);
      c.read(maskOverlayVisibleProvider.notifier).set(true);
      await frames(3);
      final arm = await _armTool(tool);
      if (arm == null) return {'error': 'overlay not found'};
      final vpn = c.read(viewportRenderProvider.notifier);
      final base = _toolRadius(tool);
      final rows = {'same': <Map<String, Object?>>[], 'resized': <Map<String, Object?>>[]};
      final undone = <bool>[], localsAfterUndo = <int>{};
      try {
        Future<Map<String, Object?>> stroke(int k, {bool resize = false}) async {
          await waitFor(() => vpn.debugLiveReady, timeoutMs: 30000);
          final row = await _strokeOnce(
            tool,
            arm,
            seconds: 0.5,
            span: 0.4,
            waitReady: true,
            sample: k == 0,
            pointer: 130 + k,
            shift: _readyShift(k),
            afterReady: resize
                ? () async {
                    _setToolRadius(tool, k.isOdd ? base * 1.2 : base / 1.2);
                    await frames(2);
                  }
                : null,
          );
          undone.add(row['strokeCommitted'] == true && await _undoStroke(tool, arm.local));
          localsAfterUndo.add(c.read(documentProvider).doc!.locals.length);
          _setToolRadius(tool, base);
          await frames(2);
          return row;
        }

        await stroke(0);
        for (var k = 1; k <= 2 * count; k++) {
          final resize = (k - 1) % 4 == 1 || (k - 1) % 4 == 2;
          rows[resize ? 'resized' : 'same']!.add(await stroke(k, resize: resize));
        }
      } finally {
        _setToolRadius(tool, base);
        _disarmTool(arm.toolBefore);
        if (tool == S7Tool.dodge) _placed = null;
        c.read(maskOverlayVisibleProvider.notifier).set(maskBefore);
      }
      return {
        'tool': tool.name, 'view': view, 'count': count, 'radius': base,
        'undone': undone.every((v) => v), 'localsAfterUndo': localsAfterUndo.toList(),
        for (final e in rows.entries)
          e.key: {
            for (final (name, key) in const [
              ('liveReadyAtDown', 'liveReadyAtDown'),
              ('notReadyAtDown', 'notReadyAtDown'),
              ('firstFeedbackMs', 'downToFirstFeedbackMs'),
              ('firstHintFrameMs', 'downToFirstHintFrameMs'),
              ('traceFrames', 'traceFrames'),
              ('readyWaitMs', 'readyWaitMs'),
              ('underlayWaitMs', 'underlayWaitMs'),
              ('underlaysAtDown', 'underlaysAtDown'),
              ('firstFrames', 'firstFrames'),
            ])
              name: [for (final r in e.value) r[key]],
            'maxFrame': [for (final r in e.value) (r['during'] as Map)['maxFrame']],
          },
      };
    });

/// [tool] 备好之后连着改大小：[steps] 步，每 33 ms 一步（×1.2，到了上限就往回走），共 [reps] 遍。这期间的帧（build、raster 里
/// 长的那个；`maxTotal` 是 vsync 到栅格化结束）、会话重开了几次、停下之后多久又备好
Future<Map<String, Object?>> s7ResizeContinuous(S7Tool tool, String view, {int steps = 25, int reps = 3}) =>
    scenario('s7_resize_run_${tool.name}_$view', () async {
      _retouchNeverReady = false;
      final arm = await _armTool(tool);
      if (arm == null) return {'error': 'overlay not found'};
      final vpn = c.read(viewportRenderProvider.notifier);
      final base = _toolRadius(tool);
      const maxRadius = kRetouchRadiusMax;
      final out = <Map<String, Object?>>[];
      try {
        for (var rep = 0; rep < reps; rep++) {
          _setToolRadius(tool, base);
          await frames(2);
          final ready = await waitFor(() => vpn.debugLiveReady, timeoutMs: 30000) != null;
          await sleep(500);
          var r = base, up = true;
          final t0 = _now();
          for (var i = 0; i < steps; i++) {
            if (up && r * 1.2 > maxRadius) up = false;
            r = up ? r * 1.2 : r / 1.2;
            _setToolRadius(tool, r);
            final left = t0 + (i + 1) * 33000 - _now();
            if (left > 0) await Future<void>.delayed(Duration(microseconds: left));
          }
          final t1 = _now();
          final again = await waitFor(() => vpn.debugLiveReady, timeoutMs: 30000) != null;
          final tReady = _now();
          await sleep(800);
          double maxOf(ui.FrameTiming f) => math.max(f.buildDuration.inMicroseconds, f.rasterDuration.inMicroseconds) / 1000;
          bool within(ui.FrameTiming f, int a, int b) {
            final v = f.timestampInMicroseconds(ui.FramePhase.vsyncStart) + _clockOffset;
            return v >= a && v <= b;
          }

          final during = [for (final f in _timings) if (within(f, t0, t1)) maxOf(f)];
          final fs = frameStats(t0, t1), after = frameStats(t1, tReady + 100000);
          final off = _now() - monotonicNow().inMicroseconds;
          out.add({
            'readyBefore': ready, 'ms': _r((t1 - t0) / 1000), 'lastRadius': _r3(r),
            'frames': during.length, 'p90': _r(_pct(during, .9)), 'maxFrame': fs['maxFrame'], 'maxTotal': fs['maxTotal'],
            'over33': during.where((v) => v > 33).length, 'longFrames': fs['longFrames'],
            'opens': vpn.debugSelEvents.where((e) {
              final at = e.$2.inMicroseconds + off;
              return e.$1 == 'open' && at >= t0 && at <= tReady;
            }).length,
            'toReadyMs': again ? _r((tReady - t1) / 1000) : null,
            'afterMaxFrame': after['maxFrame'], 'afterMaxTotal': after['maxTotal'],
          });
        }
      } finally {
        _setToolRadius(tool, base);
        _disarmTool(arm.toolBefore);
      }
      return {'tool': tool.name, 'view': view, 'steps': steps, 'reps': out};
    });

/// 改大小的一组：局部画笔、仿制、修复、减淡（没有选中的项）各自的下一笔；修复连着改，仿制照样改一遍作对照（它不重开会话）。
/// 修复、仿制连着改之前已经由前面的一笔定下取样的偏移
Future<void> _resizeGroup(String view, Future<void> Function(Future<Map<String, Object?>> Function() s) run) async {
  final only = (_cfg['s7ResizeTools'] as String?)?.split(',');
  bool wanted(S7Tool t) => only == null || only.contains(t.name);
  for (final tool in const [S7Tool.local, S7Tool.clone, S7Tool.heal, S7Tool.dodge].where(wanted)) {
    await run(() => s7ResizeThenStroke(tool, view));
    await sleep(800);
  }
  for (final tool in const [S7Tool.heal, S7Tool.clone].where(wanted)) {
    await run(() => s7ResizeContinuous(tool, view));
    await sleep(800);
  }
}

// ── 画得很久的一笔（`"s7Only"` 里点名 `long`）──

/// `"s7LongBox": 110`：来回涂的那一块的边长（逻辑像素，默认 300；大片的那一笔不受影响）。同样的点数，块越小、笔越粗
/// （`"brushRadius"`），压在笔尖底下的笔迹越多
final double _s7LongBox = ((_cfg['s7LongBox'] as num?) ?? 300).toDouble();

/// 在 [box] 里来回涂的 [n] 个点：横着一趟 [sweep] 个事件（两头慢、中间快），同时往下挪 [gap]（除得尽时；否则略小）；
/// 到底之后沿直线回到顶上接着涂，中间不抬手。从中间一行的边上开始
List<Offset> _scrubPath(Rect box, int n, {required double gap, required int sweep}) {
  final rows = math.max(2, (box.height / gap).ceil()), down = rows * sweep;
  Offset at(double row) =>
      Offset(box.left + box.width * (1 - math.cos(math.pi * row)) / 2, box.top + box.height * row / rows);
  final bottom = at(rows.toDouble()), start = rows ~/ 2 * sweep;
  return [
    for (var i = 0; i < n; i++)
      switch ((start + i) % (down + sweep)) {
        final k when k <= down => at(k / sweep),
        final k => Offset.lerp(bottom, box.topLeft, (k - down) / sweep)!,
      },
  ];
}

/// [t0, t1) 里开始的帧：帧时间（build、raster 里长的那个）、超过一帧的帧数、build 和 raster 的 p90；[passes]（每一帧画完的
/// 时刻、比上一帧多了几个笔画的中间 pass）在这一段里的总数和每帧的个数
Map<String, Object?> _longSegment(int t0, int t1, List<(int, int)> passes) {
  final fs = [
    for (final f in _timings)
      if (f.timestampInMicroseconds(ui.FramePhase.vsyncStart) + _clockOffset case final v when v >= t0 && v < t1) f,
  ];
  final build = [for (final f in fs) f.buildDuration.inMicroseconds / 1000];
  final raster = [for (final f in fs) f.rasterDuration.inMicroseconds / 1000];
  final frame = [for (var i = 0; i < fs.length; i++) math.max(build[i], raster[i])];
  final perFrame = [for (final (t, k) in passes) if (t >= t0 && t < t1) k.toDouble()];
  return {
    'ms': _r((t1 - t0) / 1000), 'frames': fs.length,
    'p50': _r(_pct(frame, .5)), 'p90': _r(_pct(frame, .9)), 'max': frame.isEmpty ? null : _r(frame.reduce(math.max)),
    'over': frame.where((v) => v > 1000 / _refreshRate).length, 'over16_7': frame.where((v) => v > 16.7).length,
    'build_p90': _r(_pct(build, .9)), 'raster_p90': _r(_pct(raster, .9)),
    'passes': perFrame.fold(0.0, (a, b) => a + b).round(),
    'passesPerFrame_p50': _r(_pct(perFrame, .5)),
    'passesPerFrame_max': perFrame.isEmpty ? null : perFrame.reduce(math.max).round(),
  };
}

/// [tool] 备好之后画 [count] 笔、每笔 [points] 个点（120 Hz，一直不抬手），每笔画完撤销、等备好再画下一笔。在画面中间
/// 300 × 300 逻辑像素（[_s7LongBox]）的一块里来回涂（[wide]：900 × 600，横扫快一倍；画面没有这么大时收进画面里），
/// 相邻两趟隔一个笔的半径。每 200 个点一段（[_longSegment]），`last200` 是最后 200 个点。x 不单调，不报延迟
Future<Map<String, Object?>> s7LongStroke(
  S7Tool tool,
  String view, {
  required int points,
  int count = 1,
  bool mask = true,
  bool wide = false,
  String suffix = '',
}) => scenario('s7_long_${tool.name}_${view}_$points${wide ? '_wide' : ''}${mask ? '' : '_nomask'}$suffix', () async {
  _retouchNeverReady = false;
  final maskBefore = c.read(maskOverlayVisibleProvider);
  c.read(maskOverlayVisibleProvider.notifier).set(mask);
  await frames(3);
  _Armed? arm;
  try {
    arm = await _armTool(tool);
    if (arm == null) return {'error': 'overlay not found'};
    final local = arm.local, area = arm.area;
    final vpn = c.read(viewportRenderProvider.notifier);
    // 仿制的取样偏移由开头不计的一笔定下
    if (!_paintsLocal(tool)) {
      final row = await _strokeOnce(tool, arm, seconds: 0.5, span: 0.4, waitReady: false, pointer: 160);
      if (row['strokeCommitted'] == true) await _undoStroke(tool, local);
    }
    final radius = _toolRadius(tool) * arm.paint.size.width;
    final box = Rect.fromCenter(
      center: area.center,
      width: math.min(wide ? 900 : _s7LongBox, area.width),
      height: math.min(wide ? 600 : _s7LongBox, area.height),
    );
    // 约 1500 逻辑像素每秒，大片的 3000
    final sweep = math.max(8, (box.width / (wide ? 25 : 12.5)).round());
    List<int> lengths(EditDocument d) => [
      if (_paintsLocal(tool))
        for (final b in d.localById(local!)!.components.whereType<BrushComponent>())
          for (final s in b.strokes) s.points.length
      else
        for (final s in d.retouchStrokes) s.stroke.points.length,
    ];
    final strokes = <Map<String, Object?>>[];
    for (var k = 0; k < count; k++) {
      final path = _scrubPath(box.shift(_readyShift(k)), points, gap: radius, sweep: sweep);
      for (var i = 0; i < 40; i++) {
        if (await waitFor(() => vpn.debugLiveReady, timeoutMs: 30000) == null) break;
        await frames(2);
        if (vpn.debugLiveReady) break;
      }
      final before = _strokesOf(tool, c.read(documentProvider).doc, local);
      bool has(EditDocument d) => _strokesOf(tool, d, local) > before;
      final ready = vpn.debugLiveReady, why = _notReadyWhy(vpn);
      final live0 = vpn.debugLiveFrames, late0 = vpn.debugLiveLateFrames, trace0 = vpn.debugTraceFrames;
      final tail0 = _tailFramesNow(vpn);
      final passes = <(int, int)>[];
      // ignore: invalid_use_of_visible_for_testing_member
      var total = StrokeRasterizer.debugTotalIntermediatePasses;
      _installFrameHook();
      _frameHook = (t) {
        // ignore: invalid_use_of_visible_for_testing_member
        final now = StrokeRasterizer.debugTotalIntermediatePasses;
        passes.add((t, now - total));
        total = now;
      };
      final synth = await _synthStroke((i) => path[i], points, pointer: 161 + k);
      final live = vpn.debugLiveFrames - live0, late = vpn.debugLiveLateFrames - late0;
      final trace = vpn.debugTraceFrames - trace0, tail = tail0 == null ? null : _tailFramesNow(vpn)! - tail0;
      await frames(2);
      _frameHook = null;
      final doc = c.read(documentProvider).doc!;
      final committed = has(doc);
      final shown = committed ? await _whenShown(has) : 0;
      await sleep(1300);
      int from(int i) => i >= points ? synth.up : synth.at[i];
      strokes.add({
        'strokeCommitted': committed,
        // 提交的那一笔有几个点（文档里最长的一笔）；少于事件数：有的点落在没有原像的地方
        'pointsCommitted': committed ? lengths(doc).reduce(math.max) : null,
        'liveReadyAtDown': ready, 'notReadyAtDown': why,
        'liveFrames': live, 'liveLateFrames': late, 'traceFrames': trace, 'tailFrames': tail,
        'seconds': _r((synth.up - synth.down) / 1e6),
        'dispatchLag_p90': _r(_pct(synth.lagMs, .9)), 'dispatchLag_max': _r(synth.lagMs.reduce(math.max)),
        'segments': [for (var i = 0; i < points; i += 200) _longSegment(from(i), from(i + 200), passes)],
        'last200': _longSegment(from(math.max(0, points - 200)), synth.up, passes),
        'upToFinalOnScreenMs': _onScreenMs(synth.up, shown),
        'undone': committed && await _undoStroke(tool, local),
      });
    }
    return {
      'tool': tool.name, 'view': view, 'points': points, 'mask': mask, 'budgetMs': _r(1000 / _refreshRate),
      'boxPx': '${box.width.round()}x${box.height.round()}', 'radiusPx': _r(radius), 'sweepEvents': sweep,
      'strokes': strokes,
    };
  } finally {
    _frameHook = null;
    if (arm != null) _disarmTool(arm.toolBefore);
    c.read(maskOverlayVisibleProvider.notifier).set(maskBefore);
  }
});

/// 画得很久的一组。500、2000 点各两笔，蒙版提示开着；N = 0 时另加：蒙版提示关着的 2000 点两笔，1:1 的 5000 点一笔、仿制
/// 2000 点一笔，适应窗口的大片来回扫 2000 点一笔
Future<void> _longGroup(
  String label,
  String view,
  Future<void> Function(Future<Map<String, Object?>> Function() s) run,
) async {
  final fit = view == 'fit';
  for (final s in [
    () => s7LongStroke(S7Tool.local, view, points: 500, count: 2),
    () => s7LongStroke(S7Tool.local, view, points: 2000, count: 2),
    if (label == '0') ...[
      () => s7LongStroke(S7Tool.local, view, points: 2000, count: 2, mask: false),
      if (fit) () => s7LongStroke(S7Tool.local, view, points: 2000, wide: true),
      if (!fit) () => s7LongStroke(S7Tool.local, view, points: 5000),
      if (!fit) () => s7LongStroke(S7Tool.clone, view, points: 2000),
    ],
  ]) {
    await run(s);
    await sleep(800);
  }
}

// ── 7b 第六段 b：适应窗口每帧的代价，分项 ──

/// 适应窗口、等会话备好的一笔，按 [variant] 开关分项（`fitb` 点名才跑）：`n` 照常；`na` 整层的目标不拼整图、不换上屏
/// （`LiveSession.debugNoAssemble`，画面不对）；`lf` 基层用 `FilterQuality.low` 显示（没有 mipmap，画面不同）；`nx` 蒙版提示
/// 每帧都更新（隔帧之前的做法，`ViewportRenderNotifier.maskEveryOtherFrame` = false）。[mask]：蒙版提示开 / 关
Future<Map<String, Object?>> s7FitVariant(bool mask, String variant) async {
  final maskBefore = c.read(maskOverlayVisibleProvider);
  c.read(maskOverlayVisibleProvider.notifier).set(mask);
  LiveSession.debugNoAssemble = variant == 'na';
  ViewportBaseLayer.debugFilterQuality = variant == 'lf' ? FilterQuality.low : null;
  ViewportRenderNotifier.maskEveryOtherFrame = variant != 'nx';
  await frames(3);
  try {
    return await s7Stroke(S7Tool.local, seconds: 2, span: 0.7, waitReady: true, suffix: '_fitb_${mask ? 'm' : 'e'}_$variant');
  } finally {
    LiveSession.debugNoAssemble = false;
    ViewportBaseLayer.debugFilterQuality = null;
    ViewportRenderNotifier.maskEveryOtherFrame = true;
    c.read(maskOverlayVisibleProvider.notifier).set(maskBefore);
    await frames(3);
  }
}

/// 一个 pass 在 GPU 上多久：画 [reps] 次，每次之后读回一个像素（Impeller 上 `toImage` 在提交时就返回）。返回中位数（ms）
Future<double> _gpuMs(int reps, ui.Image? Function() make) async {
  final ts = <double>[];
  for (var i = 0; i < reps; i++) {
    final sw = Stopwatch()..start();
    final img = make();
    if (img == null) return -1;
    final rec = ui.PictureRecorder();
    ui.Canvas(rec).drawImageRect(img, const Rect.fromLTWH(0, 0, 1, 1), const Rect.fromLTWH(0, 0, 1, 1), Paint());
    final pic = rec.endRecording();
    final one = pic.toImageSync(1, 1);
    await one.toByteData();
    ts.add(sw.elapsedMicroseconds / 1000);
    one.dispose();
    pic.dispose();
    img.dispose();
    await frames(1);
  }
  ts.sort();
  return _r(ts[ts.length ~/ 2]);
}

/// 适应窗口：基层那一张整图（[w]×[h]）拼一次（逐字节拷贝，与 `LiveSession._merge` 同样的画法）、拷成新图后缩小显示
/// （medium 要生成 mipmap / low 不要）在 GPU 上各多久。每样减去「1×1 的 pass + 读回」的往返
Future<Map<String, Object?>> s7FitProbes() => scenario('s7_fit_gpu_probes', () async {
  final base = c.read(viewportRenderProvider).base;
  if (base == null) return {'error': 'no base'};
  final w = base.width, h = base.height;
  final vr = _viewerGlobalRect();
  if (vr == null) return {'error': 'no viewer'};
  final dpr = ui.PlatformDispatcher.instance.views.first.devicePixelRatio;
  final fit = math.min(vr.width * dpr / w, vr.height * dpr / h);
  final sw = (w * fit).round(), sh = (h * fit).round();
  final copy = Paint()
    ..blendMode = BlendMode.src
    ..filterQuality = FilterQuality.none;
  ui.Image draw(int ow, int oh, void Function(Canvas c) f) {
    final rec = ui.PictureRecorder();
    f(Canvas(rec));
    final pic = rec.endRecording();
    final img = pic.toImageSync(ow, oh);
    pic.dispose();
    return img;
  }

  ui.Image assemble() => draw(w, h, (cv) => cv.drawImage(base, Offset.zero, copy));
  ui.Image shownWith(FilterQuality q, {required bool fresh}) {
    final src = fresh ? assemble() : base;
    final img = draw(sw, sh, (cv) {
      cv.drawImageRect(src, Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
          Rect.fromLTWH(0, 0, sw.toDouble(), sh.toDouble()), Paint()..filterQuality = q);
    });
    if (fresh) src.dispose();
    return img;
  }

  const reps = 15;
  final rt = await _gpuMs(reps, () => draw(1, 1, (cv) => cv.drawRect(const Rect.fromLTWH(0, 0, 1, 1), Paint())));
  final asm = await _gpuMs(reps, assemble);
  final medFresh = await _gpuMs(reps, () => shownWith(FilterQuality.medium, fresh: true));
  final lowFresh = await _gpuMs(reps, () => shownWith(FilterQuality.low, fresh: true));
  final medSame = await _gpuMs(reps, () => shownWith(FilterQuality.medium, fresh: false));
  final lowSame = await _gpuMs(reps, () => shownWith(FilterQuality.low, fresh: false));
  return {
    'layer': '${w}x$h', 'screen': '${sw}x$sh', 'roundTripMs': rt,
    'assembleMs': asm, 'freshMediumMs': medFresh, 'freshLowMs': lowFresh, 'sameMediumMs': medSame, 'sameLowMs': lowSame,
  };
});

/// Windows 适应窗口：选中工具时整层的覆盖率备料（缓存里的覆盖率先清掉）在栅格线程上占多久、分几次交出去。每 4 ms 往
/// 栅格线程上送一个 1×1 的读回（`toImageSync` + `toByteData`），它等多久就是那一刻栅格线程上排着多少活
Future<Map<String, Object?>> s7FitPrepOccupancy() => scenario('s7_fit_prep_occupancy', () async {
  final cache = c.read(renderCacheProvider);
  cache.clearKind(CacheKind.coverage);
  await sleep(1500);
  final vpn = c.read(viewportRenderProvider.notifier);
  final pings = <(int, double)>[];
  var stop = false;
  Future<void> pinger() async {
    while (!stop) {
      final t = _now();
      final rec = ui.PictureRecorder();
      ui.Canvas(rec).drawRect(const Rect.fromLTWH(0, 0, 1, 1), Paint());
      final pic = rec.endRecording();
      final img = pic.toImageSync(1, 1);
      await img.toByteData();
      pings.add((t, (_now() - t) / 1000));
      img.dispose();
      pic.dispose();
      await sleep(4);
    }
  }

  final ping = pinger();
  await sleep(300);
  final armAt = monotonicNow();
  final t0 = _now();
  final arm = await _armTool(S7Tool.local);
  if (arm == null) {
    stop = true;
    await ping;
    return {'error': 'overlay not found'};
  }
  await waitFor(() => vpn.debugSelEvents.any((e) => e.$2 >= armAt && e.$1 == 'done'), timeoutMs: 30000);
  final tDone = _now();
  await sleep(400);
  stop = true;
  await ping;
  final t1 = _now();
  _disarmTool(arm.toolBefore);
  final mine = [for (final p in pings) if (p.$1 >= t0) p];
  final busy = mine.where((p) => p.$2 > 8).fold<double>(0, (a, p) => a + p.$2);
  var rasters = 0, strokes = 0, hostUs = 0;
  final sizes = <String>[];
  for (final e in _passes) {
    if (e.$2 < t0 || e.$2 > t1 || !e.$1.startsWith('strokes')) continue;
    final n = [for (final m in RegExp(r'\d+').allMatches(e.$1)) int.parse(m.group(0)!)];
    if (n.isEmpty || n[0] == 0) continue;
    rasters++;
    strokes += n[0];
    hostUs += e.$3 - e.$2;
    if (sizes.length < 12) sizes.add('${n[0]}s ${(e.$4 * e.$5 / 1e6).toStringAsFixed(1)}MP ${((e.$2 - t0) / 1000).round()}..${((e.$3 - t0) / 1000).round()}');
  }
  final ev = [for (final e in vpn.debugSelEvents) if (e.$2 >= armAt) '${e.$1}@${(e.$2 - armAt).inMilliseconds}'];
  return {
    'armToDoneMs': _r((tDone - t0) / 1000), 'selEvents': ev,
    'strokeRasters': rasters, 'strokesDrawn': strokes, 'rasterHostMs': _r(hostUs / 1000), 'rasterFirst': sizes,
    'pings': mine.length, 'pingMaxMs': mine.isEmpty ? null : _r(mine.map((p) => p.$2).reduce(math.max)),
    'pingOver16': mine.where((p) => p.$2 > 16).length, 'pingBusyMs': _r(busy),
    'pingTop': [for (final p in (List.of(mine)..sort((a, b) => b.$2.compareTo(a.$2))).take(8)) '${_r(p.$2)}@${((p.$1 - t0) / 1000).round()}'],
    ...frameStats(t0, t1),
  };
});

// ── 刚平移到没看过的区域就落笔 ──

/// 刚平移到没看过的区域就落笔（清晰的 tile 还没到齐）：落笔 → 第一帧**真实结果**上屏。只报，不作判据（你 2026-11-25
/// 定的：手机 N = 500、1:1，至少 8 次；p90 ≤ 100 ms 就照现在的做法，超过再定方案）。
///
/// 这时实时会话的目标里有还没有图的 tile，第一帧要把它们整块画出来（§3.5.33 规则 8）。每次跳到一块新的区域——四个角和
/// 四条边的中点，相邻两次的视口不相交（手机 1:1 时内容是视口的 3 倍多；窗口大的桌面上会有重叠，看 `missingAtDown`）——
/// 停两帧就落笔，画 0.4 秒。每一笔记：落笔 → 第一帧真实结果上屏、落笔时视口里缺几个 tile、落笔 → 这一屏变清晰
///
/// [tool]：`S7Tool.clone`（阶段 7c）——取样偏移已经定下来的仿制，行名 `s7_stroke_after_pan_clone_x8`
Future<Map<String, Object?>> s7StrokeAfterPan({S7Tool tool = S7Tool.local}) =>
    scenario('s7_stroke_after_pan_${tool == S7Tool.local ? '' : '${tool.name}_'}x8', () async {
  final (tc, vp) = _viewer()!;
  final s = _oneToOne();
  final arm = await _armTool(tool);
  if (arm == null) return {'error': 'overlay not found'};
  final paint = arm.paint, local = arm.local;
  final box = c.read(hiResDisplaySizeProvider)!;
  // 可以平移到的最远处（视口坐标）
  final mx = math.max(0.0, (box.width * s - vp.width) / 2), my = math.max(0.0, (box.height * s - vp.height) / 2);
  // 相邻两次离得远：角、对角、边的中点交替
  final spots = [
    Offset(mx, my), Offset(-mx, -my), Offset(mx, -my), Offset(-mx, my),
    Offset(0, my), Offset(0, -my), Offset(mx, 0), Offset(-mx, 0),
  ];
  const n = 48;
  final first = <double?>[], sharp = <int?>[], firstFeedback = <double?>[], traces = <int>[];
  final missing = <int>[], visible = <int>[];
  final completeAtDown = <bool>[];
  final events = <List<String>>[];
  final vpn = c.read(viewportRenderProvider.notifier);
  final liveFrames0 = vpn.debugLiveFrames, liveLate0 = vpn.debugLiveLateFrames;
  _installFrameHook();
  var maxFrame = 0.0;
  for (var k = 0; k < spots.length; k++) {
    final docBefore = c.read(documentProvider).doc;
    final before = _strokesOf(tool, docBefore, local);
    bool has(EditDocument d) => _strokesOf(tool, d, local) > before;
    tc.value = _zoomAbout(vp, s, pan: spots[k]);
    await frames(2);
    final area = _globalRectOf(paint).intersect(_viewerGlobalRect()!).deflate(40);
    Offset pos(int i) {
      final t = i / (n - 1);
      return Offset(area.left + area.width * (0.3 + 0.3 * t), area.center.dy + area.height * 0.05 * math.sin(2 * math.pi * t));
    }

    final localX = [for (var i = 0; i < n; i++) paint.globalToLocal(pos(i)).dx];
    final recs = <(int, double?)>[];
    final fb = <(int, double?)>[];
    _frameHook = (t) {
      recs.add((t, _hintMaxX(paint.painter, localX)));
      fb.add((t, _feedbackMaxX(paint.painter, localX)));
    };
    final trace0 = vpn.debugTraceFrames;
    final evFrom = monotonicNow();
    final atDown = tileState(c);
    final keysAtDown = atDown.tiles.keys.toSet();
    completeAtDown.add(atDown.complete);
    final synth = await _synthStroke(pos, n, pointer: 40 + k);
    await frames(2);
    _frameHook = null;
    await _whenShown(has, timeoutMs: 30000);
    await waitFor(_hiResReady, timeoutMs: 30000);
    final tSharp = _now();
    await sleep(1200); // FrameTiming 批量送达
    int? firstDone;
    for (final r in recs) {
      if (r.$2 == null) continue;
      firstDone = _rasterDoneOfFrameAt(r.$1);
      if (firstDone != null) break;
    }
    first.add(firstDone == null ? null : _r((firstDone - synth.down) / 1000));
    firstFeedback.add(_firstFrameMs(fb, synth.down));
    traces.add(vpn.debugTraceFrames - trace0);
    // 这一笔的事件（落笔、第一个点、第一帧笔迹……），相对落笔的毫秒（两个时钟按现在的差换算）
    final off = _now() - monotonicNow().inMicroseconds;
    events.add([
      for (final e in vpn.debugSelEvents) if (e.$2 >= evFrom)
        if (e.$2.inMicroseconds + off - synth.down < 400000) '${e.$1}@${((e.$2.inMicroseconds + off - synth.down) / 1000).toStringAsFixed(1)}',
    ]);
    sharp.add(((tSharp - synth.down) / 1000).round());
    final keysSharp = tileState(c).tiles.keys.toSet();
    visible.add(keysSharp.length);
    missing.add(keysSharp.difference(keysAtDown).length);
    final fs = frameStats(synth.down, synth.up);
    final mf = fs['maxFrame'];
    if (mf is num && mf > maxFrame) maxFrame = mf.toDouble();
  }
  _disarmTool(arm.toolBefore);
  final got = [for (final v in first) ?v];
  return {
    'strokes': spots.length, 'events': n,
    // 落笔 → 显示第一帧真实结果的那一帧画完，各笔
    'downToFirstFrameMs': first,
    // 7b 第四段：落笔 → 第一帧反馈（真实结果或者笔迹）；各笔出了几帧笔迹
    'downToFirstFeedbackMs': firstFeedback, 'traceFrames': traces, 'strokeEvents': events,
    'first_p50': _r(_pct(got, .5)), 'first_p90': _r(_pct(got, .9)),
    'first_max': got.isEmpty ? null : _r(got.reduce(math.max)),
    // 落笔时视口里还缺几个 tile / 这一屏一共几个；落笔时是不是已经清晰（应该都是 false）
    'missingAtDown': missing, 'visibleTiles': visible, 'completeAtDown': completeAtDown,
    'downToSharpMs': sharp,
    'maxFrameDuringStrokes': _r(maxFrame),
    'liveFrames': vpn.debugLiveFrames - liveFrames0, 'liveLateFrames': vpn.debugLiveLateFrames - liveLate0,
  };
});

// ── 8：连画 10 笔、按住撤销 ──

/// 连画 [count] 笔：每笔 0.3 s、间隔 150 ms，落点各不相同。每一笔：松手 → 包含它的画面上屏
///
/// [sample] 为 false：仿制的取样偏移已经定下来（对齐），不重新取样——每一笔落笔前会话都可以是备好的
///
/// [shift]：整组错开多少（全局逻辑像素）
Future<Map<String, Object?>> s7Multi(
  S7Tool tool, {
  int count = 10,
  String suffix = '',
  bool sample = true,
  Offset shift = Offset.zero,
}) =>
    scenario('s7_multi_${tool.name}_x$count$suffix${_profiling ? '_prof' : ''}', () async {
  final vpn0 = c.read(viewportRenderProvider.notifier);
  final armAt = monotonicNow();
  final arm = await _armTool(tool, localIndex: 1);
  if (arm == null) return {'error': 'overlay not found'};
  final paint = arm.paint, area = arm.area, local = arm.local;
  const n = 36;
  Offset pos(int k, int i) {
    final col = k % 5, row = k ~/ 5;
    final x0 = area.left + area.width * (0.08 + 0.17 * col), y0 = area.top + area.height * (0.25 + 0.3 * row);
    final t = i / (n - 1);
    return Offset(x0 + area.width * 0.12 * t, y0 + area.height * 0.10 * t) + shift;
  }

  if (sample && (tool == S7Tool.clone || tool == S7Tool.heal)) {
    _setSourceNear(paint, pos(0, 0));
    await frames(2);
  }
  int countOf(EditDocument? d) => _paintsLocal(tool) ? _localStrokes(d, local!) : _retouchCount(d);
  final base = countOf(c.read(documentProvider).doc);
  // 画面上完整显示的文档每换一次：时刻、里面有几笔
  final shownLog = <(int, int)>[];
  final sub = c.listen(viewportRenderProvider.select((s) => s.shownDoc), (_, d) => shownLog.add((_now(), countOf(d))));
  final recs = <(int, double?)>[];
  final allX = [
    for (var k = 0; k < count; k++) [for (var i = 0; i < n; i++) paint.globalToLocal(pos(k, i)).dx],
  ];
  var cur = 0;
  _installFrameHook();
  final fbRecs = <(int, double?)>[];
  // 晚一帧的实时帧（`debugLiveLateFrames` 在这一帧之前加了）：这一帧的时刻、第几笔
  var late0 = vpn0.debugLiveLateFrames;
  final lateAt = <(int, int)>[];
  _frameHook = (t) {
    recs.add((t, _hintMaxX(paint.painter, allX[cur])));
    fbRecs.add((t, _feedbackMaxX(paint.painter, allX[cur])));
    final l = vpn0.debugLiveLateFrames;
    if (l != late0) {
      late0 = l;
      lateAt.add((t, cur));
    }
  };
  // 画面上的蒙版提示是清晰的蒙版 tile（不是只按整图）、画面上是全部笔画的文档的时刻：停笔 → 清晰的蒙版 tile 上屏
  final sharpLog = <int>[];
  final subSharp = c.listen(viewportRenderProvider, (_, s) {
    if (_maskTilesShown(s) && !_maskWholeOf(vpn0) && countOf(s.shownDoc) >= base + count) sharpLog.add(_now());
  });
  final trace0 = vpn0.debugTraceFrames;
  final firstFeedback = <double?>[];
  final ups = <int>[];
  final hint = <double>[], next = <double>[];
  final firstHint = <double?>[];
  final vpn = c.read(viewportRenderProvider.notifier);
  final liveFrames0 = vpn.debugLiveFrames, liveLate0 = vpn.debugLiveLateFrames;
  final tip0 = vpn.debugTipBlockMs.length;
  final t0 = _now();
  final allAt = <List<int>>[];
  final readyAtDown = <bool>[];
  final realAtUp = <bool>[];
  final unpinnedAtDown = <int?>[];
  final downAt = <int>[];
  for (var k = 0; k < count; k++) {
    cur = k;
    readyAtDown.add(vpn.debugLiveReady);
    unpinnedAtDown.add(_unpinned()?.first);
    downAt.add((monotonicNow() - armAt).inMilliseconds);
    final lf0 = vpn.debugLiveFrames;
    final synth = await _synthStroke((i) => pos(k, i), n, pointer: 20 + k);
    // 松手那一刻画面上是不是真实结果（见 [_strokeOnce]）
    realAtUp.add(c.read(viewportRenderProvider).liveTraces.isEmpty && vpn.debugLiveFrames - lf0 > 0);
    ups.add(synth.up);
    allAt.add(synth.at);
    await sleep(150);
  }
  final tLastUp = ups.last;
  await waitFor(() => countOf(c.read(viewportRenderProvider).shownDoc) >= base + count, timeoutMs: 60000);
  final tAll = _now();
  await frames(2);
  _frameHook = null;
  sub.close();
  await sleep(1300);
  subSharp.close();
  final sharpAt = sharpLog.where((t) => t >= tLastUp).firstOrNull;
  // 晚一帧的那几帧：第几笔、离这一笔落笔多久、那一帧前 50 ms 到后 20 ms 视口的时间线和提交的 pass
  final offLate = _now() - monotonicNow().inMicroseconds;
  final lateFrames = [
    for (final (t, k) in lateAt)
      {
        'stroke': k + 1,
        'sinceDownMs': allAt[k].isEmpty ? null : ((t - allAt[k].first) / 1000).round(),
        'events': [
          for (final e in vpn.debugSelEvents)
            if (e.$2.inMicroseconds + offLate >= t - 50000 && e.$2.inMicroseconds + offLate <= t + 20000)
              '${e.$1}@${((e.$2.inMicroseconds + offLate - t) / 1000).toStringAsFixed(1)}',
        ],
        'passes': [
          for (final p in _passes)
            if (p.$2 >= t - 50000 && p.$2 <= t + 20000 && p.$1 != 'wait')
              '${p.$1}@${((p.$2 - t) / 1000).toStringAsFixed(1)}',
        ],
      },
  ];
  for (var k = 0; k < count; k++) {
    // 每一笔只看它自己那一段时间里的帧（下一笔落下之前）
    final until = k + 1 < count ? allAt[k + 1].first : tAll;
    final mine = [for (final r in recs) if (r.$1 >= allAt[k].first && r.$1 <= until) r];
    final lat = _hintLatency(allAt[k], allX[k], mine);
    final fbLat = _hintLatency(allAt[k], allX[k], [for (final r in fbRecs) if (r.$1 >= allAt[k].first && r.$1 <= until) r]);
    firstFeedback.add(fbLat.isEmpty ? null : _r(fbLat.first));
    hint.addAll(lat);
    // 这一笔的「落笔 → 第一帧示意」（精确口径：画出落点的那一帧栅格化完成）
    firstHint.add(lat.isEmpty ? null : _r(lat.first));
    next.addAll(_nextFrameLatency(allAt[k]));
  }
  final perStroke = <int?>[];
  for (var k = 0; k < count; k++) {
    final change = shownLog.where((e) => e.$1 >= ups[k] - 2000000 && e.$2 >= base + k + 1).map((e) => e.$1).firstOrNull;
    perStroke.add(change == null ? null : _onScreenMs(ups[k], math.max(change, ups[k])));
  }
  final fs = frameStats(t0, tAll);
  _disarmTool(arm.toolBefore);
  // 选中的局部调整的覆盖率备料（7b 第四段，你的第 3 条）：从选中到第一次做完多久；每次松手（实时那一档结束）之后
  // 停着的备料多久接着做
  // 按时间取，不按下标：列表满了会删掉前一半
  final ev = [for (final e in vpn.debugSelEvents) if (e.$2 >= armAt) e];
  int ms(Duration d) => (d - armAt).inMilliseconds;
  final doneAt = [for (final e in ev) if (e.$1 == 'done') ms(e.$2)];
  final upToLiveEnd = <int>[], liveEndToResume = <int?>[];
  for (var i = 0; i < ev.length; i++) {
    if (ev[i].$1 == 'up') {
      final end = ev.skip(i).where((e) => e.$1 == 'liveEnd').firstOrNull;
      if (end != null) upToLiveEnd.add((end.$2 - ev[i].$2).inMilliseconds);
    }
    if (ev[i].$1 == 'liveEnd') {
      final next = ev.skip(i + 1).where((e) => e.$1 != 'done').firstOrNull;
      liveEndToResume.add(next != null && next.$1 == 'resume' ? (next.$2 - ev[i].$2).inMilliseconds : null);
    }
  }
  final readyFrom = readyAtDown.indexOf(true);
  return {
    'tool': tool.name, 'strokes': count, 'committed': countOf(c.read(documentProvider).doc) - base,
    'downAtMs': downAt, 'selDoneMs': doneAt, 'selEvents': [for (final e in ev) '${e.$1}@${ms(e.$2)}'],
    'upToLiveEndMs': upToLiveEnd, 'liveEndToResumeMs': liveEndToResume,
    'readyAtDown': readyAtDown, 'readyFromStroke': readyFrom < 0 ? null : readyFrom + 1,
    'unpinnedAtDown': unpinnedAtDown,
    // 各笔松手那一刻画面上是不是真实结果：是的笔，下面的「松手 → 上屏」不表示画面变化（只报）；连画时「下一笔能
    // 备好」看的是 `readyAtDown`（下一笔 150 ms 后就落下）
    'realAtUp': realAtUp,
    'upToOnScreenMs': perStroke,
    'upToOnScreen_p50': _r(_pct([for (final v in perStroke) if (v != null) v.toDouble()], .5)),
    'upToOnScreen_max': perStroke.whereType<int>().fold<int>(0, math.max),
    'lastUpToAllOnScreenMs': _onScreenMs(tLastUp, shownLog.isEmpty ? 0 : shownLog.lastWhere((e) => e.$2 >= base + count, orElse: () => (0, 0)).$1),
    'hintLatency_p50': _r(_pct(hint, .5)), 'hintLatency_p90': _r(_pct(hint, .9)),
    // 每一笔的落笔 → 第一帧示意（精确口径）。第 1 笔是刚选中工具后的第一笔；**第 2 笔起是「连着画的笔」**：工具早就
    // 选好了、画面一直在出帧、两笔之间只隔 150 ms（空闲 500 ms 才开始的预加载撞不上），但上一笔的最终渲染还在进行。
    // 7a 量到的（N = 500）：Windows 3–21 ms；手机中位数 27–34 ms、个别 35–50 ms（上一笔的渲染占着 GPU）。
    // 不要用「选中后等一会儿再落笔」（"s7ArmWaitMs"）来量稳定下来的笔：等 1 秒正好撞上预加载（手机上第一帧 70–117 ms，
    // 落笔时一次 14.4 MP 的源图上传正在进行），等 6 秒是空闲之后的第一帧（手机 38–54 ms；合成的事件没有系统对真实触摸的加速，
    // 原因没有查）。见 docs/plan/07-stage7-plan.md 第 0 节「7a」
    // 字段名里的 steady 是加这个字段时的叫法，含义是上面说的「第 2 笔起」
    'strokeFirstHintFrameMs': firstHint,
    // 7b 第四段：每一笔的落笔 → 第一帧反馈（真实结果或者笔迹）；一共出了几帧笔迹
    'strokeFirstFeedbackMs': firstFeedback, 'traceFrames': vpn.debugTraceFrames - trace0,
    'steadyFirstHint_p50': _r(_pct([for (final v in firstHint.skip(1)) ?v], .5)),
    'steadyFirstHint_max': firstHint.skip(1).whereType<double>().fold<double>(0, math.max),
    'latency_p50': _r(_pct(next, .5)), 'latency_p90': _r(_pct(next, .9)),
    'liveFrames': vpn.debugLiveFrames - liveFrames0, 'liveLateFrames': vpn.debugLiveLateFrames - liveLate0,
    'lateFrames': lateFrames,
    // 最后一笔松手 → 清晰的蒙版 tile（全部笔画的文档）上屏；松手后 1.3 s 里没有的为 null（适应窗口没有 tile）
    'lastUpToSharpMaskMs': sharpAt == null ? null : _onScreenMs(tLastUp, sharpAt),
    'tipBlockMs': [for (final v in vpn.debugTipBlockMs.skip(tip0)) _r(v)],
    'build_p50': fs['build_p50'], 'build_p90': fs['build_p90'], 'raster_p50': fs['raster_p50'], 'raster_p90': fs['raster_p90'],
    'maxFrame': fs['maxFrame'], 'maxTotal': fs['maxTotal'], 'frames': fs['frames'],
    ...uiGapsBetween(t0, tAll),
    if (_profiling) 'cpu': await _cpuProfile(t0, tAll),
  };
});

// ── 恢复历史画面的画笔（`"s7Only"` 里点名 `restore`）──
//
// 刚设源后的第一笔（`s7_stroke_restore`、`_2`、`_3`）由工具自己放：历史里留一条曝光不同的，设成源、切到工具的页面，
// 没有选中就落笔（`placedBy: tool`）；没有这个工具的旧代码里照下面的办法（`placedBy: script`）。
//
// 别的各组脚本自己把它放进文档：一次编辑里在最后面加一个局部调整（一个空的画笔组件），效果是恢复历史画面时连同它引用的
// 快照一起写进去（合成的快照 a：当前文档、曝光 −0.5；每次都是新的快照、曝光各差 0.01，没有备过）。之后与局部画笔
// 是同一条路。对照是同样放法、效果换成曝光 +0.5 的参数局部调整。每一组量完回到放它之前的那一条历史。
// 各组整笔错开一点（`shift` / `base`）：画笔的覆盖率按内容记键，同样的一笔会命中别的组存下的那一份

/// `"s7RestoreFirst": true`：有对照紧挨着的各组里恢复历史画面先跑、对照后跑（默认对照先）
final bool _s7RestoreFirst = (_cfg['s7RestoreFirst'] as bool?) ?? false;

/// 下一次选局部画笔（[_armTool]）时先放一个参数局部调整、选中它（对照）
bool _placeParamsNext = false;

/// 工具栏上的「恢复历史画面」；旧代码里没有
final DevelopTool? _restoreTool = DevelopTool.values.where((t) => t.name == 'historyRestore').firstOrNull;

/// 下一次选恢复历史画面（[_armTool]）时由工具自己放，不由脚本放；没有这个工具时不起作用
bool _placeByToolNext = false;

/// 代表「工具用第一笔新建的那一个」：它的 id 到提交才有（[_madeByTool]）
const _byTool = NodeId('l_by_tool');

/// 现在放着的局部调整（[_byTool]：工具放的）和放它之前的历史下标、文档
({NodeId local, int index, EditDocument before})? _placed;
var _placedSnapshots = 0;

/// 为快照准备的时间（`installExecTrace` 的 `subRuns`）：第几个快照、是不是它第一次用、同步的微秒、全部的微秒、子执行
/// 状态个数、读没读快照的画面。「第一次用」：从放好到它的第一笔量完（第一笔撤掉、或者第二笔提交）
final _placedPrep = <(int, bool, int, int, int, bool)>[];
var _placedFirstUse = false;

/// 放一个新的局部调整（[tool] 是 `restore`：恢复历史画面和它的快照；否则是对照），返回它的 id。[strokes]：它的蒙版
/// 上已经有的笔画
NodeId _placeLocal(S7Tool tool, {List<Stroke> strokes = const []}) {
  _placeParamsNext = false;
  final st = c.read(documentProvider);
  final doc = st.doc!;
  final id = NodeId.generate(NodeId.local);
  final restore = tool == S7Tool.restore;
  final snapshotId = NodeId.generate(NodeId.snapshot);
  final local = LocalAdjustment(
    id: id,
    components: [BrushComponent(id: NodeId.generate(NodeId.component), strokes: strokes)],
    effect: restore ? HistoryRestoreEffect(snapshotId) : ParamsEffect(LocalParamValues(const {'exposure': 0.5})),
  );
  if (restore) {
    _placedSnapshots++;
    _placedFirstUse = true;
  }
  final snapshot = restore ? syntheticSnapshot(doc, SyntheticSnapshotKind.a, _placedSnapshots) : null;
  _placed = (local: id, index: st.index, before: doc);
  c.read(documentProvider.notifier).apply(
    (d) => (snapshot == null ? d : d.withSnapshot(snapshotId, snapshot)).addLocal(local),
  );
  return id;
}

/// 工具新建的那一个（放它之前的文档里没有的第一个）；还没有提交时是 null
NodeId? _madeByTool(EditDocument? d) {
  final before = _placed?.before;
  if (d == null || before == null) return null;
  for (final l in d.locals) {
    if (before.localById(l.id) == null) return l.id;
  }
  return null;
}

/// 历史里留一条曝光 −0.5 的（每次再差 0.01）、当前文档改回来，把那一条设成源。两次编辑在同一段同步代码里，画面不重算
NodeId _sourceForTool() {
  _placeByToolNext = false;
  final st = c.read(documentProvider);
  final doc = st.doc!;
  _placedSnapshots++;
  _placedFirstUse = true;
  final develop = syntheticSnapshot(doc, SyntheticSnapshotKind.a, _placedSnapshots).develop;
  _placed = (local: _byTool, index: st.index, before: doc);
  final docs = c.read(documentProvider.notifier);
  docs.apply((d) => d.copyWith(develop: develop));
  final at = c.read(documentProvider).index;
  docs.apply((d) => d.copyWith(develop: doc.develop));
  c.read(historyPanelProvider.notifier).selectBrushSource(at);
  return _byTool;
}

/// 回到放它之前的那一条历史，等画面换回来；工具放的那一种连源也清掉。返回文档是不是原来的那一个对象
Future<bool> _unplace() async {
  final p = _placed;
  if (p == null) return false;
  _placed = null;
  final docs = c.read(documentProvider.notifier);
  if (c.read(documentProvider).index != p.index) docs.jumpTo(p.index);
  if (p.local == _byTool) c.read(historyPanelProvider.notifier).clearBrushSource();
  await _whenShown((d) => d.locals.every((l) => p.before.localById(l.id) != null), timeoutMs: 30000);
  if (tileState(c).tiles.isNotEmpty) await waitFor(_hiResReady, timeoutMs: 30000);
  await sleep(1500);
  return identical(c.read(documentProvider).doc, p.before);
}

Map<String, Object?> _prepStats(Iterable<(int, bool, int, int, int, bool)> rows) {
  final sync = [for (final r in rows) r.$3 / 1000], total = [for (final r in rows) r.$4 / 1000];
  return {
    'requests': sync.length,
    'used': rows.where((r) => r.$6).length,
    if (sync.isNotEmpty) ...{
      'syncMs_p50': _r3(_pct(sync, .5)), 'syncMs_p90': _r3(_pct(sync, .9)), 'syncMs_max': _r3(sync.reduce(math.max)),
      'totalMs_p90': _r3(_pct(total, .9)),
    },
  };
}

double? _r3(double? v) => v == null ? null : (v * 1000).round() / 1000;

/// 一个视图里的各组：装上钩子、跑 [body]、取下、出一行为快照准备用了多久的汇总
Future<void> _restoreGroup(String label, String view, Future<void> Function() body) async {
  _placedPrep.clear();
  final traced = installExecTrace(
    subRuns: (sync, total, subs, used) =>
        _placedPrep.add((_placedSnapshots, _placedFirstUse, sync, total, subs, used)),
  );
  var strokes = 0;
  final sub = c.listen(documentProvider, (_, s) {
    final p = _placed;
    final n = p == null ? -1 : _localStrokes(s.doc, p.local);
    if (n >= 2 || (n >= 0 && n < strokes)) _placedFirstUse = false;
    strokes = math.max(0, n);
  });
  try {
    await body();
  } finally {
    sub.close();
    installExecTrace();
  }
  out({
    'n': label, 'event': 'restoreSubRuns', 'view': view, 'traced': traced,
    'firstUse': _prepStats(_placedPrep.where((r) => r.$2)),
    'subs0': _prepStats(_placedPrep.where((r) => !r.$2 && r.$5 == 0)),
    'subsN': _prepStats(_placedPrep.where((r) => !r.$2 && r.$5 > 0)),
    'raw': [for (final r in _placedPrep) [r.$1, r.$2 ? 1 : 0, r.$3, r.$4, r.$5, r.$6 ? 1 : 0]],
  });
}

typedef _RunRow = Future<void> Function(Future<Map<String, Object?>> Function() s);

/// 备好的笔：对照（`s7_stroke_local_ready_new`）和恢复历史画面（`s7_stroke_restore_ready`）紧挨着
Future<void> _restoreReadyPair(String fit, _RunRow run) async {
  for (final restore in [_s7RestoreFirst, !_s7RestoreFirst]) {
    await run(() async {
      _placeParamsNext = !restore;
      final row = await s7ReadyStrokes(
        suffix: restore ? '_ready$fit' : '_ready_new$fit',
        tool: restore ? S7Tool.restore : S7Tool.local,
        base: restore ? const Offset(0, 1) : const Offset(1, 0),
      );
      return {...row, 'docBack': await _unplace()};
    });
  }
}

/// 1:1：刚设源（或刚放好、选中）4 帧后的第一笔 3 次；备好的笔（对照、恢复历史画面）；连画 10 笔；恢复历史画面的蒙版盖住备好的笔
/// 要走的那一片时原来的局部画笔备好的笔（`s7_stroke_local_ready_over`）
Future<void> _restore1to1(String label, _RunRow run) => _restoreGroup(label, '1to1', () async {
  for (var k = 1; k <= 3; k++) {
    await run(() async {
      _placeByToolNext = true;
      final row = await s7Stroke(S7Tool.restore,
          seconds: 2, span: 0.7, suffix: k == 1 ? '' : '_$k', shift: Offset(0, -1.0 * k));
      _placeByToolNext = false;
      final by = _placed?.local == _byTool ? 'tool' : 'script';
      return {...row, 'placedBy': by, 'docBack': await _unplace()};
    });
  }
  await _restoreReadyPair('', run);
  await run(() async {
    final row = await s7Multi(S7Tool.restore, shift: const Offset(0, 1));
    return {...row, 'docBack': await _unplace()};
  });
  await run(() async {
    final (:points, :radius, :error) = await _readyPathCover();
    if (error != null) return {'scenario': 's7_stroke_local_ready_over', 'error': error};
    final id = _placeLocal(S7Tool.restore, strokes: [
      Stroke(id: NodeId.generate(NodeId.stroke), radius: radius, points: StrokePoints.fromVecs(points)),
    ]);
    await _whenShown((d) => d.localById(id) != null, timeoutMs: 60000);
    await waitFor(_hiResReady, timeoutMs: 60000);
    await sleep(2000);
    _placedFirstUse = false;
    final row = await s7ReadyStrokes(suffix: '_ready_over', base: const Offset(1, 1));
    return {...row, 'overRadiusC': _r(radius), 'docBack': await _unplace()};
  });
});

/// 适应窗口：备好的笔、连画 10 笔，各有对照（`s7_multi_local_x10_new_fit`）紧挨着
Future<void> _restoreFit(String label, _RunRow run) => _restoreGroup(label, 'fit', () async {
  await _restoreReadyPair('_fit', run);
  for (final restore in [_s7RestoreFirst, !_s7RestoreFirst]) {
    await run(() async {
      _placeParamsNext = !restore;
      final row = restore
          ? await s7Multi(S7Tool.restore, suffix: '_fit', shift: const Offset(0, 1))
          : await s7Multi(S7Tool.local, suffix: '_new_fit', shift: const Offset(1, 0));
      return {...row, 'docBack': await _unplace()};
    });
  }
});

/// 按住撤销：每 33 ms 撤销一次、共 [count] 次（不等画面），再同样重做。每一步：这一步的文档（或更后面的）多久上屏
Future<Map<String, Object?>> s7HoldUndo({int count = 10}) => scenario('s7_hold_undo_x$count${_profiling ? '_prof' : ''}', () async {
  final docs = c.read(documentProvider.notifier);
  Future<Map<String, Object?>> run(void Function() step, String name) async {
    final shownLog = <(int, EditDocument?)>[];
    final sub = c.listen(viewportRenderProvider.select((s) => s.shownDoc), (_, d) => shownLog.add((_now(), d)));
    final at = <int>[];
    final target = <EditDocument?>[];
    final syncMs = <double>[];
    final t0 = _now();
    for (var i = 0; i < count; i++) {
      final a = _now();
      step();
      syncMs.add((_now() - a) / 1000);
      at.add(a);
      target.add(c.read(documentProvider).doc);
      await sleep(33);
    }
    final last = target.last;
    await waitFor(() => identical(c.read(viewportRenderProvider).shownDoc, last), timeoutMs: 30000);
    final tEnd = _now();
    await frames(2);
    sub.close();
    await sleep(1300);
    // 第 i 步：画面换成它的文档、或者更后面某一步的文档的时刻
    final per = <int?>[];
    for (var i = 0; i < count; i++) {
      int? change;
      for (final (t, d) in shownLog) {
        if (t < at[i]) continue;
        if (target.sublist(i).any((x) => identical(x, d))) {
          change = t;
          break;
        }
      }
      per.add(change == null ? null : _onScreenMs(at[i], change));
    }
    final fs = frameStats(t0, tEnd);
    return {
      '${name}ToOnScreenMs': per,
      '${name}ToOnScreen_p50': _r(_pct([for (final v in per) if (v != null) v.toDouble()], .5)),
      '${name}ToOnScreen_max': per.whereType<int>().fold<int>(0, math.max),
      '${name}Sync_p50': _r(_pct(syncMs, .5)), '${name}Sync_max': _r(syncMs.reduce(math.max)),
      '${name}ScreenUpdates': shownLog.length,
      '${name}MaxFrame': fs['maxFrame'], '${name}MaxTotal': fs['maxTotal'],
      '${name}Build_p90': fs['build_p90'], '${name}Raster_p90': fs['raster_p90'],
      '${name}UiGaps': uiGapsBetween(t0, tEnd),
      if (_profiling) '${name}Cpu': await _cpuProfile(t0, tEnd),
    };
  }

  final canUndo = c.read(documentProvider).index;
  if (canUndo < count) return {'error': 'history too short: $canUndo'};
  final u = await run(docs.undo, 'undo');
  await sleep(500);
  final r = await run(docs.redo, 'redo');
  return {...u, ...r, 'hiResComplete': tileState(c).complete, 'hiResTiles': tileState(c).tiles.length};
});

// ── 6：视口事件（连续平移 2 s）时界面线程在做什么 ──

Future<Map<String, Object?>> s7PanProfile() => scenario('s7_pan_2s_profile', () async {
  final (tc, vp) = _viewer()!;
  final s = _oneToOne();
  final t0 = _now();
  final sw = Stopwatch()..start();
  var events = 0;
  while (sw.elapsedMilliseconds < 2000) {
    final t = sw.elapsedMilliseconds / 1000;
    tc.value = _zoomAbout(vp, s, pan: Offset(math.sin(math.pi * t) * vp.width * 0.5, 0));
    events++;
    await SchedulerBinding.instance.endOfFrame;
    SchedulerBinding.instance.scheduleFrame();
  }
  final t1 = _now();
  tc.value = _zoomAbout(vp, s);
  await waitFor(_hiResReady, timeoutMs: 30000);
  return {'viewEvents': events, ...uiGapsBetween(t0, t1), 'cpu': await _cpuProfile(t0, t1)};
});

// ── 6：CPU 采样（VM service；脚本连自己） ──

VmService? _vm;
String? _vmIsolate;
String? _vmError;

Future<bool> _profilerReady() async {
  if (_vm != null) return true;
  if (_vmError != null) return false;
  try {
    var info = await Service.getInfo();
    if (info.serverWebSocketUri == null) info = await Service.controlWebServer(enable: true);
    final uri = info.serverWebSocketUri;
    if (uri == null) {
      _vmError = 'no VM service';
      return false;
    }
    final vm = await vmServiceConnectUri(uri.toString());
    final isolates = (await vm.getVM()).isolates ?? const [];
    if (isolates.isEmpty) {
      _vmError = 'no isolate';
      return false;
    }
    _vmIsolate = isolates.firstWhere((i) => i.name == 'main', orElse: () => isolates.first).id;
    _vm = vm;
    return true;
  } catch (e) {
    _vmError = '$e';
    return false;
  }
}

/// 采样只在专门的那几遍里开着（[runS7] 的 `prep`）：开着的时候每毫秒打断一次界面线程，别的场景的数字不带着它
bool _profiling = false;

Future<void> _setProfiler(bool on) async {
  if (!await _profilerReady()) return;
  try {
    await _vm!.setFlag('profiler', on ? 'true' : 'false');
    _profiling = on;
  } catch (e) {
    _vmError = '$e';
    _profiling = false;
  }
}

/// [t0, t1] 里主 isolate（界面线程）的 CPU 采样：一共忙了多久、e4pix 自己的函数按「含调用的时间」排的前几名、
/// 所有函数按「自身时间」排的前几名
Future<Map<String, Object?>> _cpuProfile(int t0, int t1) async {
  if (!_profiling) return {'off': true, if (_vmError != null) 'error': _vmError};
  try {
    final s = await _vm!.getCpuSamples(_vmIsolate!, t0, t1 - t0);
    final fns = s.functions ?? const <ProfileFunction>[];
    final incl = List<int>.filled(fns.length, 0), self = List<int>.filled(fns.length, 0);
    var total = 0;
    for (final smp in s.samples ?? const <CpuSample>[]) {
      final st = smp.stack ?? const <int>[];
      if (st.isEmpty) continue;
      total++;
      self[st.first]++;
      final seen = <int>{};
      for (final i in st) {
        if (seen.add(i)) incl[i]++;
      }
    }
    String nameOf(int i) {
      final f = fns[i].function;
      if (f is FuncRef) {
        final o = f.owner;
        return o is ClassRef ? '${o.name}.${f.name}' : '${f.name}';
      }
      if (f is NativeFunction) return '[native] ${f.name}';
      return '$f';
    }

    // 函数属于哪个库：沿 owner 往上找（闭包的 owner 是外层函数）。AOT 里 resolvedUrl 是空的
    String libOf(int i) {
      Object? o = fns[i].function;
      for (var d = 0; d < 8 && o is FuncRef; d++) {
        o = o.owner;
      }
      if (o is ClassRef) return o.library?.uri ?? '';
      if (o is LibraryRef) return o.uri ?? '';
      return fns[i].resolvedUrl ?? '';
    }

    final period = s.samplePeriod ?? 1000;
    double ms(int n) => _r(n * period / 1000);
    final all = [for (var i = 0; i < fns.length; i++) i];
    final ours = all.where((i) => incl[i] > 0 && libOf(i).startsWith('package:e4pix/')).toList()
      ..sort((a, b) => incl[b].compareTo(incl[a]));
    // 性能脚本自己（定时器、合成事件）占的时间：从「忙」里单列出来
    var harness = 0;
    for (var i = 0; i < fns.length; i++) {
      final n = nameOf(i);
      if (n.startsWith('_EventHandler.') || n.startsWith('_Timer.') || n == '_getTraceClock') harness += self[i];
    }
    final bySelf = all.where((i) => self[i] > 0).toList()..sort((a, b) => self[b].compareTo(self[a]));
    return {
      'windowMs': ((t1 - t0) / 1000).round(),
      'samples': total,
      'periodUs': period,
      'busyMs': ms(total),
      'harnessTimersMs': ms(harness),
      // 名字 含调用 / 自身（毫秒）
      'e4pixInclusive': [
        for (final i in ours.take(45)) '${libOf(i).split('/').last.replaceAll('.dart', '')}:${nameOf(i)} ${ms(incl[i])} / ${ms(self[i])}',
      ],
      'topSelf': [for (final i in bySelf.take(18)) '${nameOf(i)} ${ms(self[i])}'],
    };
  } catch (e) {
    return {'error': '$e'};
  }
}

// ── 7：拖滑块时粗一层的第一步 ──

/// 在 1:1 下：[prepare] 做完、可见区域一清晰就开始拖曝光 1 s。量第一次画面更新要多久、拖动中更新了几次
Future<Map<String, Object?>> _dragAfter(String what, Future<void> Function() prepare, {int idleMs = 0}) async {
  final docs = c.read(documentProvider.notifier);
  await prepare();
  await waitFor(_hiResReady, timeoutMs: 30000);
  if (idleMs > 0) await sleep(idleMs);
  final before = viewportPerf(c);
  var updates = 0;
  int? first;
  final levels = <int>{};
  var lastTiles = tileState(c).tiles;
  final tDrag = _now();
  final close = listenTiles(c, (tiles) {
    if (tiles.isNotEmpty && !identical(tiles, lastTiles)) {
      updates++;
      first ??= _now();
      levels.addAll(tileState(c).levels);
    }
    lastTiles = tiles;
  });
  c.read(isUserDraggingSliderProvider.notifier).set(true);
  final dev = c.read(documentProvider).doc!.develop;
  final sw = Stopwatch()..start();
  while (sw.elapsedMilliseconds < 1000) {
    final t = sw.elapsedMilliseconds / 1000;
    docs.edit((d) => d.copyWith(develop: dev.copyWith(exposure: dev.exposure + 0.5 * math.sin(2 * math.pi * t))));
    await SchedulerBinding.instance.endOfFrame;
    SchedulerBinding.instance.scheduleFrame();
  }
  final tEnd = _now();
  docs.edit((d) => d.copyWith(develop: dev));
  c.read(isUserDraggingSliderProvider.notifier).set(false);
  close();
  final firstTime = first;
  await waitFor(_hiResReady, timeoutMs: 30000);
  await sleep(1300);
  final fs = frameStats(tDrag, tEnd);
  return {
    'case': what,
    'firstUpdateMs': _msFrom(tDrag, firstTime),
    'firstUpdateOnScreenMs': firstTime == null ? null : _onScreenMs(tDrag, firstTime),
    'updatesIn1s': updates,
    'levels': levels.toList()..sort(),
    'maxFrame': fs['maxFrame'], 'maxTotal': fs['maxTotal'],
    'coarsePrewarmBefore': before['coarsePrewarm'],
    'work': workBetween(tDrag, tEnd),
  };
}

Future<Map<String, Object?>> s7CoarseFirstStep() => scenario('s7_coarse_first_step', () async {
  final (tc, vp) = _viewer()!;
  final s = _oneToOne();
  final docs = c.read(documentProvider.notifier);
  final box = c.read(hiResDisplaySizeProvider)!;
  final maxX = math.max(0.0, (box.width * s - vp.width) / 2);
  final step = math.min(vp.width * 0.9, maxX / 2);
  final cases = <Map<String, Object?>>[];
  // 空闲 3 s 之后（备好了的对照）
  cases.add(await _dragAfter('idle3s', () async {}, idleMs: 3000));
  await sleep(300);
  // 刚平移到新区域、一清晰就拖
  cases.add(await _dragAfter('afterPanNew', () async {
    tc.value = _zoomAbout(vp, s, pan: Offset(-step, 0));
    await sleep(50);
  }));
  await sleep(300);
  // 刚平移回看过的地方就拖
  cases.add(await _dragAfter('afterPanBack', () async {
    tc.value = _zoomAbout(vp, s);
    await sleep(50);
  }));
  await sleep(300);
  // 刚提交一次修改（改一下对比度）、一清晰就拖
  cases.add(await _dragAfter('afterEdit', () async {
    docs.apply((d) => d.copyWith(develop: d.develop.copyWith(contrast: d.develop.contrast + 7)));
    await sleep(50);
  }));
  await sleep(300);
  // 停 500 ms（预加载刚要开始）就拖
  cases.add(await _dragAfter('idle500ms', () async {}, idleMs: 500));
  return {'cases': cases, 'dragCoarse': ViewportRenderNotifier.dragCoarserTiles};
});

// ── 蒙版提示的截屏（7d 的新旧对比图，`"s7Only": "maskshot"`）──

/// 画笔工具指着第一个带画笔的局部调整、蒙版提示开着，等画面和蒙版提示都安静下来，把预览区截一张屏存成
/// `S8_WORK/maskshot_<name>.png`（两边用同一份脚本：基线上蒙版提示是 overlay 画的，新的是视口画的）
Future<Map<String, Object?>> s7MaskShot(String name) => scenario('s7_maskshot_$name', () async {
  final arm = await _armTool(S7Tool.local);
  if (arm == null) return {'error': 'no brush local'};
  final maskBefore = c.read(maskOverlayVisibleProvider);
  c.read(maskOverlayVisibleProvider.notifier).set(true);
  await waitFor(() => _maskParts(_overlayPaint(retouch: false)) != null, timeoutMs: 20000);
  await waitFor(_hiResReady, timeoutMs: 60000);
  // 整图的蒙版提示被 tile 盖住时推迟 500 ms 才画；再等它和别的收尾
  await sleep(2500);
  final rect = _viewerGlobalRect();
  final shot = rect == null ? null : await _grab(rect);
  String? file;
  if (shot != null) {
    final png = img.encodePng(img.Image.fromBytes(width: shot.w, height: shot.h, bytes: shot.px.buffer, numChannels: 4));
    file = '$_work/maskshot_$name.png';
    File(file).writeAsBytesSync(png);
  }
  c.read(maskOverlayVisibleProvider.notifier).set(maskBefore);
  _disarmTool(arm.toolBefore);
  await sleep(500);
  return {'shot': file, 'w': shot?.w, 'h': shot?.h, 'maskParts': _maskParts(arm.paint)?.length};
});

// ── 5：拖渐变手柄 ──

/// 加一个横向的线性渐变（曝光 +1），拖着它的中段横向平移 1.5 s。每帧记：手柄画在哪里（painter 手里的文档）、
/// 蒙版提示的图是哪一张；拖完把每张蒙版图中间那一行读回来，找 50% 的位置。指针匀速，所以位置差 ÷ 速度 = 落后的时间
Future<Map<String, Object?>> s7Gradient(String name) => scenario('s7_gradient_drag_$name', () async {
  final docs = c.read(documentProvider.notifier);
  final toolBefore = c.read(developToolProvider);
  final vr = _viewerGlobalRect()!;
  // 先借一个已有的局部调整把 overlay 显示出来，拿到显示坐标
  final any = _brushLocal(0);
  if (any == null) return {'error': 'no local'};
  c.read(developToolProvider.notifier).set(DevelopTool.local);
  c.read(selectedLocalIdProvider.notifier).set(any);
  await frames(4);
  var paint = _overlayPaint(retouch: false);
  if (paint == null) {
    _disarmTool(toolBefore);
    return {'error': 'overlay not found'};
  }
  final area = _globalRectOf(paint).intersect(vr).deflate(40);
  final y = area.center.dy;
  // 两个端点离中点要比手柄的命中半径（overlay 本地坐标 14 px，不随缩放变）远，不然按在中点上命中的是端点
  final zoomNow = _globalRectOf(paint).width / paint.size.width;
  final half = math.max(area.width * 0.10, 22 * zoomNow);
  final mid0 = area.left + area.width * 0.36;
  final g0 = Offset(mid0 - half, y), g1 = Offset(mid0 + half, y);
  final cs = _globalToCanon(paint, g0), ce = _globalToCanon(paint, g1);
  if (cs == null || ce == null) {
    _disarmTool(toolBefore);
    return {'error': 'no preimage'};
  }
  final id = NodeId.generate(NodeId.local), comp = NodeId.generate(NodeId.component);
  docs.apply((d) => d.addLocal(LocalAdjustment(
    id: id,
    components: [LinearGradientComponent(id: comp, start: cs, end: ce)],
    effect: ParamsEffect(LocalParamValues(const {'exposure': 1.0})),
  )));
  final maskBefore = c.read(maskOverlayVisibleProvider);
  c.read(maskOverlayVisibleProvider.notifier).set(true);
  c.read(selectedLocalIdProvider.notifier).set(id);
  await frames(4);
  await waitFor(() => _maskParts(_overlayPaint(retouch: false)) != null, timeoutMs: 20000);
  await _whenShown((d) => d.localById(id) != null, timeoutMs: 30000);
  await sleep(600);
  paint = _overlayPaint(retouch: false)!;
  final box = paint;
  final w = box.size.width;
  // 输出归一化的 x：显示坐标 ÷ 显示宽度
  double uOf(Offset global) => box.globalToLocal(global).dx / w;
  final rowV = box.globalToLocal(g0).dy / box.size.height;

  const n = 180; // 1.5 s
  final from = Offset((g0.dx + g1.dx) / 2, y);
  final travel = area.width * 0.28;
  Offset pos(int i) => Offset(from.dx + travel * i / (n - 1), y);
  final u0 = uOf(pos(0)), u1 = uOf(pos(n - 1));

  // 每帧：时刻、手柄中点的 u、蒙版图的序号
  final frameLog = <(int, double?, int)>[];
  // 7d 开头的 c：蒙版图换了的时刻（帧回调）、它的尺寸（整图的蒙版提示：认它的 pass）；tile 换了的时刻
  (int, int)? maskSize;
  final maskTimes = <int>[], tileTimes = <int>[];
  final strips = <ui.Image>[];
  List<ui.Image>? lastViz;
  _installFrameHook();
  _frameHook = (t) {
    final p = paint!.painter;
    if (p is! LocalMaskOverlayPainter) return;
    double? uHandle;
    final l = p.locals.where((l) => l.id == id).firstOrNull;
    final g = l?.components.whereType<LinearGradientComponent>().firstOrNull;
    if (g != null) {
      final a = p.chain.toOutput(g.start), b = p.chain.toOutput(g.end);
      if (a != null && b != null) uHandle = (a.x + b.x) / 2 / p.view.outputSize.width;
    }
    final parts = _maskParts(paint);
    final viz = parts == null ? null : [for (final q in parts) q.$1];
    if (parts != null && !_sameImages(viz!, lastViz)) {
      lastViz = viz;
      final whole = parts.length == 1 && parts.single.$2 == _unitRect;
      if (whole) maskSize ??= (parts.single.$1.width, parts.single.$1.height);
      maskTimes.add(t);
      // 中间那一行留着（整图一张时缩成 512×1，与 7d 之前相同；有 tile 时 2048×1：1:1 时一个 tile 只占输出宽度的一小段），
      // 拖完再读回。粗的先画、细的盖在上面，与画面上一样
      final sw = whole ? 512.0 : 2048.0;
      final rec = ui.PictureRecorder();
      final canvas = Canvas(rec);
      for (final (img, r) in parts) {
        if (rowV < r.top || rowV >= r.bottom) continue;
        final row = ((rowV - r.top) / r.height * img.height).clamp(0.0, img.height - 1.0).floorToDouble();
        canvas.drawImageRect(
          img,
          Rect.fromLTWH(0, row, img.width.toDouble(), 1),
          Rect.fromLTWH(r.left * sw, 0, r.width * sw, 1),
          // 换掉下面的（与画面一样每个像素只由一张图定）：混合的话 tile 透明度不到 1 的地方会透出下面那张（被盖住的
          // 整图没有跟着更新），50% 的位置一直在拖动之前那里
          Paint()
            ..filterQuality = FilterQuality.low
            ..blendMode = BlendMode.src,
        );
      }
      final pic = rec.endRecording();
      strips.add(pic.toImageSync(sw.round(), 1));
      pic.dispose();
    }
    frameLog.add((t, uHandle, strips.length - 1));
  };
  var hiUpdates = 0;
  final closeTiles = listenTiles(c, (_) {
    hiUpdates++;
    tileTimes.add(_now());
  });
  final gPrev = _gen;
  // `"s7DragShot": true`（7d 第二个会话）：拖到一半截一张预览区的屏、松手之后再截一张（拖动中蒙版提示是整图、松手后变清晰的
  // 对比图）。拖动中的那一张在帧回调里排上（不等它），文件名 maskshot_drag_<缩放>_mid / _after
  final dragShot = _cfg['s7DragShot'] == true;
  Future<({Uint8List px, int w, int h})?>? midShot;
  final shotRect = _viewerGlobalRect();
  final hook = _frameHook;
  final t0 = _now();
  if (dragShot && shotRect != null) {
    _frameHook = (t) {
      hook?.call(t);
      if (midShot == null && t - t0 > 900000) midShot = _grab(shotRect);
    };
  }
  final synth = await _synthStroke(pos, n, pointer: 9);
  final previews = _gen - gPrev;
  await frames(3);
  _frameHook = null;
  closeTiles();
  await sleep(1300);
  if (dragShot && shotRect != null) {
    void save(({Uint8List px, int w, int h})? shot, String tag) {
      if (shot == null) return;
      final png = img.encodePng(img.Image.fromBytes(width: shot.w, height: shot.h, bytes: shot.px.buffer, numChannels: 4));
      File('$_work/maskshot_drag_${name}_$tag.png').writeAsBytesSync(png);
    }

    save(await midShot, 'mid');
    save(await _grab(shotRect), 'after');
  }

  // 每张蒙版图的 50% 位置
  final uMask = <double?>[];
  for (final s in strips) {
    final bd = await s.toByteData(format: ui.ImageByteFormat.rawRgba);
    s.dispose();
    if (bd == null) {
      uMask.add(null);
      continue;
    }
    final sw = bd.lengthInBytes ~/ 4;
    double a(int i) => bd.getUint8(i * 4 + 3) / 255;
    double? cross;
    final rising = a(sw - 1) > a(0);
    for (var i = 1; i < sw; i++) {
      final lo = a(i - 1), hi = a(i);
      if ((lo - 0.5) * (hi - 0.5) <= 0 && lo != hi) {
        cross = (i - 1 + (0.5 - lo) / (hi - lo) + 0.5) / sw;
        if (rising) break;
      }
    }
    uMask.add(cross);
  }

  // 指针匀速：位置 u 是在什么时刻经过的
  final tStart = synth.at[1], tEnd = synth.at.last;
  double timeAt(double u) => tStart + (u - u0) / (u1 - u0) * (tEnd - tStart);
  final handleLag = <double>[], maskLag = <double>[], behind = <double>[];
  for (final (t, uH, strip) in frameLog) {
    if (t < tStart || t > synth.up) continue;
    final shown = _rasterDoneOfFrameAt(t);
    if (shown == null) continue;
    double? hl, ml;
    if (uH != null && uH > u0 + 1e-4) hl = (shown - timeAt(uH)) / 1000;
    final uM = strip >= 0 ? uMask[strip] : null;
    if (uM != null && uM > u0 + 1e-3) ml = (shown - timeAt(uM)) / 1000;
    if (hl != null) handleLag.add(hl);
    if (ml != null) maskLag.add(ml);
    if (hl != null && ml != null) behind.add(ml - hl);
  }
  final fs = frameStats(synth.down, synth.up);
  // 7d 第二个会话：拖动中每一批（蒙版 tile、效果 tile 各一段）和整图的蒙版提示的时间线
  final vp = _vpBatches(synth.down, synth.up + 300000);
  final probe = _cfg['s7MaskProbe'] == true ? await _wholeMaskProbe(id, comp) : null;
  // 复原：删掉这个局部调整
  docs.apply((d) => d.removeLocal(id));
  _disarmTool(toolBefore);
  c.read(maskOverlayVisibleProvider.notifier).set(maskBefore);
  await sleep(300);
  return {
    'zoom': name, 'events': n, 'gradientHalfLocalPx': _r(half / zoomNow), 'maskImages': strips.length, 'maskUpdatesPerSec': _r(strips.length / 1.5),
    'pointerToHandle_p50': _r(_pct(handleLag, .5)), 'pointerToHandle_p90': _r(_pct(handleLag, .9)),
    'pointerToMask_p50': _r(_pct(maskLag, .5)), 'pointerToMask_p90': _r(_pct(maskLag, .9)),
    'maskBehindHandle_p50': _r(_pct(behind, .5)), 'maskBehindHandle_p90': _r(_pct(behind, .9)),
    'maskBehindHandle_max': behind.isEmpty ? null : _r(behind.reduce(math.max)), 'samples': behind.length,
    'tileUpdates': hiUpdates, 'previewRenders': previews,
    ..._dragTimeline(synth.down, synth.up, maskSize, maskTimes, tileTimes),
    'build_p90': fs['build_p90'], 'raster_p90': fs['raster_p90'], 'maxFrame': fs['maxFrame'], 'maxTotal': fs['maxTotal'],
    'frames': fs['frames'],
    'vp': vp,
    'wholeMaskProbe': ?probe,
  };
});

// ── 5b：拖范围的滑块 ──

/// 加一个只有范围组件的局部调整（曝光 +1），蒙版提示开着，把它的一个数匀速拖 2 s（和面板一样取到 0.01）。[kind]：`lum` =
/// 明亮度范围的上端（0.30 → 0.90），`color1` / `color4` = 颜色范围的「范围」（0.20 → 0.80），颜色是在看得见的那一块里
/// 取的 1 个 / 4 个。
///
/// 蒙版提示画到哪个数了是从图上认的：拖完之后（还算在拖）把这个数停在 13 个位置，各等蒙版提示不再变，记看得见的那一块
/// 蒙版的平均值；拖动中每一帧画面上蒙版的平均值对回去，就是它画的是哪个数，再查这个数是什么时刻写进文档的。平均值
/// 几乎不随这个数变的那几段对不回去，不计（`samples` 是计进去的帧数）
Future<Map<String, Object?>> s7Range(String name, String kind) => scenario('s7_range_drag_${kind}_$name', () async {
  const seconds = 2.0, steps = 12;
  final v0 = kind == 'lum' ? 0.30 : 0.20, v1 = v0 + 0.60;
  final docs = c.read(documentProvider.notifier);
  final toolBefore = c.read(developToolProvider);
  final vr = _viewerGlobalRect()!;
  // 先借一个已有的局部调整把 overlay 显示出来，拿到显示坐标
  final any = _brushLocal(0);
  if (any == null) return {'error': 'no local'};
  c.read(developToolProvider.notifier).set(DevelopTool.local);
  c.read(selectedLocalIdProvider.notifier).set(any);
  await frames(4);
  var paint = _overlayPaint(retouch: false);
  final out = c.read(documentProvider).doc?.chain.outputSize;
  if (paint == null || out == null) {
    _disarmTool(toolBefore);
    return {'error': 'overlay not found'};
  }
  // 看得见的那一块，归一化的输出坐标
  Rect visibleOf(RenderCustomPaint box) {
    final g = _globalRectOf(box).intersect(vr);
    Offset n(Offset p) {
      final l = box.globalToLocal(p);
      return Offset(l.dx / box.size.width, l.dy / box.size.height);
    }

    return Rect.fromPoints(n(g.topLeft), n(g.bottomRight));
  }

  final id = NodeId.generate(NodeId.local), comp = NodeId.generate(NodeId.component);
  MaskComponent first = LuminanceRangeComponent(
    id: comp,
    op: MaskOp.add,
    curve: LumCustomCurve(lo: 0, hi: v0, feather: 0.1),
  );
  if (kind != 'lum') {
    var color = ColorRangeComponent(id: comp, op: MaskOp.add, range: v0);
    final vis = visibleOf(paint);
    const places = [Offset(0.30, 0.40), Offset(0.70, 0.30), Offset(0.50, 0.72), Offset(0.22, 0.78)];
    for (final q in places.take(kind == 'color4' ? 4 : 1)) {
      final rgb = await c
          .read(viewportRenderProvider.notifier)
          .sampleDeveloped(
            Offset((vis.left + vis.width * q.dx) * out.width, (vis.top + vis.height * q.dy) * out.height),
          );
      if (rgb == null) {
        _disarmTool(toolBefore);
        return {'error': 'sample failed'};
      }
      color = withSampledColor(color, rgb);
    }
    first = color;
  }
  docs.apply(
    (d) => d.addLocal(
      LocalAdjustment(
        id: id,
        components: [first],
        effect: ParamsEffect(LocalParamValues(const {'exposure': 1.0})),
      ),
    ),
  );
  final maskBefore = c.read(maskOverlayVisibleProvider);
  c.read(maskOverlayVisibleProvider.notifier).set(true);
  c.read(selectedLocalIdProvider.notifier).set(id);
  c.read(selectedComponentIdProvider.notifier).set(comp);
  await frames(4);
  await waitFor(() => _maskParts(_overlayPaint(retouch: false)) != null, timeoutMs: 20000);
  await _whenShown((d) => d.localById(id) != null, timeoutMs: 30000);
  await sleep(600);
  paint = _overlayPaint(retouch: false)!;
  final vis = visibleOf(paint);

  void set(double v) => docs.edit(
    (d) => d.updateLocal(
      id,
      (l) => l.updateComponent(
        comp,
        (x) => switch (x) {
          LuminanceRangeComponent(curve: final LumCustomCurve k) => x.copyWith(
            curve: LumCustomCurve(lo: k.lo, hi: v, feather: k.feather),
          ),
          ColorRangeComponent() => x.copyWith(range: v),
          _ => x,
        },
      ),
    ),
    labelKeys: const ['local'],
  );

  /// 画面上这几张蒙版图在看得见的那一块里的样子，缩成 128 × 128（拖完再读回来求平均）。粗的先画、细的盖在上面，
  /// 与画面上一样
  ui.Image shot(List<(ui.Image, Rect)> parts) {
    const n = 128.0;
    final rec = ui.PictureRecorder();
    final canvas = Canvas(rec)
      ..scale(n / vis.width, n / vis.height)
      ..translate(-vis.left, -vis.top);
    for (final (img, r) in parts) {
      canvas.drawImageRect(
        img,
        Rect.fromLTWH(0, 0, img.width.toDouble(), img.height.toDouble()),
        r,
        Paint()
          ..filterQuality = FilterQuality.medium
          ..blendMode = BlendMode.src,
      );
    }
    final pic = rec.endRecording();
    final small = pic.toImageSync(n.round(), n.round());
    pic.dispose();
    return small;
  }

  Future<double?> meanOf(ui.Image small) async {
    final bd = await small.toByteData(format: ui.ImageByteFormat.rawRgba);
    small.dispose();
    if (bd == null) return null;
    var sum = 0;
    for (var i = 3; i < bd.lengthInBytes; i += 4) {
      sum += bd.getUint8(i);
    }
    return sum / (bd.lengthInBytes ~/ 4) / 255;
  }

  // 每帧：时刻、蒙版图的序号
  final frameLog = <(int, int)>[];
  (int, int)? maskSize;
  final maskTimes = <int>[], tileTimes = <int>[];
  final shots = <ui.Image>[];
  List<ui.Image>? lastViz;
  _installFrameHook();
  _frameHook = (t) {
    final parts = _maskParts(paint);
    final viz = parts == null ? null : [for (final q in parts) q.$1];
    if (parts != null && !_sameImages(viz!, lastViz)) {
      lastViz = viz;
      if (parts.length == 1 && parts.single.$2 == _unitRect) {
        maskSize ??= (parts.single.$1.width, parts.single.$1.height);
      }
      maskTimes.add(t);
      shots.add(shot(parts));
    }
    frameLog.add((t, shots.length - 1));
  };
  var hiUpdates = 0;
  final closeTiles = listenTiles(c, (_) {
    hiUpdates++;
    tileTimes.add(_now());
  });
  final gPrev = _gen;
  // 这个数是什么时刻写进文档的
  final setAt = <(int, double)>[(_now(), v0)];
  c.read(isUserDraggingSliderProvider.notifier).set(true);
  final tDrag = _now();
  final sw = Stopwatch()..start();
  while (sw.elapsedMicroseconds < seconds * 1e6) {
    final v = ((v0 + (v1 - v0) * sw.elapsedMicroseconds / (seconds * 1e6)) * 100).round() / 100;
    if (v != setAt.last.$2) {
      set(v);
      setAt.add((_now(), v));
    }
    await SchedulerBinding.instance.endOfFrame;
    SchedulerBinding.instance.scheduleFrame();
  }
  final tEnd = _now();
  final previews = _gen - gPrev;
  await frames(3);
  _frameHook = null;
  closeTiles();
  final dragShots = shots.length;

  // 对照表：还算在拖（画法和拖动中一样），每个位置等蒙版提示换过、又 500 ms 不再变
  Future<void> maskSettled() async {
    final before = lastViz;
    var seen = before;
    var changed = false;
    final from = _now();
    var since = from;
    while (_now() - from < 8000000) {
      await frames(1);
      final parts = _maskParts(paint);
      final viz = parts == null ? <ui.Image>[] : [for (final q in parts) q.$1];
      if (!_sameImages(viz, seen)) {
        seen = viz;
        changed = true;
        since = _now();
      } else if (_now() - since > (changed ? 500000 : 1500000)) {
        break;
      }
    }
    lastViz = seen;
  }

  final table = <(double, ui.Image?)>[];
  for (var k = 0; k <= steps; k++) {
    final v = ((v0 + (v1 - v0) * k / steps) * 100).round() / 100;
    set(v);
    await maskSettled();
    final parts = _maskParts(paint);
    table.add((v, parts == null ? null : shot(parts)));
  }
  c.read(isUserDraggingSliderProvider.notifier).set(false);
  await sleep(1300);

  final means = <double?>[for (final s in shots.take(dragShots)) await meanOf(s)];
  final calib = <(double, double)>[];
  for (final (v, s) in table) {
    final m = s == null ? null : await meanOf(s);
    if (m != null) calib.add((v, m));
  }
  // 平均值 → 这个数：只认对照表里单调、相邻两格差得够多的那几段
  double? valueOf(double m) {
    for (var k = 1; k < calib.length; k++) {
      final (va, ma) = calib[k - 1];
      final (vb, mb) = calib[k];
      if ((mb - ma).abs() < 0.002) continue;
      final f = (m - ma) / (mb - ma);
      if (f >= 0 && f <= 1) return va + (vb - va) * f;
    }
    return null;
  }

  // 这个数是什么时刻写进文档的（两次写之间按直线）
  double? timeOf(double v) {
    for (var k = 1; k < setAt.length; k++) {
      final (ta, va) = setAt[k - 1];
      final (tb, vb) = setAt[k];
      if (v >= va && v <= vb) return vb == va ? tb.toDouble() : ta + (tb - ta) * (v - va) / (vb - va);
    }
    return null;
  }

  final lag = <double>[];
  for (final (t, i) in frameLog) {
    if (t < tDrag || t > tEnd || i < 0 || i >= means.length) continue;
    final shown = _rasterDoneOfFrameAt(t);
    final m = means[i];
    if (shown == null || m == null) continue;
    final v = valueOf(m);
    final at = v == null || v < v0 + 0.005 ? null : timeOf(v);
    if (at != null) lag.add((shown - at) / 1000);
  }
  final fs = frameStats(tDrag, tEnd);
  final vp = _vpBatches(tDrag, tEnd + 300000);
  // 复原：删掉这个局部调整
  docs.apply((d) => d.removeLocal(id));
  _disarmTool(toolBefore);
  c.read(maskOverlayVisibleProvider.notifier).set(maskBefore);
  await sleep(300);
  return {
    'zoom': name, 'kind': kind, 'from': v0, 'to': v1, 'seconds': seconds,
    'valueSteps': setAt.length - 1, 'maskImages': dragShots, 'maskUpdatesPerSec': _r(dragShots / seconds),
    'valueToMask_p50': _r(_pct(lag, .5)), 'valueToMask_p90': _r(_pct(lag, .9)),
    'valueToMask_max': lag.isEmpty ? null : _r(lag.reduce(math.max)), 'samples': lag.length,
    'calib': [for (final (v, m) in calib) [v, double.parse(m.toStringAsFixed(4))]],
    'tileUpdates': hiUpdates, 'previewRenders': previews,
    ..._dragTimeline(tDrag, tEnd, maskSize, maskTimes, tileTimes),
    'build_p90': fs['build_p90'], 'raster_p90': fs['raster_p90'], 'total_p90': fs['total_p90'],
    'maxFrame': fs['maxFrame'], 'maxTotal': fs['maxTotal'], 'frames': fs['frames'],
    'vp': vp,
  };
});

// ── 5c：改画过的一笔 ──

/// 改哪一个画笔组件里的笔画：第一个有画笔的局部调整；还没有笔画时先画一笔横在照片中间的
Future<({NodeId local, BrushComponent brush})?> _restrokeTarget() async {
  final local = _brushLocal(0);
  if (local == null) return null;
  BrushComponent brush() =>
      c.read(documentProvider).doc!.localById(local)!.components.whereType<BrushComponent>().first;
  if (brush().strokes.isEmpty) {
    final SourceInfo(:width, :height) = c.read(documentProvider).doc!.source;
    final stroke = Stroke(
      id: NodeId.generate(NodeId.stroke),
      radius: 0.02 * width,
      points: StrokePoints.fromVecs([
        for (var k = 0; k <= 40; k++)
          Vec2(width * (0.3 + 0.01 * k), height * (0.5 + 0.03 * math.sin(2 * math.pi * k / 40))),
      ]),
    );
    c
        .read(documentProvider.notifier)
        .apply((d) => d.updateLocal(local, (l) => l.updateComponent(brush().id, (_) => brush().copyWith(strokes: [stroke]))));
    await _whenShown((d) => d.localById(local)?.componentById(brush().id) == brush());
  }
  return (local: local, brush: brush());
}

/// 预览区到现在往覆盖率上画过多少笔
int _strokesDrawn() {
  final ex = c.read(viewportRenderProvider.notifier).debugExecutor; // ignore: invalid_use_of_visible_for_testing_member
  return ex?.debugStrokesDrawn ?? 0; // ignore: invalid_use_of_visible_for_testing_member
}

/// [s] 的各个点在输出里的位置（归一化到 0..1）
List<Offset> _strokeOnOutput(Stroke s) {
  final chain = c.read(documentProvider).doc!.chain, out = chain.sizeOf(GeoSpace.output);
  return [
    for (var i = 0; i < s.points.length; i++)
      if (chain.toOutput(Vec2(s.points.x(i), s.points.y(i))) case final o?) Offset(o.x / out.width, o.y / out.height),
  ];
}

/// 1:1 时把画面移到 [brush] 的笔画最集中的地方；返回看得见的那一块（归一化的输出坐标）
Future<Rect> _restrokeView(BrushComponent brush) async {
  final (tc, vp) = _viewer()!;
  final box = c.read(hiResDisplaySizeProvider)!, s = _oneToOne();
  final centers = [
    for (final stroke in brush.strokes)
      if (_strokeOnOutput(stroke) case final at when at.isNotEmpty) at.reduce((a, b) => a + b) / at.length.toDouble(),
  ];
  final mean = centers.reduce((a, b) => a + b) / centers.length.toDouble();
  final maxX = math.max(0.0, (box.width * s - vp.width) / 2), maxY = math.max(0.0, (box.height * s - vp.height) / 2);
  final pan = Offset(
    ((0.5 - mean.dx) * box.width * s).clamp(-maxX, maxX),
    ((0.5 - mean.dy) * box.height * s).clamp(-maxY, maxY),
  );
  tc.value = _zoomAbout(vp, s, pan: pan);
  await waitFor(_hiResReady, timeoutMs: 60000);
  await sleep(800);
  return Rect.fromCenter(
    center: Offset(0.5 - pan.dx / (box.width * s), 0.5 - pan.dy / (box.height * s)),
    width: vp.width / (box.width * s),
    height: vp.height / (box.height * s),
  );
}

/// 蒙版提示开着，停 3 s，再拖 2 s，每帧写一次。[what]：`amount` = 「数量」（对照），`tolerance` = 自动蒙版的容差（组件要
/// 带着它的参数），`last` / `middle` = [visible] 里最后一笔 / 中间一笔的大小（选中着它，100 → 200 → 50 → 100 %，对数匀速，
/// 取到 1 %）。松手停在一个拖动中没有过的数，量完撤销。
/// 每一遍的数差千分之一：不按内容命中上一遍的缓存。`"s7RestrokeSelect": false`：不选中那一笔，画面上没有它的轮廓
Future<Map<String, Object?>> s7Restroke(
  String zoom,
  String what,
  int rep, {
  required NodeId local,
  required BrushComponent brush,
  required List<int> visible,
}) => scenario('s7_restroke_${what}_${zoom}_$rep', () async {
  const seconds = 2.0;
  final fit = zoom.startsWith('fit'), tolerance = what == 'tolerance', amount = what == 'amount' || tolerance;
  if (visible.isEmpty) return {'error': 'no visible stroke'};
  if (what == 'middle' && visible.length < 2) return {'skipped': 'only one stroke'};
  final index = what == 'middle' ? visible[(visible.length - 1) ~/ 2] : visible.last;
  final stroke = brush.strokes[index];
  final docs = c.read(documentProvider.notifier);
  final toolBefore = c.read(developToolProvider), maskBefore = c.read(maskOverlayVisibleProvider);
  c.read(developToolProvider.notifier).set(DevelopTool.local);
  c.read(selectedLocalIdProvider.notifier).set(local);
  c.read(selectedComponentIdProvider.notifier).set(brush.id);
  c.read(maskOverlayVisibleProvider.notifier).set(true);
  final select = !amount && ((_cfg['s7RestrokeSelect'] as bool?) ?? true);
  await frames(2);
  if (select) c.read(strokeSelectionProvider.notifier).select(brush.id, stroke.id);
  await waitFor(() => _maskParts(null) != null, timeoutMs: 20000);
  await sleep(3000);
  if (!fit) await waitFor(_hiResReady, timeoutMs: 60000);

  /// 正在改的那个数
  double valueIn(EditDocument d) {
    final l = d.localById(local)!, comp = l.componentById(brush.id)! as BrushComponent;
    if (tolerance) return comp.refine!.tolerance;
    return amount ? l.amount : comp.strokeById(stroke.id)!.radius;
  }

  final off = 1 + rep / 1000;
  void set(double v) => tolerance
      ? docs.edit(
          (d) => d.updateLocal(
            local,
            (l) => l.updateComponent(brush.id, (c) => (c as BrushComponent).withRefine(_gateRefine(0.4 * v / off))),
          ),
          labelKeys: const ['local'],
        )
      : amount
      ? docs.edit((d) => d.updateLocal(local, (l) => l.copyWith(amount: v / off)), labelKeys: const ['local'])
      : LocalAdjustmentActions.reading(
          c.read,
        ).editStroke(local, brush.id, stroke.id, (s) => s.copyWith(radius: stroke.radius * v * off));

  /// 拖到 [t]（0..1）时的数
  double at(double t) {
    final x = t < 0.25 ? 4 * t : (t < 0.75 ? 2 - 4 * t : 4 * t - 4);
    return amount ? 0.6 + 0.4 * x : (100 * math.pow(2, x)).round() / 100;
  }

  List<ui.Image> maskNow() => [for (final (image, _) in _maskParts(null) ?? const <(ui.Image, Rect)>[]) image];
  final selected = c.read(strokeSelectionProvider).stroke?.id == stroke.id;
  final before = valueIn(c.read(documentProvider).doc!);
  final maskAt = <int>[], tilesAt = <int>[];
  var mask = maskNow();
  _installFrameHook();
  _frameHook = (t) {
    final now = maskNow();
    if (!_sameImages(now, mask)) maskAt.add(t);
    mask = now;
  };
  final closeTiles = listenTiles(c, (tiles) {
    if (tiles.isNotEmpty) tilesAt.add(_now());
  });
  final drawn0 = _strokesDrawn();
  var writes = 0;
  double? last;
  c.read(isUserDraggingSliderProvider.notifier).set(true);
  final tDrag = _now();
  final sw = Stopwatch()..start();
  while (sw.elapsedMicroseconds < seconds * 1e6) {
    final v = at(sw.elapsedMicroseconds / (seconds * 1e6));
    if (v != last) {
      set(v);
      last = v;
      writes++;
    }
    await SchedulerBinding.instance.endOfFrame;
    SchedulerBinding.instance.scheduleFrame();
  }
  final tUp = _now();
  final drawn = _strokesDrawn() - drawn0;
  _frameHook = null;
  closeTiles();
  set(amount ? 0.9 : 1.125);
  final end = valueIn(c.read(documentProvider).doc!);
  c.read(isUserDraggingSliderProvider.notifier).set(false);
  final shown = await _whenShown((d) => valueIn(d) == end, timeoutMs: 30000);
  if (!fit) await waitFor(_hiResReady, timeoutMs: 30000);
  final sharpMs = shown == 0 ? null : _msFrom(tUp, _now());
  await sleep(1300); // FrameTiming 批量送达
  final fs = frameStats(tDrag, tUp);

  docs.undo();
  final restored = await _whenShown((d) => valueIn(d) == before, timeoutMs: 30000) != 0;
  c.read(strokeSelectionProvider.notifier).close();
  _disarmTool(toolBefore);
  c.read(maskOverlayVisibleProvider.notifier).set(maskBefore);
  await sleep(300);

  final updates = [for (final t in fit ? _previewAt : tilesAt) if (t >= tDrag && t <= tUp) t];
  final edges = [tDrag, ...updates, tUp];
  final gaps = [for (var i = 1; i < edges.length; i++) (edges[i] - edges[i - 1]) / 1000];
  return {
    'zoom': zoom, 'what': what, 'rep': rep, 'strokes': brush.strokes.length, 'visibleStrokes': visible.length,
    'index': amount ? null : index, 'radius': amount ? null : _r(stroke.radius), 'selected': !amount && selected,
    'writes': writes, 'updates': updates.length, 'updatesPerSec': _r(updates.length / seconds),
    'firstUpdateMs': updates.isEmpty ? null : _msFrom(tDrag, updates.first), 'maxGapMs': _r(gaps.reduce(math.max)),
    'maskUpdatesPerSec': _r(maskAt.length / seconds),
    'strokesDrawn': drawn, 'strokesPerUpdate': updates.isEmpty ? null : _r(drawn / updates.length),
    'releaseToSharpMs': sharpMs, 'restored': restored,
    'build_p90': fs['build_p90'], 'raster_p90': fs['raster_p90'], 'total_p90': fs['total_p90'],
    'maxFrame': fs['maxFrame'], 'maxTotal': fs['maxTotal'], 'frames': fs['frames'],
  };
});

/// [s7Restroke] 的三样 × [reps] 遍，次序每一遍轮换；先 1:1，再适应窗口
Future<void> _restrokeGroup(int reps, Future<void> Function(Future<Map<String, Object?>> Function() s) run) async {
  final target = await _restrokeTarget();
  if (target == null) return run(() async => {'scenario': 's7_restroke', 'error': 'no brush'});
  final (:local, :brush) = target;
  const kinds = ['amount', 'last', 'middle'];
  for (final zoom in const ['1to1', 'fit']) {
    final all = [for (var i = 0; i < brush.strokes.length; i++) i];
    var visible = all;
    if (zoom == '1to1') {
      final view = await _restrokeView(brush);
      visible = [for (final i in all) if (_strokeOnOutput(brush.strokes[i]).any(view.contains)) i];
    } else {
      _viewer()!.$1.value = Matrix4.identity();
      await sleep(1500);
    }
    for (var rep = 0; rep < reps; rep++) {
      for (var k = 0; k < kinds.length; k++) {
        await run(
          () => s7Restroke(zoom, kinds[(rep + k) % kinds.length], rep, local: local, brush: brush, visible: visible),
        );
        await sleep(800);
      }
    }
  }
}

// ── 5d：自动蒙版 ──

EdgeRefine _gateRefine(double tolerance) => EdgeRefine(tolerance: tolerance, edgeStrength: 0.5);

/// 每个画笔组件带上 / 去掉自动蒙版的参数（容差 0.15），等画面换上
Future<void> _setGate(bool on) async {
  c.read(documentProvider.notifier).apply((d) {
    var next = d;
    for (final l in d.locals) {
      for (final b in l.components.whereType<BrushComponent>()) {
        next = next.updateLocal(
          l.id,
          (l) => l.updateComponent(b.id, (b) => (b as BrushComponent).withRefine(on ? _gateRefine(0.15) : null)),
        );
      }
    }
    return next;
  });
  final doc = c.read(documentProvider).doc;
  await _whenShown((d) => identical(d, doc));
  await sleep(1500);
}

/// 自动蒙版关着、开着各一遍（`_nogate` / `_gate`），1:1 和适应窗口：选中之后马上落的第一笔（另有带降噪的一遍）、备好的笔、
/// 连画 10 笔、拖「数量」和（开着时）容差、来回涂 500 和 2000 点。每一行另记这一项里读回过几次参照色取的那一层、取过几个
/// 点的参照色
Future<void> _gateGroup(
  Future<void> Function() recenter,
  Future<void> Function(Future<Map<String, Object?>> Function() s) run,
) async {
  final supported = setAutoMask(true);
  try {
    for (final on in [false, if (supported) true]) {
      await _setGate(on);
      final tag = on ? '_gate' : '_nogate';
      Future<void> row(Future<Map<String, Object?>> Function() s) async {
        // ignore: invalid_use_of_visible_for_testing_member
        Map<String, int> now() => gateCounters(c.read(viewportRenderProvider.notifier).debugExecutor);
        final before = now();
        await run(() async => {...await s(), for (final e in now().entries) e.key: e.value - before[e.key]!});
        await sleep(1500);
      }

      for (final zoom in const ['1to1', 'fit']) {
        Future<void> view() async {
          if (zoom == '1to1') return recenter();
          _viewer()!.$1.value = Matrix4.identity();
          await sleep(1500);
        }

        await view();
        await row(() => s7Stroke(S7Tool.local, seconds: 2, span: 0.7, suffix: '_$zoom$tag'));
        final docs = c.read(documentProvider.notifier);
        docs.edit((d) => d.copyWith(develop: d.develop.copyWith(denoiseLuma: 40, denoiseColor: 40)), labelKeys: const ['denoise']);
        await sleep(3000);
        await row(() => s7Stroke(S7Tool.local, seconds: 2, span: 0.7, suffix: '_${zoom}_denoise$tag'));
        docs.edit((d) => d.copyWith(develop: d.develop.copyWith(denoiseLuma: 0, denoiseColor: 0)), labelKeys: const ['denoise']);
        await sleep(1500);
        await row(() => s7ReadyStrokes(suffix: '_ready_$zoom$tag'));
        await row(() => s7Multi(S7Tool.local, suffix: '_$zoom$tag'));
        for (final points in const [500, 2000]) {
          await row(() => s7LongStroke(S7Tool.local, zoom, points: points, suffix: tag));
        }
        final target = await _restrokeTarget();
        if (target == null) continue;
        final (:local, :brush) = target;
        if (zoom == '1to1') await _restrokeView(brush);
        final all = [for (var i = 0; i < brush.strokes.length; i++) i];
        for (final what in ['amount', if (on) 'tolerance']) {
          await row(() => s7Restroke('$zoom$tag', what, 0, local: local, brush: brush, visible: all));
        }
      }
    }
  } finally {
    await _setGate(false);
    setAutoMask(false);
  }
}

// ── 4：松手前最后一帧示意 对 提交后的最终画面（截屏比较） ──

/// 预览区的截屏（物理像素，RGBA）
const _unitRect = Rect.fromLTWH(0, 0, 1, 1);

bool _sameImages(List<ui.Image> a, List<ui.Image>? b) {
  if (b == null || a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (!identical(a[i], b[i])) return false;
  }
  return true;
}

/// 蒙版提示现在显示的那几张图和各自在输出空间里盖住的范围（归一化到 0..1；粗的在前、细的在后，整图那一张最前）。
/// 7d 起蒙版提示由视口出，在视口的状态里（整图 `maskBase`，涂抹中 `liveMask`；tile `maskTiles`，涂抹中这一笔改到的
/// `liveMaskTiles`）；7d 之前是局部调整 overlay 的 painter 手里的那一张（`maskViz`）。两边用同一份脚本：动态地读（两边
/// 都能编译），读不到新的结构时走原来的读法。没有显示蒙版提示时为 null
List<(ui.Image, Rect)>? _maskParts(RenderCustomPaint? paint) {
  final dynamic st = c.read(viewportRenderProvider);
  try {
    if (st.maskLocal == null) return null;
    final base = (st.liveMask ?? st.maskBase) as ui.Image?;
    final tiles = <TileId, ui.Image>{
      ...(st.maskTiles as Map<TileId, ui.Image>),
      ...(st.liveMaskTiles as Map<TileId, ui.Image>),
    };
    final doc = c.read(debouncedDocumentProvider);
    if (doc == null) return null;
    final out = doc.chain.outputSize;
    final parts = <(ui.Image, Rect)>[if (base != null) (base, _unitRect)];
    final ids = tiles.keys.toList()..sort((a, b) => b.lod.compareTo(a.lod));
    for (final id in ids) {
      final r = TileLayer.output(out, id.lod).rectOf(id);
      final k = (1 << id.lod).toDouble();
      parts.add((
        tiles[id]!,
        Rect.fromLTWH(r.left * k / out.width, r.top * k / out.height, r.width * k / out.width, r.height * k / out.height),
      ));
    }
    return parts.isEmpty ? null : parts;
  } on NoSuchMethodError {
    final dynamic p = paint?.painter;
    final viz = p == null ? null : p.maskViz as ui.Image?;
    return viz == null ? null : [(viz, _unitRect)];
  }
}

/// 画面上有蒙版提示的 tile（7d 起；之前没有这一项：false）
bool _maskTilesShown(ViewportRenderState s) {
  if (_noMaskApi) return false;
  try {
    final dynamic d = s;
    return (d.maskTiles as Map).isNotEmpty;
  } on NoSuchMethodError {
    _noMaskApi = true;
    return false;
  }
}

/// 蒙版提示现在只按整图显示（7d 第二个会话起；之前没有这一项：false）
bool _maskWholeOf(ViewportRenderNotifier vpn) {
  if (_noMaskApi) return false;
  try {
    final dynamic d = vpn;
    return d.debugMaskWhole == true;
  } on NoSuchMethodError {
    _noMaskApi = true;
    return false;
  }
}

/// 涂抹中蒙版提示的 tile 都放掉了（7d 之前没有这一项：算放掉了）
bool _noLiveMaskTiles(ViewportRenderState s) {
  final dynamic d = s;
  try {
    return (d.liveMaskTiles as Map).isEmpty;
  } on NoSuchMethodError {
    return true;
  }
}

/// 7d 开头的 c：拖手柄期间（落下 → 抬起后 300 ms）tile 换了的时刻、蒙版提示换了的时刻（相对落下，ms），相邻两次 tile 更新
/// 之间隔多久（拖动中一批接一批：约等于每一批用了多久），以及尺寸等于整图蒙版提示的 pass 提交的时刻（它的渲染排在哪里）
Map<String, Object?> _dragTimeline(int down, int up, (int, int)? maskSize, List<int> maskTimes, List<int> tileTimes) {
  final end = up + 300000;
  double rel(int t) => _r((t - down) / 1000);
  final tiles = [for (final t in tileTimes) if (t >= down && t <= end) t];
  final gaps = [for (var i = 1; i < tiles.length; i++) (tiles[i] - tiles[i - 1]) / 1000];
  final maskPasses = maskSize == null
      ? const <double>[]
      : [
          for (final e in _passes)
            if (e.$2 >= down && e.$2 <= end && e.$4 == maskSize.$1 && e.$5 == maskSize.$2 && e.$1 != 'wait') rel(e.$2),
        ];
  final other = [
    for (final e in _passes)
      if (e.$2 >= down && e.$2 <= end && e.$1 != 'wait' && !e.$1.startsWith('strokes') &&
          !(maskSize != null && e.$4 == maskSize.$1 && e.$5 == maskSize.$2))
        e,
  ];
  return {
    'tileShownMs': [for (final t in tiles) rel(t)],
    'tileGap_p50': _r(_pct(gaps, .5)), 'tileGap_p90': _r(_pct(gaps, .9)),
    'maskShownMs': [for (final t in maskTimes) if (t >= down && t <= end) rel(t)],
    'maskSize': maskSize == null ? null : [maskSize.$1, maskSize.$2],
    'maskPassMs': maskPasses,
    'otherPasses': other.length, 'otherPassMP': _r(other.fold<int>(0, (a, e) => a + e.$4 * e.$5) / 1e6),
  };
}

/// 视口的时间线（`debugSelEvents`）里 [from]..[to]（Timeline 微秒）的每一批可见的 tile 和每一次整图的蒙版提示。事件是
/// 7d 第二个会话加的：`vb` 一批开始、`vbm` 这一批的蒙版提示 tile 画完、`vbe` 效果的 tile 画完、`vbx` 这一批结束；`mb0` /
/// `mb1` 整图的蒙版提示开始画 / 换上。每一批一行：开始（相对 [from]，ms）、开始到第一个 pass、蒙版那一段（ms、画了几个 /
/// 缓存里有几个 tile、pass 数）、效果那一段（同样）、收尾。基线的产品代码没有这些事件：全是空的
Map<String, Object?> _vpBatches(int from, int to) {
  final vpn = c.read(viewportRenderProvider.notifier);
  final off = _now() - monotonicNow().inMicroseconds;
  final ev = <(int, String)>[
    for (final e in vpn.debugSelEvents)
      if (e.$2.inMicroseconds + off >= from && e.$2.inMicroseconds + off <= to) (e.$2.inMicroseconds + off, e.$1),
  ];
  bool real(String what) => what != 'wait' && !what.startsWith('strokes');
  int passesIn(int a, int b) => _passes.where((p) => p.$2 >= a && p.$2 < b && real(p.$1)).length;
  int? firstPassIn(int a, int b) {
    int? best;
    for (final p in _passes) {
      if (p.$2 >= a && p.$2 < b && real(p.$1) && (best == null || p.$2 < best)) best = p.$2;
    }
    return best;
  }

  String ms(int a, int b) => ((b - a) / 1000).toStringAsFixed(1);
  String counts(String name) {
    final r = RegExp(r'r=(\d+)').firstMatch(name)?.group(1), h = RegExp(r'h=(\d+)').firstMatch(name)?.group(1);
    return 'r$r h$h';
  }

  final lines = <String>[];
  final maskPart = <double>[], effectPart = <double>[], whole = <double>[];
  int? b0, bm, be;
  String? head, mName, eName;
  for (final (t, name) in ev) {
    final w = name.split(' ').first;
    if (w == 'vb') {
      b0 = t;
      bm = be = null;
      mName = eName = null;
      head = name.substring(2).trim();
    } else if (w == 'vbm' && b0 != null) {
      bm = t;
      mName = name;
    } else if (w == 'vbe' && b0 != null) {
      be = t;
      eName = name;
    } else if (w == 'vbx' && b0 != null) {
      final s = b0, fp = firstPassIn(s, t);
      final mEnd = bm ?? s;
      final parts = <String>['@${ms(from, s)} [$head]', 'first ${fp == null ? '-' : ms(s, fp)}'];
      if (bm != null) {
        parts.add('mask ${ms(s, bm)} ${counts(mName!)} p${passesIn(s, bm)}');
        maskPart.add((bm - s) / 1000);
      }
      if (be != null) {
        parts.add('eff ${ms(mEnd, be)} ${counts(eName!)} p${passesIn(mEnd, be)}');
        effectPart.add((be - mEnd) / 1000);
      }
      parts.add('end ${ms(be ?? mEnd, t)} p${passesIn(be ?? mEnd, t)}');
      lines.add(parts.join(' | '));
      b0 = null;
    }
  }
  final wholes = <String>[];
  int? m0;
  for (final (t, name) in ev) {
    final w = name.split(' ').first;
    if (w == 'mb0') {
      m0 = t;
    } else if (w == 'mb1' && m0 != null) {
      wholes.add('@${ms(from, m0)} ${ms(m0, t)} p${passesIn(m0, t)}');
      whole.add((t - m0) / 1000);
      m0 = null;
    }
  }
  return {
    'batches': lines, 'batchMaskMs_p50': _r(_pct(maskPart, .5)), 'batchEffectMs_p50': _r(_pct(effectPart, .5)),
    'wholeMasks': wholes, 'wholeMaskMs_p50': _r(_pct(whole, .5)),
  };
}

/// 整图的蒙版提示（`maskView`，长边 ≤ 1024 px 的那一层）把渐变平移 [k] 步、每步画一张要几个 pass、多久（读回 1×1 为止），
/// 和可见的蒙版提示 tile 的内容键（`DocRenderExecutor.tileKeys`，不渲染）算一次在界面线程上要多久。用的是视口的缓存、
/// 单独的执行器；在空闲时量（拖动之后），`"s7MaskProbe": true` 才量
Future<Map<String, Object?>> _wholeMaskProbe(NodeId id, NodeId comp, {int k = 8}) async {
  final shaders = c.read(shaderRegistryProvider).value;
  final src = c.read(previewSourceProvider);
  final d0 = c.read(documentProvider).doc;
  final g = d0?.localById(id)?.components.whereType<LinearGradientComponent>().firstOrNull;
  if (shaders == null || src == null || d0 == null || g == null) return {'error': 'not ready'};
  final ex = DocRenderExecutor(shaders, cache: c.read(renderCacheProvider));
  final tiles = c.read(viewportRenderProvider).tiles.keys.toList();
  final fineLod = tiles.isEmpty ? null : tiles.map((t) => t.lod).reduce(math.min);
  final visible = [for (final t in tiles) if (t.lod == fineLod) t];
  final passes = <int>[], ms = <double>[], submitMs = <double>[], keysMs = <double>[];
  for (var i = 1; i <= k; i++) {
    final dx = 3.0 * i;
    final d = d0.updateLocal(
      id,
      (l) => l.copyWith(components: [g.copyWith(start: g.start + Vec2(dx, 0), end: g.end + Vec2(dx, 0))]),
    );
    final p0 = _passes.length;
    final sw = Stopwatch()..start();
    final r = await ex.render(DocRenderRequest(
      document: d,
      purpose: DocPurpose.maskView,
      maskLocal: id,
      source: CanonicalSource(src, d.source),
      outputLod: wholeImageLod(d, DocPurpose.maskView, 1024),
      transient: true,
    ));
    submitMs.add(sw.elapsedMicroseconds / 1000);
    final rec = ui.PictureRecorder();
    ui.Canvas(rec).drawImageRect(r.image, const Rect.fromLTWH(0, 0, 1, 1), const Rect.fromLTWH(0, 0, 1, 1), Paint());
    final pic = rec.endRecording();
    final one = pic.toImageSync(1, 1);
    await one.toByteData();
    ms.add(sw.elapsedMicroseconds / 1000);
    passes.add(_passes.skip(p0).where((p) => p.$1 != 'wait' && !p.$1.startsWith('strokes')).length);
    one.dispose();
    pic.dispose();
    r.dispose();
    if (visible.isNotEmpty) {
      final kw = Stopwatch()..start();
      await ex.tileKeys(
        DocRenderRequest(
          document: d,
          purpose: DocPurpose.maskView,
          maskLocal: id,
          source: CanonicalSource(src, d.source),
          outputLod: fineLod!,
        ),
        visible,
      );
      keysMs.add(kw.elapsedMicroseconds / 1000);
    }
    await frames(2);
  }
  return {
    'passes': passes, 'ms': [for (final v in ms) _r(v)], 'submitMs': [for (final v in submitMs) _r(v)],
    'ms_p50': _r(_pct(ms, .5)), 'tileKeysMs': [for (final v in keysMs) _r(v)], 'visibleTiles': visible.length,
  };
}

Future<({Uint8List px, int w, int h})?> _grab(Rect global) async {
  final view = WidgetsBinding.instance.renderViews.first;
  final dpr = view.flutterView.devicePixelRatio;
  // ignore: invalid_use_of_protected_member
  final layer = view.layer;
  if (layer is! OffsetLayer) return null;
  final r = Rect.fromLTRB(
    (global.left * dpr).floorToDouble(), (global.top * dpr).floorToDouble(),
    (global.right * dpr).ceilToDouble(), (global.bottom * dpr).ceilToDouble(),
  );
  final img = await layer.toImage(r, pixelRatio: 1.0);
  final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
  final w = img.width, h = img.height;
  img.dispose();
  return bd == null ? null : (px: bd.buffer.asUint8List(), w: w, h: h);
}

/// 两张同样大小的截屏之间变了的像素（任一通道差超过 [thr]），去掉 [skip] 这些圆（光标圈、取样点的标记）
Uint8List _changed(Uint8List a, Uint8List b, int w, int h, List<(Offset, double)> skip, {int thr = 10}) {
  final m = Uint8List(w * h);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final i = (y * w + x) * 4;
      var d = (a[i] - b[i]).abs();
      d = math.max(d, (a[i + 1] - b[i + 1]).abs());
      d = math.max(d, (a[i + 2] - b[i + 2]).abs());
      if (d > thr) m[y * w + x] = 1;
    }
  }
  for (final (c0, r) in skip) {
    final x0 = math.max(0, (c0.dx - r).floor()), x1 = math.min(w - 1, (c0.dx + r).ceil());
    final y0 = math.max(0, (c0.dy - r).floor()), y1 = math.min(h - 1, (c0.dy + r).ceil());
    for (var y = y0; y <= y1; y++) {
      for (var x = x0; x <= x1; x++) {
        final dx = x - c0.dx, dy = y - c0.dy;
        if (dx * dx + dy * dy <= r * r) m[y * w + x] = 0;
      }
    }
  }
  return m;
}

/// 到 [m] 里最近的置位像素的距离（两遍 3-4 chamfer，÷ 3 得像素）
Float32List _distanceTo(Uint8List m, int w, int h) {
  const inf = 1 << 28;
  final d = Int32List(w * h);
  for (var i = 0; i < d.length; i++) {
    d[i] = m[i] != 0 ? 0 : inf;
  }
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final i = y * w + x;
      var v = d[i];
      if (x > 0) v = math.min(v, d[i - 1] + 3);
      if (y > 0) {
        v = math.min(v, d[i - w] + 3);
        if (x > 0) v = math.min(v, d[i - w - 1] + 4);
        if (x < w - 1) v = math.min(v, d[i - w + 1] + 4);
      }
      d[i] = v;
    }
  }
  for (var y = h - 1; y >= 0; y--) {
    for (var x = w - 1; x >= 0; x--) {
      final i = y * w + x;
      var v = d[i];
      if (x < w - 1) v = math.min(v, d[i + 1] + 3);
      if (y < h - 1) {
        v = math.min(v, d[i + w] + 3);
        if (x < w - 1) v = math.min(v, d[i + w + 1] + 4);
        if (x > 0) v = math.min(v, d[i + w - 1] + 4);
      }
      d[i] = v;
    }
  }
  final out = Float32List(w * h);
  for (var i = 0; i < d.length; i++) {
    out[i] = d[i] >= inf ? 1e6 : d[i] / 3;
  }
  return out;
}

/// 示意的范围 [mh] 与最终的范围 [mf]、两张截屏 [hint] / [fin] 的差
Map<String, Object?> _compare(Uint8List mh, Uint8List mf, Uint8List hint, Uint8List fin, int w, int h, double dpr) {
  var ah = 0, af = 0, inter = 0;
  var sxh = 0.0, syh = 0.0, sxf = 0.0, syf = 0.0;
  var maxDiff = 0, sumDiff = 0, big = 0;
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final i = y * w + x;
      final a = mh[i] != 0, b = mf[i] != 0;
      if (a) {
        ah++;
        sxh += x;
        syh += y;
      }
      if (b) {
        af++;
        sxf += x;
        syf += y;
      }
      if (a || b) {
        final k = i * 4;
        var d = (hint[k] - fin[k]).abs();
        d = math.max(d, (hint[k + 1] - fin[k + 1]).abs());
        d = math.max(d, (hint[k + 2] - fin[k + 2]).abs());
        if (a && b) inter++;
        maxDiff = math.max(maxDiff, d);
        sumDiff += d;
        if (d > 16) big++;
      }
    }
  }
  if (ah == 0 || af == 0) return {'hintPx': ah, 'finalPx': af, 'error': 'empty footprint'};
  final union = ah + af - inter;
  // 一边的范围里的像素到另一边的范围有多远（范围内部为 0，所以只有伸出去的部分算数）
  final dToF = _distanceTo(mf, w, h), dToH = _distanceTo(mh, w, h);
  final outH = <double>[], outF = <double>[];
  for (var i = 0; i < w * h; i++) {
    if (mh[i] != 0 && mf[i] == 0) outH.add(dToF[i]);
    if (mf[i] != 0 && mh[i] == 0) outF.add(dToH[i]);
  }
  double mx(List<double> v) => v.isEmpty ? 0 : v.reduce(math.max);
  final cx = sxh / ah - sxf / af, cy = syh / ah - syf / af;
  return {
    'hintPx': ah, 'finalPx': af, 'iou': _r(inter / union),
    // 位置：范围的质心差、一边伸出另一边最远多少（物理像素；÷ dpr 是逻辑像素）
    'centroidShiftPx': _r(math.sqrt(cx * cx + cy * cy)),
    'hintBeyondFinal_max': _r(mx(outH)), 'hintBeyondFinal_p95': _r(_pct(outH, .95)),
    'finalBeyondHint_max': _r(mx(outF)), 'finalBeyondHint_p95': _r(_pct(outF, .95)),
    // 颜色：两个范围的并集里，示意与最终每个像素（三个通道里最大的）差多少级
    'maxDiff': maxDiff, 'meanDiff': _r(sumDiff / union), 'over16Share': _r(big / union),
    'dpr': dpr,
  };
}

DocumentGeometry _diffGeometry(String g) => switch (g) {
  'straighten' => const DocumentGeometry(orient: OrientGeometry(straighten: 5)),
  'perspective' => const DocumentGeometry(
    perspective: PerspectiveParams(topLeftX: 0.08, topRightX: -0.08, topLeftY: 0.03, topRightY: 0.03),
  ),
  'lens' => const DocumentGeometry(
    lens: LensCorrectionParams(enabled: true, distortionEnabled: true, distortionK1: -0.12, distortionK2: 0.02),
  ),
  _ => DocumentGeometry.identity,
};

/// 一种几何、一支工具、一个缩放：画一笔（按住不放）→ 截示意；松手、等最终画面 → 截最终；与落笔前的截屏比
Future<Map<String, Object?>> _diffCase(String geom, S7Tool tool, bool oneToOne, EditDocument clean) async {
  final docs = c.read(documentProvider.notifier);
  docs.applyLoaded(clean.copyWith(geometry: _diffGeometry(geom)));
  await sleep(400);
  final v = _viewer();
  if (v == null) return {'error': 'no viewer'};
  final (tc, vp) = v;
  if (oneToOne) {
    final s = _oneToOne();
    final box = c.read(hiResDisplaySizeProvider)!;
    // 靠近左上角（镜头、透视的局部比例与中心差得最多的地方）
    final pan = Offset(math.max(0.0, (box.width * s - vp.width) / 2) * 0.8, math.max(0.0, (box.height * s - vp.height) / 2) * 0.8);
    tc.value = _zoomAbout(vp, s, pan: pan);
    await waitFor(_hiResReady, timeoutMs: 30000);
  } else {
    tc.value = Matrix4.identity();
  }
  await sleep(900);
  final arm = await _armTool(tool);
  if (arm == null) return {'error': 'overlay not found'};
  final maskBefore = c.read(maskOverlayVisibleProvider);
  c.read(maskOverlayVisibleProvider.notifier).set(true);
  final paint = arm.paint, area = arm.area, local = arm.local;
  const n = 120;
  Offset pos(int i) {
    final t = i / (n - 1);
    return Offset(area.left + area.width * (0.12 + 0.76 * t), area.top + area.height * (0.2 + 0.6 * t * t));
  }

  Offset? srcStart;
  if (!_paintsLocal(tool)) {
    _setSourceNear(paint, pos(0));
    await frames(3);
    final st = c.read(retouchToolProvider).source;
    final chain = c.read(documentProvider).doc!.chain;
    final o = st == null ? null : chain.toOutput(st);
    if (o != null) {
      final view = ViewTransform(outputSize: chain.sizeOf(GeoSpace.output), displaySize: paint.size);
      srcStart = paint.localToGlobal(view.outputToDisplay(o));
    }
  }
  await sleep(700);
  final docBefore = c.read(documentProvider).doc;
  final before = _paintsLocal(tool) ? _localStrokes(docBefore, local!) : _retouchCount(docBefore);
  bool has(EditDocument d) => (_paintsLocal(tool) ? _localStrokes(d, local!) : _retouchCount(d)) > before;
  final clip = area.inflate(30).intersect(_viewerGlobalRect()!);
  final s0 = await _grab(clip);
  ({Uint8List px, int w, int h})? sHint;
  final radius = switch (paint.painter) {
    final LocalMaskOverlayPainter p => p.paintRadius,
    final RetouchOverlayPainter p => p.radius,
    _ => 20.0,
  };
  final synth = await _synthStroke(pos, n, pointer: 11, beforeUp: () async {
    // 手指按着不动：等示意把最后几个点画进去
    await sleep(350);
    await frames(2);
    sHint = await _grab(clip);
  });
  await _whenShown(has, timeoutMs: 30000);
  // 示意清掉（修饰：等的那一笔换成了结果；局部画笔：包含这一笔的蒙版出来了）
  await waitFor(() {
    final p = paint.painter;
    // 涂抹中的画面都换成了正常渲染的（实时的 tile、松手后留着的基层和蒙版提示都放掉了）：局部画笔和修饰工具
    // （阶段 7c 起修饰笔画也走预览区的实时会话，overlay 不再自己画示意）
    if (p is LocalMaskOverlayPainter || p is RetouchOverlayPainter) {
      final s = c.read(viewportRenderProvider);
      return s.liveTiles.isEmpty && s.liveBase == null && s.liveMask == null && _noLiveMaskTiles(s);
    }
    return true;
  }, timeoutMs: 30000);
  await sleep(500);
  await frames(2);
  final sFin = await _grab(clip);
  c.read(maskOverlayVisibleProvider.notifier).set(maskBefore);
  _disarmTool(arm.toolBefore);
  final h0 = s0, hh = sHint, hf = sFin;
  if (h0 == null || hh == null || hf == null || hh.w != h0.w || hf.w != h0.w || hh.h != h0.h || hf.h != h0.h) {
    return {'geom': geom, 'tool': tool.name, 'zoom': oneToOne ? '1:1' : 'fit', 'error': 'grab failed'};
  }
  final dpr = WidgetsBinding.instance.renderViews.first.flutterView.devicePixelRatio;
  // 截屏里的坐标：全局逻辑像素 → 物理像素、减去截屏的左上角
  Offset inGrab(Offset g) => Offset(g.dx * dpr - (clip.left * dpr).floorToDouble(), g.dy * dpr - (clip.top * dpr).floorToDouble());
  // 显示坐标里的半径 → 屏幕上的物理像素（overlay 在缩放之下）
  final scale = _globalRectOf(paint).width / paint.size.width;
  // 光标圈画在缩放之下：它的线宽（1.2 个显示单位）在屏幕上跟着缩放变粗（手机 1:1 时约 19 个物理像素），整圈都要排除。
  // 原来只留了 6 px：圈的外沿露在外面，被算成「示意伸出最终 70 px」的一小块（S8-T14「阶段 7 之前的基线」第 4 项）
  final rPx = (radius + 1.0) * scale * dpr + 6;
  final end = pos(n - 1);
  final skip = <(Offset, double)>[
    (inGrab(end), rPx),
    if (srcStart != null) ...[
      (inGrab(srcStart), rPx),
      (inGrab(srcStart + (end - pos(0))), rPx),
    ],
  ];
  final mh = _changed(hh.px, h0.px, h0.w, h0.h, skip), mf = _changed(hf.px, h0.px, h0.w, h0.h, skip);
  // 只看这一笔附近（路径外扩 1.5 倍半径 + 14 px）：画面上别处也会变（直方图、别的局部调整的提示），不算在这一笔头上
  final band = Uint8List(h0.w * h0.h);
  final rb = radius * scale * dpr * 1.5 + 14;
  for (var i = 0; i < n; i++) {
    final c0 = inGrab(pos(i));
    final x0 = math.max(0, (c0.dx - rb).floor()), x1 = math.min(h0.w - 1, (c0.dx + rb).ceil());
    final y0 = math.max(0, (c0.dy - rb).floor()), y1 = math.min(h0.h - 1, (c0.dy + rb).ceil());
    for (var y = y0; y <= y1; y++) {
      for (var x = x0; x <= x1; x++) {
        final dx = x - c0.dx, dy = y - c0.dy;
        if (dx * dx + dy * dy <= rb * rb) band[y * h0.w + x] = 1;
      }
    }
  }
  for (var i = 0; i < band.length; i++) {
    if (band[i] == 0) {
      mh[i] = 0;
      mf[i] = 0;
    }
  }
  // `"s7DiffDump": true`：把三张截屏和两张「变了的像素」（限定范围之后）存成原始字节，主机上出差异图
  // （查「示意伸出最终」那一块是什么用的；文件名里是 缩放_几何_工具）
  if ((_cfg['s7DiffDump'] as bool?) ?? false) {
    final stem = p.join(_work, 'diff_${oneToOne ? 'one' : 'fit'}_${geom}_${tool.name}');
    File('${stem}_s0.rgba').writeAsBytesSync(h0.px);
    File('${stem}_hint.rgba').writeAsBytesSync(hh.px);
    File('${stem}_fin.rgba').writeAsBytesSync(hf.px);
    File('${stem}_mh.gray').writeAsBytesSync(mh);
    File('${stem}_mf.gray').writeAsBytesSync(mf);
    final endG = inGrab(end), startG = inGrab(pos(0));
    File('$stem.json').writeAsStringSync(jsonEncode({
      'w': h0.w, 'h': h0.h, 'dpr': dpr, 'radiusPx': radius * scale * dpr, 'bandPx': rb,
      'start': [startG.dx, startG.dy], 'end': [endG.dx, endG.dy],
      'path': [for (var i = 0; i < n; i += 4) [inGrab(pos(i)).dx, inGrab(pos(i)).dy]],
    }));
  }
  return {
    'geom': geom, 'tool': tool.name, 'zoom': oneToOne ? '1:1' : 'fit',
    'grab': '${h0.w}x${h0.h}', 'radiusPx': _r(radius * scale * dpr), 'bandPx': _r(rb), 'strokeMs': ((synth.up - synth.down) / 1000).round(),
    ..._compare(mh, mf, hh.px, hf.px, h0.w, h0.h, dpr),
  };
}

Future<void> s7Diff(String label) async {
  final clean = c.read(documentProvider).doc!;
  for (final oneToOne in [false, true]) {
    for (final geom in ['none', 'straighten', 'perspective', 'lens']) {
      for (final tool in [S7Tool.local, S7Tool.clone, S7Tool.heal]) {
        final only = ((_cfg['s7DiffCases'] as String?) ?? '').split(',').where((e) => e.isNotEmpty).toSet();
        if (only.isNotEmpty && !only.contains('${oneToOne ? 'one' : 'fit'}/${tool.name}')) continue;
        try {
          out({'n': label, 'scenario': 's7_diff', ...await _diffCase(geom, tool, oneToOne, clean)});
        } catch (e, st) {
          out({'n': label, 'scenario': 's7_diff', 'geom': geom, 'tool': tool.name, 'error': '$e', 'stack': '$st'.split('\n').take(4).join(' | ')});
        }
      }
    }
  }
  c.read(documentProvider.notifier).applyLoaded(clean);
  await sleep(500);
}

// ── 入口 ──

/// 放大到 1:1 后小步平移、每到一处画几笔，重复 [places] 处（`"s7Only": "hold"`）：画笔工具指着的组件的已提交覆盖率
/// 在缓存里留着多少（`TileCache.heldCoverageBytes`）。每到一处先等清晰、等会话备好（最多 [readyMs]），再画 [per] 笔
Future<Map<String, Object?>> s7StepPanHold({int places = 14, int per = 3, int readyMs = 8000}) =>
    scenario('s7_step_pan_hold_x$places', () async {
      final (tc, vp) = _viewer()!;
      final s = _oneToOne();
      final arm = await _armTool(S7Tool.local);
      if (arm == null) return {'error': 'overlay not found'};
      final paint = arm.paint, local = arm.local;
      final box = c.read(hiResDisplaySizeProvider)!;
      final mx = math.max(0.0, (box.width * s - vp.width) / 2);
      // 一步五分之一个视口（相邻两处的范围大部分重叠），到头就停在最远处
      final step = math.min(vp.width * 0.2, mx <= 0 ? 0.0 : 2 * mx / (places - 1));
      final vpn = c.read(viewportRenderProvider.notifier);
      final cache = c.read(renderCacheProvider);
      double mb(int b) => _r(b / (1 << 20));
      const n = 24;
      final held = <double>[], coverage = <double>[], total = <double>[];
      final readyAt = <bool>[], traces = <int>[];
      final readyWait = <int>[], readyAtStroke = <bool>[], unpinnedAtStroke = <int?>[];
      var pointer = 60;
      for (var k = 0; k < places; k++) {
        tc.value = _zoomAbout(vp, s, pan: Offset((-mx + step * k).clamp(-mx, mx), 0));
        await waitFor(_hiResReady, timeoutMs: 30000);
        final w0 = _now();
        await waitFor(() => vpn.debugLiveReady, timeoutMs: readyMs);
        readyWait.add(((_now() - w0) / 1000).round());
        readyAt.add(vpn.debugLiveReady);
        final area = _globalRectOf(paint).intersect(_viewerGlobalRect()!).deflate(40);
        final trace0 = vpn.debugTraceFrames;
        for (var j = 0; j < per; j++) {
          final before = _localStrokes(c.read(documentProvider).doc, local!);
          bool has(EditDocument d) => _localStrokes(d, local) > before;
          final y = area.top + area.height * (0.3 + 0.2 * j);
          Offset pos(int i) => Offset(area.left + area.width * (0.3 + 0.4 * i / (n - 1)), y);
          readyAtStroke.add(vpn.debugLiveReady);
          unpinnedAtStroke.add(_unpinned()?.first);
          await _synthStroke(pos, n, pointer: pointer++);
          await _whenShown(has, timeoutMs: 30000);
          await frames(4);
        }
        traces.add(vpn.debugTraceFrames - trace0);
        held.add(mb(cache.heldCoverageBytes));
        coverage.add(mb(cache.bytesOf(CacheKind.coverage)));
        total.add(mb(cache.bytes));
      }
      _disarmTool(arm.toolBefore);
      return {
        'places': places, 'strokesPerPlace': per, 'stepPx': _r(step),
        // 每一处画完之后：留着的覆盖率、覆盖率一共、缓存一共（MB）
        'heldMbAt': held, 'coverageMbAt': coverage, 'cacheMbAt': total,
        'heldMb_max': held.isEmpty ? null : held.reduce(math.max),
        'heldMb_last': held.isEmpty ? null : held.last,
        // 每一处落笔前会话备好了没有；那几笔一共出了几帧笔迹
        'readyBeforeStrokes': readyAt, 'traceFrames': traces,
        // 每到一处等「备好」等了多久（ms）；每一笔落笔时备好了没有、会话里检查点不全的目标数（一处 [per] 笔，
        // 第 2 笔起不等备好：上一笔上屏之后 4 帧就落）
        'readyWaitMsAt': readyWait, 'readyAtStrokes': readyAtStroke, 'unpinnedAtStrokes': unpinnedAtStroke,
      };
    });

Future<void> runS7(String label) async {
  if (label == 'empty') return;
  // `"s7TipMargin": 256`：实时会话在笔尖周围备已提交覆盖率的那一块外扩多少（规范层像素，默认 LiveSession.kTipMargin）
  final tip = _cfg['s7TipMargin'] as int?;
  if (tip != null) LiveSession.debugTipMargin = tip;
  // `"s7KeptCheck": true`：Impeller 上也查实时会话留下来的图有没有栅格化失败（那里默认不查，
  // `LiveSession.checkKeptOnImpeller`；量这项核对的代价：同一个包里开 / 关交替）
  LiveSession.checkKeptOnImpeller = (_cfg['s7KeptCheck'] as bool?) ?? false;
  // `"s7SkipKeptCheck": true`：哪个后端上都不查（Skia 上默认是查的）
  LiveSession.debugSkipKeptCheck = (_cfg['s7SkipKeptCheck'] as bool?) ?? false;
  // `"s7SkipFrameInputs": true`：只是不留画补丁时的中间图（留下来的图和补丁照常查）
  LiveSession.debugSkipFrameInputs = (_cfg['s7SkipFrameInputs'] as bool?) ?? false;
  // `"spotWholeLayer": false`：污点修复的搜索强制按区域（true：强制整层；不给：按规则）——在 app 里对照两条路
  setSpotWholeLayer(_cfg['spotWholeLayer'] as bool?);
  // `"s7Mask": false`：画笔场景里蒙版提示关着（不给：app 的默认值，开着）。同一笔蒙版提示开 / 关的对照（7d 开头的 a）
  final mask = _cfg['s7Mask'] as bool?;
  if (mask != null) c.read(maskOverlayVisibleProvider.notifier).set(mask);
  Future<void> run(Future<Map<String, Object?>> Function() s) async {
    try {
      out({'n': label, ...await s(), ...?cacheStats(c)});
    } catch (e, st) {
      out({'n': label, 'error': '$e', 'stack': '$st'.split('\n').take(6).join(' | ')});
    }
  }

  if (_s7Only.contains('diff')) {
    await s7Diff(label);
    return;
  }
  if (_s7Geom == 'persp' || _s7Geom == 'lens') {
    // 带几何校正的污点修复（`spotgeom`）：透视（垂直、水平各 25）/ 镜头的畸变校正（k1 = −0.08），代替旋转 + 拉直
    await run(() => scenario('5_geometry_$_s7Geom', () async {
      final g0 = _gen;
      c.read(documentProvider.notifier).apply(
        (d) => d.copyWith(
          geometry: _s7Geom == 'persp'
              ? d.geometry.copyWith(perspective: PerspectiveParams.fromKeystone(vertical: 25, horizontal: 25))
              : d.geometry.copyWith(lens: const LensCorrectionParams(distortionEnabled: true, distortionK1: -0.08)),
        ),
      );
      return {'commitToPreviewMs': await nextPreview(g0)};
    }));
  } else if (_s7Geom != 'none') {
    await run(s5RotateStraighten);
  }
  await run(s2ZoomPan);
  final (tc, vp) = _viewer()!;
  final s = _oneToOne();
  Future<void> recenter() async {
    tc.value = _zoomAbout(vp, s);
    await waitFor(_hiResReady, timeoutMs: 60000);
    await sleep(800);
  }

  if (_s7Has('pan')) await run(sPanNew);
  await recenter();
  if (_recScenes.isNotEmpty) {
    await runRec(tc, vp, s, recenter);
    return;
  }
  if (_s7Only.contains('maskshot')) {
    // 蒙版提示的新旧对比图（7d）：1:1 和放到最大各截一张屏
    await run(() => s7MaskShot('1to1'));
    tc.value = _zoomAbout(vp, 8.0);
    await waitFor(_hiResReady, timeoutMs: 60000);
    await sleep(800);
    await run(() => s7MaskShot('max'));
    await recenter();
  }
  if (_s7Only.contains('spot')) {
    // 污点修复，脚本原来的那一笔（1:1；默认的一套里它排在局部画笔、仿制、修复的三笔后面，这里单独跑）
    await run(() => s7SpotStroke('_1to1', seconds: 0.5));
    await sleep(1500);
  }
  if (_s7Only.contains('spotmax')) {
    // 放到预览允许的最大缩放（`PreviewZoomView` 的上限 8 倍），半径 ≤ 8 个 C 像素（搜索的 frame 是全尺寸）：
    // 一笔短的（4 个半径长，擦一个灰尘点那样）、一笔脚本原来那样的（0.5 s，横向占可画区域的 0.15）
    tc.value = _zoomAbout(vp, 8.0);
    await waitFor(_hiResReady, timeoutMs: 60000);
    await sleep(800);
    await run(() => s7SpotStroke('_max_short', seconds: 0.15, shortRadii: 4, maxRadiusC: 8));
    await sleep(1500);
    await run(() => s7SpotStroke('_max', seconds: 0.5, maxRadiusC: 8));
    await sleep(1500);
    await recenter();
  }
  if (_s7Only.contains('spotdrag')) {
    // 污点修复松手之后马上拖曝光，对照没有在途搜索的拖动（1:1）
    await run(s7SpotDrag);
    await sleep(1500);
  }
  if (_s7Only.contains('spot5')) {
    // 连着画 5 笔污点修复（1:1）
    await run(s7Spot5);
    await sleep(1500);
  }
  if (_s7Only.contains('spotgeom')) {
    // 带几何校正时的污点修复：1:1 和 4 倍（frame 在手里的缩小图和全尺寸之间），各点一下 ×5、0.5 s 一笔 ×5
    for (final (tag, zoom) in [('1to1', 0.0), ('x4', 4.0)]) {
      tc.value = _zoomAbout(vp, zoom == 0 ? s : zoom);
      await waitFor(_hiResReady, timeoutMs: 60000);
      await sleep(800);
      await run(() => s7SpotGeom('${tag}_tap', seconds: 0.1));
      await sleep(1500);
      await run(() => s7SpotGeom('${tag}_05s', seconds: 0.5));
      await sleep(1500);
    }
    await recenter();
  }
  if (_s7Only.contains('m3inv')) {
    await recenter();
    await run(() => s7InvertThenReady());
    await sleep(1500);
  }
  if (_s7Only.contains('resize')) {
    await recenter();
    await _resizeGroup('1to1', run);
    tc.value = Matrix4.identity();
    await sleep(1500);
    await _resizeGroup('fit', run);
    await recenter();
  }
  if (_s7Only.contains('long')) {
    await recenter();
    await _longGroup(label, '1to1', run);
    tc.value = Matrix4.identity();
    await sleep(1500);
    await _longGroup(label, 'fit', run);
    await recenter();
  }
  if (_s7Only.contains('gate')) {
    await _gateGroup(recenter, run);
    await recenter();
  }
  if (_s7Only.contains('restroke')) {
    await _restrokeGroup((_cfg['s7RestrokeReps'] as int?) ?? 3, run);
    await recenter();
  }
  if (_s7Only.contains('rel')) {
    // 松手的探针：松手时画面上有没有这一笔。先 1:1（和「晋升中落下一笔」），再适应窗口（蒙版提示关 / 开）。
    // 每一种 "s7RelReps" 次（默认 5）
    final reps = (_cfg['s7RelReps'] as int?) ?? 5;
    for (final mask in const [false, true]) {
      for (var rep = 0; rep < reps; rep++) {
        await run(() => s7ReleaseProbe('1to1', mask, rep));
        await sleep(1200);
      }
    }
    for (final gap in const [0, 30]) {
      for (var rep = 0; rep < 2; rep++) {
        await run(() => s7ReleaseProbe('1to1', false, rep, secondAfterMs: gap));
        await sleep(1500);
      }
    }
    tc.value = Matrix4.identity();
    await sleep(1500);
    for (final mask in const [false, true]) {
      for (var rep = 0; rep < reps; rep++) {
        await run(() => s7ReleaseProbe('fit', mask, rep));
        await sleep(1200);
      }
    }
    for (var rep = 0; rep < 2; rep++) {
      await run(() => s7ReleaseProbe('fit', false, rep, secondAfterMs: 0));
      await sleep(1500);
    }
    // 落在存回去那一段里的第二笔（松手之后 60 / 90 ms）、连着点三下：放在最后，前面各份的先后不变
    await recenter();
    for (final gap in const [60, 90]) {
      for (var rep = 0; rep < 2; rep++) {
        await run(() => s7ReleaseProbe('1to1', false, rep, secondAfterMs: gap));
        await sleep(1500);
      }
    }
    for (var rep = 0; rep < 2; rep++) {
      await run(() => s7TripleTap(rep));
      await sleep(1500);
    }
    return;
  }
  if (_s7Has('stroke')) {
    await run(() => s7Stroke(S7Tool.local, seconds: 2, span: 0.7));
    await sleep(1500);
    await run(() => s7Stroke(S7Tool.clone, seconds: 2, span: 0.7));
    await sleep(1500);
    await run(() => s7Stroke(S7Tool.heal, seconds: 1, span: 0.35));
    await sleep(1500);
    await run(() => s7Stroke(S7Tool.spotHeal, seconds: 0.5, span: 0.15));
    await sleep(1500);
  }
  if (_s7Has('afterpan')) {
    await run(s7StrokeAfterPan);
    await recenter();
  }
  if (_s7Only.contains('hold')) {
    await run(s7StepPanHold);
    await recenter();
  }
  if (_s7Has('gradient')) {
    await run(() => s7Gradient('1to1'));
    await sleep(1000);
  }
  if (_s7Only.contains('range')) {
    for (final kind in const ['lum', 'color1', 'color4']) {
      await run(() => s7Range('1to1', kind));
      await sleep(1000);
    }
  }
  if (_s7Has('coarse')) {
    await recenter();
    await run(s7CoarseFirstStep);
    await recenter();
  }
  if (_s7Has('multi')) {
    await run(() => s7Multi(S7Tool.local));
    await sleep(1500);
    await run(() => s7Multi(S7Tool.clone));
    await sleep(1500);
  }
  if (_s7Has('undo')) {
    await run(s7HoldUndo);
    await sleep(1000);
  }
  if (_s7Has('ready')) {
    // 稳定下来的笔（1:1）：选中之后等会话备好再落笔，每份 8 笔（s7ReadyStrokes）
    await recenter();
    if (_s7OverLocals > 0) out({'n': label, 'event': 'overLocals', 'view': '1to1', ...await _overReadyPath()});
    await run(() => s7ReadyStrokes(suffix: '_ready'));
    await sleep(1500);
  }
  if (_s7Has('clone')) {
    // 仿制（阶段 7c，1:1）：取样之后的第一笔（偏移落笔时才定，没有可备的：只报）；偏移定下来之后备好的笔每份 8 笔；
    // 连画（第 2 笔起偏移是定的）。刚平移完就落笔另算一项（`"s7Only"` 里写 `clonepan`）
    await recenter();
    await run(() => s7Stroke(S7Tool.clone, seconds: 2, span: 0.7, suffix: '_sampled'));
    await sleep(1500);
    await run(() => s7ReadyStrokes(suffix: '_ready', tool: S7Tool.clone));
    await sleep(1500);
    await run(() => s7Multi(S7Tool.clone, suffix: '_aligned', sample: false));
    await sleep(1500);
  }
  if (_s7Has('clonepan')) {
    await recenter();
    await run(() => s7Stroke(S7Tool.clone, seconds: 1, span: 0.35, suffix: '_sampled_pan'));
    await sleep(1500);
    await run(() => s7StrokeAfterPan(tool: S7Tool.clone));
    await recenter();
  }
  if (_s7Has('heal')) {
    // 修复（7c 第二个会话，1:1）：与仿制同样的几种——取样之后的第一笔（偏移落笔时才定，会话落笔时现开）；偏移
    // 定下来之后备好的笔每份 8 笔；连画。结果不逐帧：先出笔迹，结果算完一次换一次（`realUpdateGap_*` 是两次更新的
    // 间隔）。基线（496ff47）里修复没有实时会话：那几行量的是 overlay 的示意
    await recenter();
    await run(() => s7Stroke(S7Tool.heal, seconds: 2, span: 0.7, suffix: '_sampled'));
    await sleep(1500);
    await run(() => s7ReadyStrokes(suffix: '_ready', tool: S7Tool.heal));
    await sleep(1500);
    await run(() => s7Multi(S7Tool.heal, suffix: '_aligned', sample: false));
    await sleep(1500);
  }
  if (_s7Has('healpan')) {
    await recenter();
    await run(() => s7Stroke(S7Tool.heal, seconds: 1, span: 0.35, suffix: '_sampled_pan'));
    await sleep(1500);
    await run(() => s7StrokeAfterPan(tool: S7Tool.heal));
    await recenter();
  }
  if (_s7Has('history')) {
    // 历史画笔（1:1）：选中后的第一笔（选了源就提前备：这一笔落下时会话可能还在备）；备好的笔每份 8 笔；连画 10 笔
    await recenter();
    await run(() => s7Stroke(S7Tool.history, seconds: 2, span: 0.7, suffix: '_first'));
    await sleep(1500);
    await run(() => s7ReadyStrokes(suffix: '_ready', tool: S7Tool.history));
    await sleep(1500);
    await run(() => s7Multi(S7Tool.history, suffix: '_x', sample: false));
    await sleep(1500);
  }
  if (_s7Has('restore')) {
    await recenter();
    await _restore1to1(label, run);
  }
  if (_s7Has('prep')) {
    // 界面线程的时间花在哪里：开着采样把连画、按住撤销、连续平移各再跑一遍（这几遍的延迟数字不作基线）
    await _setProfiler(true);
    await run(() => s7Multi(S7Tool.local));
    await sleep(1500);
    await run(s7HoldUndo);
    await sleep(1000);
    await run(s7PanProfile);
    await _setProfiler(false);
    await sleep(800);
  }
  // 回到适合窗口：拖渐变、撤销 / 重做（场景 6，与 S8 相同）
  tc.value = Matrix4.identity();
  await sleep(1200);
  if (_s7Only.contains('spot')) {
    // 污点修复，适应窗口
    await sleep(1200);
    await run(() => s7SpotStroke('_fit', seconds: 0.5));
    await sleep(1500);
  }
  if (_s7Only.contains('range')) {
    for (final kind in const ['lum', 'color1', 'color4']) {
      await run(() => s7Range('fit', kind));
      await sleep(1000);
    }
  }
  if (_s7Has('fit')) {
    await run(() => s7Gradient('fit'));
    await sleep(800);
    await run(() => s7Stroke(S7Tool.local, seconds: 2, span: 0.7));
    await sleep(1200);
    await run(s6UndoRedo);
  }
  if (_s7Has('fitb')) {
    // 7b 第六段 b：适应窗口每帧的代价分项（每样两遍，交替）
    await sleep(1200);
    await run(s7FitProbes);
    for (var rep = 0; rep < 2; rep++) {
      for (final mask in [true, false]) {
        for (final v in (_cfg['s7FitVariants'] as String? ?? (mask ? 'n,nx,na,lf' : 'n,na,lf')).split(',')) {
          await run(() => s7FitVariant(mask, v));
          await sleep(1200);
        }
      }
    }
    await run(s7FitProbes);
  }
  if (_s7Has('fitprep')) {
    await sleep(1200);
    for (var rep = 0; rep < 3; rep++) {
      await run(s7FitPrepOccupancy);
      await sleep(1500);
    }
  }
  if (_s7Has('ready')) {
    // 适应窗口：稳定下来的笔（等会话备好）、连着画的笔（只报：第 2–10 笔的落笔 → 第一帧）
    await sleep(1200);
    if (_s7OverLocals > 0) out({'n': label, 'event': 'overLocals', 'view': 'fit', ...await _overReadyPath()});
    await run(() => s7ReadyStrokes(suffix: '_ready_fit'));
    await sleep(1500);
    await run(() => s7Multi(S7Tool.local, suffix: '_fit'));
    await sleep(1500);
  }
  if (_s7Has('clone')) {
    // 仿制，适应窗口
    await sleep(1200);
    await run(() => s7Stroke(S7Tool.clone, seconds: 2, span: 0.7, suffix: '_sampled_fit'));
    await sleep(1500);
    await run(() => s7ReadyStrokes(suffix: '_ready_fit', tool: S7Tool.clone));
    await sleep(1500);
    await run(() => s7Multi(S7Tool.clone, suffix: '_aligned_fit', sample: false));
    await sleep(1500);
  }
  if (_s7Has('heal')) {
    // 修复，适应窗口
    await sleep(1200);
    await run(() => s7Stroke(S7Tool.heal, seconds: 2, span: 0.7, suffix: '_sampled_fit'));
    await sleep(1500);
    await run(() => s7ReadyStrokes(suffix: '_ready_fit', tool: S7Tool.heal));
    await sleep(1500);
    await run(() => s7Multi(S7Tool.heal, suffix: '_aligned_fit', sample: false));
    await sleep(1500);
  }
  if (_s7Has('history')) {
    // 历史画笔，适应窗口
    await sleep(1200);
    await run(() => s7Stroke(S7Tool.history, seconds: 2, span: 0.7, suffix: '_first_fit'));
    await sleep(1500);
    await run(() => s7ReadyStrokes(suffix: '_ready_fit', tool: S7Tool.history));
    await sleep(1500);
    await run(() => s7Multi(S7Tool.history, suffix: '_x_fit', sample: false));
    await sleep(1500);
  }
  if (_s7Has('restore')) {
    await sleep(1200);
    await _restoreFit(label, run);
  }
}
