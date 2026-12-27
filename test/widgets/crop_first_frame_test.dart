// Opening the crop editor shows the picture of the main preview, in the place of the crop frame,
// until the editor has rendered its own.
import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/models/crop_params.dart';
import 'package:lightkiln/core/models/v1_document_interop.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/develop_harness.dart';
import '../helpers/translations.dart';

class _Shown extends ViewportRenderNotifier {
  _Shown(this.base);
  final ui.Image base;

  @override
  ViewportRenderState build() => ViewportRenderState(base: base);

  @override
  void attachBase() {}

  @override
  void detachBase() {}
}

void main() {
  setUp(() => loadTranslations('zh-CN'));

  for (final (name, crop) in const [
    ('uncropped', CropParams.identity),
    ('cropped', CropParams(x: 0.1, y: 0.3, width: 0.6, height: 0.5)),
    (
      'turned, straightened and flipped',
      CropParams(x: 0.1, y: 0.3, width: 0.6, height: 0.5, orientation: 1, straighten: 4, flipH: true),
    ),
  ]) {
    testWidgets(name, (tester) async {
      late ui.Image base;
      await tester.runAsync(() async {
        final done = Completer<ui.Image>();
        ui.decodeImageFromPixels(Uint8List(12 * 8 * 4), 12, 8, ui.PixelFormat.rgba8888, done.complete);
        base = await done.future;
      });
      addTearDown(base.dispose);
      const source = SourceInfo(6000, 4000);
      final h = await DevelopHarness.pump(tester, source: source, viewport: () => _Shown(base));
      h.c.read(documentProvider.notifier).apply(
        (d) => d.copyWith(geometry: d.geometry.withCropParams(crop)),
        labelKeys: const ['crop'],
      );
      await h.settle();
      await tester.tap(find.byTooltip('裁剪'));
      await h.settle();

      final photo = tester.getRect(cropPhoto);
      final shown = tester.renderObject<RenderBox>(
        find.byWidgetPredicate((w) => w is RawImage && identical(w.image, base)),
      );
      final from = shown.localToGlobal(Offset.zero), to = shown.localToGlobal(shown.size.bottomRight(Offset.zero));
      final draft = h.c.read(cropDraftProvider);
      expect(from.dx, closeTo(photo.left + draft.x * photo.width, 1));
      expect(from.dy, closeTo(photo.top + draft.y * photo.height, 1));
      expect(to.dx, closeTo(photo.left + (draft.x + draft.width) * photo.width, 1));
      expect(to.dy, closeTo(photo.top + (draft.y + draft.height) * photo.height, 1));
      await h.finish();
    });
  }
}
