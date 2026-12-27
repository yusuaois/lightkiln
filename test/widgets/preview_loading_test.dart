// Switching photos clears the preview until the next photo is decoded. A progress ring shows that
// it is loading, but not when it takes only a moment.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/preview/preview_area.dart';

import '../helpers/develop_harness.dart';

void main() {
  testWidgets('a progress ring while the next photo loads, after a moment', (tester) async {
    final h = await DevelopHarness.pump(tester);
    final ring = find.descendant(of: find.byType(PreviewArea), matching: find.byType(CircularProgressIndicator));
    double opacity() => tester.widget<Opacity>(find.ancestor(of: ring, matching: find.byType(Opacity)).first).opacity;
    void show(AsyncValue<DecodedImageState?> image) {
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      h.c.read(imageNotifierProvider.notifier).state = image;
    }

    final photo = h.c.read(imageNotifierProvider);
    expect(ring, findsNothing);

    show(const AsyncLoading());
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(opacity(), 0);
    await tester.pump(const Duration(milliseconds: 200));
    expect(opacity(), 1);

    show(photo);
    await tester.pump();
    expect(ring, findsNothing);
    await h.finish();
  });
}
