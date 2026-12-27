// Landscape hides the system bars, portrait shows them again.
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/develop_harness.dart';
import '../helpers/translations.dart';

void main() {
  setUp(() => loadTranslations('zh-CN'));

  testWidgets('turning to landscape and back', (tester) async {
    // As on Android: edgeToEdge only draws the app behind the bars and does not show hidden ones.
    var hidden = false, behind = false;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      switch (call.method) {
        case 'SystemChrome.setEnabledSystemUIMode':
          behind = true;
          if (call.arguments != '${SystemUiMode.edgeToEdge}') hidden = true;
        case 'SystemChrome.setEnabledSystemUIOverlays':
          behind = false;
          hidden = (call.arguments as List).length < SystemUiOverlay.values.length;
      }
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));

    const portrait = Size(412, 915);
    final h = await DevelopHarness.pump(tester, size: portrait);
    Future<void> turn(Size size) async {
      tester.view.physicalSize = size * tester.view.devicePixelRatio;
      await h.settle();
    }

    for (var i = 0; i < 2; i++) {
      await turn(portrait.flipped);
      expect((hidden, behind), (true, true));
      await turn(portrait);
      expect((hidden, behind), (false, true));
    }
    await h.finish();
  });
}
