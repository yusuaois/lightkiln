// The progress dialog of an HDR merge: the back button does not close it, it can be canceled, and
// it closes only its own layer.
import 'dart:async';
import 'dart:io';

import 'package:lightkiln/services/hdr/hdr_merge_job.dart';
import 'package:lightkiln/widgets/develop/hdr_merge_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// The test decides when it ends and how.
class _Job extends HdrMergeJob {
  _Job() : super(const ['a.jpg', 'b.jpg']);
  final done = Completer<File?>();
  @override
  Future<File?> run() => done.future;
  void at(double value, {bool cancellable = true, bool asks = false}) =>
      progress.value = (value: value, text: '$value', cancellable: cancellable, asks: asks);

  var wentOn = 0;
  @override
  void goOn() => wentOn++;
}

void main() {
  final nav = GlobalKey<NavigatorState>();
  late _Job job;

  /// Starts the merge and returns its result.
  Future<Future<File?>> start(WidgetTester tester) async {
    job = _Job();
    await tester.pumpWidget(MaterialApp(navigatorKey: nav, home: const Text('home')));
    final result = runHdrMerge(nav.currentState!.overlay!.context, job);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    return result;
  }

  void openPage(String name) => unawaited(nav.currentState!.push(MaterialPageRoute<void>(builder: (_) => Text(name))));

  testWidgets('progress advances; the back button does not close it; closes at the end', (tester) async {
    final result = await start(tester);
    job.at(0.4);
    await tester.pump();
    expect(find.text('0.4'), findsOneWidget);
    expect(tester.widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator)).value, 0.4);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);

    final file = File('x');
    job.done.complete(file);
    await tester.pumpAndSettle();
    expect(await result, same(file));
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('home'), findsOneWidget);
  });

  testWidgets('cancel: closes at once without waiting for the work to stop', (tester) async {
    final result = await start(tester);
    await tester.tap(find.byType(TextButton));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(job.cancel(), isTrue, reason: 'not stopped yet');

    // Another page is open when it stops.
    openPage('other');
    await tester.pumpAndSettle();
    job.done.complete(null);
    await tester.pumpAndSettle();
    expect(await result, isNull);
    expect(find.text('other'), findsOneWidget);
  });

  testWidgets('saving has started: the cancel button is disabled', (tester) async {
    final result = await start(tester);
    expect(tester.widget<TextButton>(find.byType(TextButton)).onPressed, isNotNull);
    job.at(0.9, cancellable: false);
    await tester.pump();
    expect(tester.widget<TextButton>(find.byType(TextButton)).onPressed, isNull);
    job.done.complete(null);
    await tester.pumpAndSettle();
    await result;
  });

  testWidgets('some photos cannot be aligned: stops and asks; continuing goes on, and canceling closes it', (tester) async {
    for (final goesOn in [true, false]) {
      final result = await start(tester);
      expect(find.byType(FilledButton), findsNothing);
      job.at(0.5, asks: true);
      await tester.pump();
      expect(find.text('0.5'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(find.widgetWithText(FilledButton, 'hdrMergeAnyway'), findsOneWidget);
      // The back button is not an answer.
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);

      await tester.tap(find.byType(goesOn ? FilledButton : TextButton));
      await tester.pumpAndSettle();
      expect(job.wentOn, goesOn ? 1 : 0);
      expect(find.byType(AlertDialog), goesOn ? findsOneWidget : findsNothing);
      if (goesOn) {
        job.at(0.6);
        await tester.pump();
        expect(find.byType(FilledButton), findsNothing);
        expect(find.byType(LinearProgressIndicator), findsOneWidget);
      }
      job.done.complete(null);
      await tester.pumpAndSettle();
      expect(await result, isNull);
      expect(find.byType(AlertDialog), findsNothing);
    }
  });

  testWidgets('another page open on top at the end: closes only its own layer', (tester) async {
    final result = await start(tester);
    openPage('other');
    await tester.pumpAndSettle();
    job.done.complete(File('x'));
    await tester.pumpAndSettle();
    await result;
    expect(find.text('other'), findsOneWidget);

    nav.currentState!.pop();
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('home'), findsOneWidget);
  });

  testWidgets('fails before its first frame: closes too, and the error is still thrown', (tester) async {
    job = _Job();
    await tester.pumpWidget(MaterialApp(navigatorKey: nav, home: const Text('home')));
    job.done.completeError(const HdrSizeMismatchException());
    await expectLater(
      runHdrMerge(nav.currentState!.overlay!.context, job),
      throwsA(isA<HdrSizeMismatchException>()),
    );
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('home'), findsOneWidget);
  });
}
