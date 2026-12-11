part of 's8_perf_main.dart';

// ── 录屏和截帧（`"rec": "d3,d9,d10,d12,d13,cur"`，docs/plan/handtest/classify.md「录屏和截帧的工具要什么」）──
//
// 每一段先摆好（文档、缩放、工具），手机上写 `rec_ready_<段>` 等主机开始 screenrecord、写来 `rec_go_<段>` 再做（Windows
// 不等）；输入是性能脚本的合成事件。帧回调里在定好的时刻截预览区：落笔前、落笔后第 1–3 帧、+100 ms、笔迹换成真实结果的
// 那一帧和它前面的笔迹帧、涂抹中每 [_Rec.everyMs]、松手前、松手后第 1 帧和 +100 / 300 / 500 / 700 / 1000 ms、画面上的文档
// 换成包含这一笔的那一帧、静下来；拖动 / 平移：开始、每 100 ms、停下之后同上。每张存一份带指针标记的（根层）和一份不带的
// （预览自己的那一层，找得到时），半分辨率。结束时写 `rec/<段>/frames/*.png` 和 `timeline.json`（事件、截帧的时刻）。
// 指针标记只在录屏时画：落下实心圆、移动带短拖尾、抬起留空心圆 300 ms；右上角一行：段名、距落笔多少毫秒、状态。

final Set<String> _recScenes = ((_cfg['rec'] as String?) ?? '').split(',').where((e) => e.isNotEmpty).toSet();

/// 合成指针的每一个事件（[_synthStroke] 在发出之前叫）：落下 / 移动 / 抬起、位置（全局逻辑坐标）
void Function(String phase, Offset pos)? _recPointer;

typedef _Shot = ({Uint8List px, int w, int h});

class _Rec {
  _Rec(this.name) : t0 = _now();

  final String name;
  final int t0;

  /// 涂抹中每隔多少毫秒截一张
  int everyMs = 250;
  final events = <Map<String, Object?>>[];
  final _shots = <({String label, int t, String state, Future<_Shot?> marked, Future<_Shot?> clean})>[];
  final _due = <(int, String)>[];
  int _framesAfter = -1;
  String _frameTag = '';
  int? _downAt, _upAt, _lastEvery;
  bool _down = false;
  String state = 'still';
  Object? _shownDoc;
  bool _shownAfterUp = false, _stillAfterUp = false;

  /// 涂抹中的笔迹帧：换成真实结果时只留最后一张
  int _traceShots = 0;

  int ms(int t) => ((t - t0) / 1000).round();

  void event(String e) => events.add({'t': ms(_now()), 'e': e});

  void shot(String label) {
    final r = _viewerGlobalRect();
    if (r == null) return;
    final t = _now();
    Future<_Shot?> safe(Future<_Shot?> Function() f) => f().catchError((Object e) {
      event('shot failed: $e');
      return null;
    });
    _shots.add((label: label, t: t, state: state, marked: safe(() => _recGrab(r, 0.5)), clean: safe(() => _recGrabClean(r, 0.5))));
  }

  void pointer(String phase, Offset pos) {
    _recMarks.value = _recMarks.value.next(phase, pos, _now());
    switch (phase) {
      case 'down':
        shot('pre-down');
        event('down');
        _down = true;
        _downAt = _now();
        _lastEvery = _downAt;
        _framesAfter = 0;
        _frameTag = 'down';
        _due.add((_downAt! + 100000, 'down+100ms'));
        _shownAfterUp = false;
        _stillAfterUp = false;
      case 'up':
        shot('pre-up');
        event('up');
        _down = false;
        _upAt = _now();
        _framesAfter = 0;
        _frameTag = 'up';
        for (final d in const [100, 300, 500, 700, 1000]) {
          _due.add((_upAt! + d * 1000, 'up+${d}ms'));
        }
        _shownDoc = c.read(viewportRenderProvider).shownDoc;
    }
  }

  /// 拖动 / 平移这类没有指针的：开始、停下
  void begin(String what) {
    shot('pre-$what');
    event('$what-start');
    _down = true;
    _downAt = _now();
    _lastEvery = _downAt;
  }

  void end(String what) {
    event('$what-stop');
    shot('$what-stop');
    _down = false;
    _upAt = _now();
    _shownDoc = c.read(viewportRenderProvider).shownDoc;
    _shownAfterUp = false;
    _stillAfterUp = false;
    for (final d in const [100, 300, 500, 700, 1000]) {
      _due.add((_upAt! + d * 1000, '$what+${d}ms'));
    }
  }

  void onFrame(int t) {
    final st = c.read(viewportRenderProvider);
    final vpn = c.read(viewportRenderProvider.notifier);
    final live = st.liveTiles.isNotEmpty || st.liveBase != null;
    final next = st.liveTraces.isNotEmpty
        ? 'trace'
        : live
        ? 'real'
        // ignore: invalid_use_of_visible_for_testing_member
        : vpn.debugIdle
        ? 'still'
        : 'busy';
    if (next != state) {
      event('state $next');
      if (state == 'trace' && next == 'real') {
        state = next;
        shot('trace->real');
      }
      state = next;
    }
    if (state == 'trace' && _down && _traceShots < 6) {
      _traceShots++;
      shot('trace#$_traceShots');
    }
    if (_framesAfter >= 0) {
      _framesAfter++;
      if (_framesAfter <= (_frameTag == 'down' ? 3 : 1)) shot('$_frameTag+f$_framesAfter');
      if (_framesAfter >= 3) _framesAfter = -1;
    }
    final every = _lastEvery;
    if (_down && every != null && t - every >= everyMs * 1000) {
      _lastEvery = t;
      shot('every+${ms(t) - ms(_downAt!)}ms');
    }
    for (final d in [..._due]) {
      if (d.$1 <= t) {
        _due.remove(d);
        shot(d.$2);
      }
    }
    if (_upAt != null && !_shownAfterUp && !identical(st.shownDoc, _shownDoc)) {
      _shownAfterUp = true;
      event('shown');
      shot('shown');
    }
    if (_upAt != null && !_stillAfterUp && state == 'still') {
      _stillAfterUp = true;
      shot('still');
    }
    _recMarks.value = _recMarks.value.label('$name  ${_downAt == null ? '' : '+${ms(t) - ms(_downAt!)}ms'}  $state');
  }

  Future<void> save() async {
    final dir = Directory('$_work/rec/$name/frames')..createSync(recursive: true);
    final out = <Map<String, Object?>>[];
    for (final (i, s) in _shots.indexed) {
      final base = '${i.toString().padLeft(3, '0')}_${s.label.replaceAll(RegExp(r'[^A-Za-z0-9+#\-]'), '_')}_${ms(s.t)}ms';
      final m = await s.marked, k = await s.clean;
      for (final (shot, suffix) in [(m, ''), (k, '_clean')]) {
        if (shot == null) continue;
        final png = img.encodePng(img.Image.fromBytes(width: shot.w, height: shot.h, bytes: shot.px.buffer, numChannels: 4));
        File('${dir.path}/$base$suffix.png').writeAsBytesSync(png);
      }
      out.add({'file': base, 't': ms(s.t), 'label': s.label, 'state': s.state, 'clean': k != null});
    }
    File('$_work/rec/$name/timeline.json').writeAsStringSync(
      const JsonEncoder.withIndent(' ').convert({'scene': name, 'events': events, 'shots': out}),
    );
  }
}

_Rec? _rec;
bool _recHookInstalled = false;

Future<_Shot?> _recGrab(Rect global, double scale) async {
  final view = WidgetsBinding.instance.renderViews.first;
  final dpr = view.flutterView.devicePixelRatio;
  // ignore: invalid_use_of_protected_member
  final layer = view.layer;
  if (layer is! OffsetLayer) return null;
  final r = Rect.fromLTRB(
    (global.left * dpr).floorToDouble(), (global.top * dpr).floorToDouble(),
    (global.right * dpr).ceilToDouble(), (global.bottom * dpr).ceilToDouble(),
  );
  final image = await layer.toImage(r, pixelRatio: scale);
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  final w = image.width, h = image.height;
  image.dispose();
  return bd == null ? null : (px: bd.buffer.asUint8List(), w: w, h: h);
}

/// 不带指针标记的一张：预览区自己的那一层（InteractiveViewer 往上最近的重绘边界，不是根）；找不到时为 null
Future<_Shot?> _recGrabClean(Rect global, double scale) async {
  RenderObject? viewer;
  void visit(Element e) {
    if (viewer != null) return;
    if (e.widget is InteractiveViewer) {
      viewer = e.renderObject;
      return;
    }
    e.visitChildren(visit);
  }

  WidgetsBinding.instance.rootElement?.visitChildren(visit);
  RenderObject? o = viewer;
  RenderRepaintBoundary? boundary;
  while (o != null) {
    if (o is RenderRepaintBoundary) {
      boundary = o;
      break;
    }
    o = o.parent;
  }
  if (boundary == null || boundary.parent == null) return null;
  final dpr = WidgetsBinding.instance.renderViews.first.flutterView.devicePixelRatio;
  final origin = boundary.localToGlobal(Offset.zero);
  final image = await boundary.toImage(pixelRatio: dpr * scale);
  try {
    final k = dpr * scale;
    final x0 = ((global.left - origin.dx) * k).round().clamp(0, image.width);
    final y0 = ((global.top - origin.dy) * k).round().clamp(0, image.height);
    final x1 = ((global.right - origin.dx) * k).round().clamp(0, image.width);
    final y1 = ((global.bottom - origin.dy) * k).round().clamp(0, image.height);
    final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    if (bd == null || x1 <= x0 || y1 <= y0) return null;
    final src = bd.buffer.asUint8List();
    final w = x1 - x0, h = y1 - y0;
    final px = Uint8List(w * h * 4);
    for (var y = 0; y < h; y++) {
      px.setRange(y * w * 4, (y + 1) * w * 4, src, ((y0 + y) * image.width + x0) * 4);
    }
    return (px: px, w: w, h: h);
  } finally {
    image.dispose();
  }
}

/// 指针标记：最近的几个位置、落下 / 抬起的时刻、右上角的那一行
class _RecMarkState {
  const _RecMarkState({this.trail = const [], this.down = false, this.upAt, this.text = ''});

  final List<Offset> trail;
  final bool down;
  final int? upAt;
  final String text;

  _RecMarkState next(String phase, Offset pos, int t) => switch (phase) {
    'down' => _RecMarkState(trail: [pos], down: true, text: text),
    'up' => _RecMarkState(trail: [...trail, pos], upAt: t, text: text),
    _ => _RecMarkState(trail: [...trail.length > 7 ? trail.sublist(trail.length - 7) : trail, pos], down: down, text: text),
  };

  _RecMarkState label(String s) => _RecMarkState(trail: trail, down: down, upAt: upAt, text: s);
}

final _recMarks = ValueNotifier<_RecMarkState>(const _RecMarkState());

class _RecMarkPainter extends CustomPainter {
  _RecMarkPainter(this.s) : super(repaint: s);

  final ValueNotifier<_RecMarkState> s;

  @override
  void paint(Canvas canvas, Size size) {
    final v = s.value;
    final white = Paint()..color = Colors.white;
    final dark = Paint()
      ..color = Colors.black87
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2;
    if (v.trail.isNotEmpty) {
      final p = v.trail.last;
      if (v.down) {
        for (var i = 1; i < v.trail.length; i++) {
          canvas.drawLine(v.trail[i - 1], v.trail[i], Paint()
            ..color = Colors.white.withValues(alpha: 0.25 + 0.5 * i / v.trail.length)
            ..strokeWidth = 3);
        }
        canvas.drawCircle(p, 9, white);
        canvas.drawCircle(p, 9, dark);
      } else if (v.upAt != null && _now() - v.upAt! < 300000) {
        canvas.drawCircle(p, 9, dark..strokeWidth = 3);
        canvas.drawCircle(p, 9, Paint()
          ..color = Colors.white
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5);
      }
    }
    if (v.text.isNotEmpty) {
      final tp = TextPainter(
        text: TextSpan(
          text: v.text,
          style: const TextStyle(color: Colors.white, fontSize: 12, backgroundColor: Color(0xAA000000)),
        ),
        textDirection: ui.TextDirection.ltr,
      )..layout();
      // 预览区的右上角（全局坐标：这一层铺满窗口）
      final r = _viewerGlobalRect() ?? Offset.zero & size;
      tp.paint(canvas, Offset(r.right - tp.width - 8, r.top + 8));
    }
  }

  @override
  bool shouldRepaint(_RecMarkPainter old) => false;
}

/// 录一段：[body] 做输入；之前摆好的由调用方做
Future<void> _recScene(String name, Future<void> Function() body, {int everyMs = 250}) async {
  if (!_recHookInstalled) {
    _recHookInstalled = true;
    SchedulerBinding.instance.addPersistentFrameCallback((_) => _rec?.onFrame(_now()));
  }
  OverlayEntry? entry;
  final ctx = _anyContextUnderNavigator();
  final overlay = ctx == null ? null : Overlay.maybeOf(ctx, rootOverlay: true);
  if (overlay != null) {
    entry = OverlayEntry(
      builder: (_) => IgnorePointer(child: CustomPaint(painter: _RecMarkPainter(_recMarks), size: Size.infinite)),
    );
    overlay.insert(entry);
  }
  _recMarks.value = const _RecMarkState();
  await frames(3);
  if (Platform.isAndroid) {
    // 主机开始 screenrecord 之后写 go；最多等 30 s
    final go = File('$_work/rec_go_$name');
    File('$_work/rec_ready_$name').writeAsStringSync('${DateTime.now().millisecondsSinceEpoch}');
    await waitFor(() => go.existsSync(), timeoutMs: 30000);
    await sleep(600);
  }
  final r = _rec = _Rec(name)..everyMs = everyMs;
  r.event('start');
  try {
    await body();
    await sleep(1200);
  } finally {
    r.event('end');
    _rec = null;
    entry?.remove();
    await r.save();
    out({'rec': name, 'shots': r._shots.length, 'events': r.events.length});
  }
}

BuildContext? _anyContextUnderNavigator() {
  BuildContext? found;
  void visit(Element e) {
    if (found != null) return;
    if (e.widget is InteractiveViewer) {
      found = e;
      return;
    }
    e.visitChildren(visit);
  }

  WidgetsBinding.instance.rootElement?.visitChildren(visit);
  return found;
}

/// 平移 [steps] 帧、每帧 [delta]（逻辑像素）
Future<void> _recPan(TransformationController tc, Offset delta, int steps) async {
  for (var i = 0; i < steps; i++) {
    tc.value = Matrix4.translationValues(delta.dx, delta.dy, 0) * tc.value;
    await frames(1);
  }
}

/// 点名的录屏段（1:1 已经摆好：[recenter] 回到中间的 1:1）
Future<void> runRec(TransformationController tc, Size vp, double oneToOne, Future<void> Function() recenter) async {
  _recPointer = (phase, pos) => _rec?.pointer(phase, pos);
  final docs = c.read(documentProvider.notifier);
  // 撤销 / 重做之后多久效果、蒙版提示换成这一步的文档上屏（M4：只量、只报）。后面 1.1 s 不再有输入
  final vpn = c.read(viewportRenderProvider.notifier);
  Future<void> undoRedo(String where) async {
    for (final what in const ['undo', 'undo', 'redo', 'redo']) {
      _rec?.begin(what);
      final t0 = _now();
      what == 'undo' ? docs.undo() : docs.redo();
      final target = c.read(debouncedDocumentProvider);
      int? te, tm;
      void check(ViewportRenderState s) {
        if (te == null && identical(s.shownDoc, target)) te = _now();
        if (tm == null && identical(_maskShownDoc(vpn, s), target)) tm = _now();
      }

      check(c.read(viewportRenderProvider));
      final sub = c.listen(viewportRenderProvider, (_, s) => check(s));
      await frames(1);
      _rec?.end(what);
      await sleep(1100);
      sub.close();
      out({
        'scenario': 'rec_undo_redo', 'where': where, 'what': what,
        'effectOnScreenMs': te == null ? null : _onScreenMs(t0, te!),
        'maskOnScreenMs': tm == null ? null : _onScreenMs(t0, tm!),
      });
    }
  }

  for (final name in _recScenes) {
    switch (name) {
      // 7d 手测第 3 条：1:1 拖渐变手柄
      case 'd3':
        await _recScene(name, () async => await s7Gradient('1to1_rec'), everyMs: 100);
      // 第 9 条：1:1 平移，新露出来的地方先整图后清晰
      case 'd9':
        await recenter();
        await _recScene(name, () async {
          for (final d in const [Offset(-8, 0), Offset(0, -8), Offset(8, 4)]) {
            _rec?.begin('pan');
            await _recPan(tc, d, 60);
            _rec?.end('pan');
            await sleep(1300);
          }
        }, everyMs: 100);
      // 第 10 条（和 M2）：涂抹中的提示跟着笔；连画几笔、停下，0.5 s 后蒙版提示变清晰
      case 'd10':
        await recenter();
        await _recScene(name, () async => await s7Multi(S7Tool.local, count: 6, suffix: '_rec'));
      // 第 12 条：撤销 / 重做，提示与画面同时变（1:1，再适应窗口）
      case 'd12':
        await recenter();
        await _recScene(name, () async {
          await s7Multi(S7Tool.local, count: 2, suffix: '_rec12');
          // 连画结束时收起了画笔工具（蒙版提示只在局部调整页显示）：撤销 / 重做时再拿起来
          final arm = await _armTool(S7Tool.local, localIndex: 1);
          await sleep(1500);
          await undoRedo('1to1');
          tc.value = Matrix4.identity();
          await sleep(1500);
          await undoRedo('fit');
          if (arm != null) _disarmTool(arm.toolBefore);
        }, everyMs: 100);
        await recenter();
      // 第 13 条：刚选中马上画（选中后 4 帧落笔）
      case 'd13':
        await recenter();
        await _recScene(name, () async => await s7Stroke(S7Tool.local, seconds: 2, span: 0.7, suffix: '_rec'));
      // 光标、修饰笔迹、取样处：局部画笔、仿制、污点修复各一笔（几何由 `"s7Geom"` 定：透视下看笔尖的形状）
      case 'cur':
        await recenter();
        await _recScene(name, () async {
          await s7Stroke(S7Tool.local, seconds: 1, span: 0.4, suffix: '_rec');
          await sleep(800);
          await s7Stroke(S7Tool.clone, seconds: 1, span: 0.4, suffix: '_rec');
          await sleep(800);
          await s7Stroke(S7Tool.spotHeal, seconds: 0.6, span: 0.2, suffix: '_rec');
        });
    }
    await sleep(1500);
  }
  _recPointer = null;
}
