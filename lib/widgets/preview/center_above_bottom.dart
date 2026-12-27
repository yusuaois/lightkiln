import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// [center] 在正中，[bottom] 贴着下边。[bottom] 出现、收起时 [center] 不动；高度不够、两个要叠上时 [center] 往上让。
/// 连着放也放不下时比最小高度高，要放在能滚动的里面
class CenterAboveBottom extends MultiChildRenderObjectWidget {
  CenterAboveBottom({super.key, required Widget center, required Widget bottom}) : super(children: [center, bottom]);

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderCenterAboveBottom();
}

class _ParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderCenterAboveBottom extends RenderBox
    with ContainerRenderObjectMixin<RenderBox, _ParentData>, RenderBoxContainerDefaultsMixin<RenderBox, _ParentData> {
  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _ParentData) child.parentData = _ParentData();
  }

  @override
  void performLayout() {
    final center = firstChild!, bottom = lastChild!;
    final loose = BoxConstraints(maxWidth: constraints.maxWidth);
    center.layout(loose, parentUsesSize: true);
    bottom.layout(loose, parentUsesSize: true);
    size = constraints.constrain(Size(constraints.maxWidth, center.size.height + bottom.size.height));

    final free = size.height - center.size.height;
    void place(RenderBox child, double top) =>
        (child.parentData! as _ParentData).offset = Offset((size.width - child.size.width) / 2, top);
    place(center, math.min(free / 2, free - bottom.size.height));
    place(bottom, size.height - bottom.size.height);
  }

  @override
  void paint(PaintingContext context, Offset offset) => defaultPaint(context, offset);

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);
}
