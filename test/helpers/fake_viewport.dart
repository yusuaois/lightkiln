// 假的预览区调度（阶段 7b）：局部调整的 overlay 把涂抹中的一笔交给 `ViewportRenderNotifier` 的 live* 接口，
// 控件测试里没有真的渲染——这个替身只把调用记下来，并让测试自己摆「实时的蒙版提示」。
// 用法：`viewportRenderProvider.overrideWith(FakeViewport.new)`，再 `FakeViewport.of(container)`。

import 'dart:ui' as ui;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/state/providers.dart';

class FakeViewport extends ViewportRenderNotifier {
  static FakeViewport of(ProviderContainer c) => c.read(viewportRenderProvider.notifier) as FakeViewport;

  /// 按顺序记下的调用：arm / disarm / start / update / commit / cancel / rejected / maskAdopted
  final log = <String>[];

  /// 最近一次 [liveArm] 报的（null = 画笔工具收起来了）和报了几次
  LiveBrushIntent? armed;
  Object? armOwner;
  int arms = 0;

  /// 每一笔：落笔时的意图、交上来的各个版本、怎么结束的
  final strokes = <FakeLiveStroke>[];
  FakeLiveStroke? _current;

  /// [liveCommit] 被调用时文档是什么（应该还没有这一笔：先告诉预览区，再提交）
  EditDocument? Function()? docNow;

  int maskAdopted = 0;

  @override
  ViewportRenderState build() => const ViewportRenderState();

  @override
  void liveArm(LiveBrushIntent? intent, {Object? owner}) {
    log.add(intent == null ? 'arm:null' : 'arm');
    armed = intent;
    armOwner = intent == null ? null : owner;
    arms++;
  }

  @override
  void liveDisarm(Object owner) {
    log.add('disarm');
    if (identical(armOwner, owner)) {
      armed = null;
      armOwner = null;
    }
  }

  @override
  BrushStrokePlacement liveStart(LiveBrushIntent intent) {
    log.add('start');
    strokes.add(_current = FakeLiveStroke(intent));
    return intent.placement;
  }

  @override
  void liveUpdate(Stroke stroke, {List<ui.Offset>? display, double? displayWidth}) {
    log.add('update');
    _current?.updates.add(stroke);
    _current?.displays.add(display);
    _current?.displayWidths.add(displayWidth);
  }

  @override
  void liveCommit(Stroke stroke) {
    log.add('commit');
    _current
      ?..committed = stroke
      ..docAtCommit = docNow?.call();
    _current = null;
  }

  @override
  void liveCancel() {
    log.add('cancel');
    _current?.cancelled = true;
    _current = null;
  }

  @override
  void liveCancelCommitted() {
    log.add('rejected');
    if (strokes.isNotEmpty) strokes.last.rejected = true;
  }

  @override
  void liveMaskAdopted() {
    log.add('maskAdopted');
    maskAdopted++;
  }

  /// 摆上实时的蒙版提示（实时会话交出来的那一张）；null = 没有
  void showMask(ui.Image? image, NodeId? local) =>
      state = ViewportRenderState(liveMask: image, liveMaskLocal: image == null ? null : local);
}

class FakeLiveStroke {
  /// 每次 liveUpdate 交上来的显示坐标的点、笔在显示坐标里的直径（笔迹，7b 第四段）
  final displays = <List<ui.Offset>?>[];
  final displayWidths = <double?>[];

  FakeLiveStroke(this.intent);
  final LiveBrushIntent intent;
  final updates = <Stroke>[];
  Stroke? committed;
  EditDocument? docAtCommit;
  bool cancelled = false;
  bool rejected = false;
}
