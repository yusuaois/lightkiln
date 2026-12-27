// When the app switches to a new tethered photo: normally at once; not while cropping or when the
// filter hides it; and with the hand down, a moment after it is lifted. Document, photo list and
// scheduler are real, the photos have fake content.
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/models/crop_params.dart';
import 'package:lightkiln/core/models/tethered_shot.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';

import 'helpers/log_lines.dart';

const _grid = SourceInfo(600, 400);

/// Records which photos were asked for automatic suggestions.
class _AutoAI extends AIAutoNotifier {
  final asked = <String>[];

  @override
  AIAutoState build() => const AIAutoState();

  @override
  Future<void> onNewShotArrived(String shotPath) async => asked.add(shotPath);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late ProviderContainer c;
  late _AutoAI ai;
  late List<EditNoticeKind> notices;
  late List<String> thumbnails;
  late List<String?> visited;

  Future<void> build({ImportMode mode = ImportMode.all}) async {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    final delay = RenderScheduler.handsOffDelay;
    RenderScheduler.handsOffDelay = const Duration(milliseconds: 150);
    dir = await Directory.systemTemp.createTemp('lightkiln_new_shot_');
    ai = _AutoAI();
    thumbnails = [];
    TetheredShot.debugThumbnailGate = (path, _) async => thumbnails.add(p.basename(path));
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
        aiAutoNotifierProvider.overrideWith(() => ai),
        importModeProvider.overrideWithBuild((_, _) => mode),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    c.listen(cropEditModeProvider, (_, _) {});
    c.listen(aiAutoNotifierProvider, (_, _) {});
    visited = [];
    c.listen(activeShotPathProvider, (_, next) => visited.add(next == null ? null : p.basename(next)));
    notices = [];
    final sub = EditNotices.stream.listen((n) => notices.add(n.kind));
    addTearDown(() async {
      RenderScheduler.handsOffDelay = delay;
      TetheredShot.debugThumbnailGate = null;
      SourceProbe.debugOverride = null;
      await sub.cancel();
      await pumpEventQueue();
      c.dispose();
      await dir.delete(recursive: true);
    });
  }

  ShotsNotifier shots() => c.read(shotsNotifierProvider.notifier);
  RenderScheduler scheduler() => c.read(renderSchedulerProvider);
  String? active() => switch (c.read(activeShotPathProvider)) {
    null => null,
    final path => p.basename(path),
  };
  String photo(String name) {
    final path = p.join(dir.path, name);
    File(path).writeAsBytesSync([0, 1, 2, 3]);
    return path;
  }

  void select(String name) => c.read(selectShotProvider)(shots().shotByPath(p.join(dir.path, name))!);

  /// Lists these photos with the first one active, the hand lifted long ago.
  Future<void> start(List<String> names) async {
    await shots().addFiles([for (final n in names) photo(n)]);
    expect(active(), names.first);
    thumbnails.clear();
    visited.clear();
  }

  /// A photo arrives from the camera. Waits until it is listed and its thumbnail read, not until
  /// the switch. Returns the future of [ShotsNotifier.onNewShot].
  Future<({Future<void> done})> arrive(String name) async {
    final done = shots().onNewShot(File(photo(name)));
    while (!thumbnails.contains(name)) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    return (done: done);
  }

  Future<void> handsOffDelay() => Future<void>.delayed(RenderScheduler.handsOffDelay + const Duration(milliseconds: 100));

  test('normally switches at once and asks for suggestions for the new photo', () async {
    await build();
    await start(['a.jpg']);
    await shots().onNewShot(File(photo('b.jpg')));
    expect(active(), 'b.jpg');
    expect(ai.asked.map(p.basename), ['b.jpg']);
  });

  test('with no photo open, switches even if the filter hides it', () async {
    await build();
    c.read(shotFilterProvider.notifier).setFlag(FlagFilter.pickOnly);
    await shots().onNewShot(File(photo('a.jpg')));
    expect(active(), 'a.jpg');
    expect(notices, isEmpty);
  });

  test('while cropping, stays on the photo with its draft and does not switch afterwards either', () async {
    await build();
    await start(['a.jpg']);
    const draft = CropParams(x: 0.25, width: 0.5);
    c.read(cropDraftProvider.notifier).reset(draft);
    c.read(cropEditModeProvider.notifier).set(true);
    await shots().onNewShot(File(photo('b.jpg')));
    expect(active(), 'a.jpg');
    expect(c.read(cropEditModeProvider), isTrue);
    expect(c.read(cropDraftProvider), draft);
    expect(shots().state.map((s) => s.filename), ['a.jpg', 'b.jpg']);
    c.read(cropEditModeProvider.notifier).set(false);
    await handsOffDelay();
    expect(active(), 'a.jpg');
    expect(ai.asked, isEmpty);
  });

  test('hidden by the filter: stays on the photo and tells so once per filter', () async {
    await build();
    await start(['a.jpg']);
    c.read(shotFilterProvider.notifier).setFlag(FlagFilter.pickOnly);
    await shots().onNewShot(File(photo('b.jpg')));
    await pumpEventQueue();
    expect(active(), 'a.jpg');
    expect(notices, [EditNoticeKind.newShotHidden]);
    await shots().onNewShot(File(photo('c.jpg')));
    await pumpEventQueue();
    expect(notices, hasLength(1));
    c.read(shotFilterProvider.notifier).setMinRating(2);
    await shots().onNewShot(File(photo('d.jpg')));
    await pumpEventQueue();
    expect(active(), 'a.jpg');
    expect(notices, hasLength(2));
    expect(ai.asked, isEmpty);
    // The same when a photo that is already listed arrives again.
    c.read(shotFilterProvider.notifier).setMinRating(0);
    await shots().onNewShot(File(photo('b.jpg')));
    expect(active(), 'a.jpg');
  });

  group('hand down', () {
    late Future<void> first;

    setUp(() async {
      await build();
      await start(['a.jpg', 'x.jpg']);
      scheduler().interactionBegan();
      first = (await arrive('b.jpg')).done;
    });

    test('two photos arrive: thumbnails are read at once; a moment after the lift the later one opens, and only it is asked for suggestions', () async {
      final second = (await arrive('c.jpg')).done;
      expect(thumbnails, ['b.jpg', 'c.jpg']);
      await handsOffDelay();
      expect(active(), 'a.jpg');
      scheduler().interactionEnded();
      await pumpEventQueue();
      expect(active(), 'a.jpg');
      await Future.wait([first, second]);
      expect(active(), 'c.jpg');
      expect(visited, ['c.jpg']);
      expect(ai.asked.map(p.basename), ['c.jpg']);
    });

    test('pressed again too soon after the lift: keeps waiting', () async {
      scheduler().interactionEnded();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      scheduler().interactionBegan();
      await handsOffDelay();
      expect(active(), 'a.jpg');
      scheduler().interactionEnded();
      await first;
      expect(active(), 'b.jpg');
    });

    test('a photo that arrives right after the lift waits too', () async {
      scheduler().interactionEnded();
      final second = (await arrive('c.jpg')).done;
      expect(active(), 'a.jpg');
      await Future.wait([first, second]);
      expect(active(), 'c.jpg');
    });

    for (final (name, change, left) in <(String, void Function(), String?)>[
      ('the crop is opened', () => c.read(cropEditModeProvider.notifier).set(true), 'a.jpg'),
      ('the list is cleared', () => shots().clear(), 'a.jpg'),
      ('the filter is changed and hides it', () => c.read(shotFilterProvider.notifier).setFlag(FlagFilter.pickOnly), 'a.jpg'),
      ('another photo is tapped', () => select('x.jpg'), 'x.jpg'),
      ('another photo is tapped and then the first one again', () => ['x.jpg', 'a.jpg'].forEach(select), 'a.jpg'),
    ]) {
      test('no switch when $name while waiting', () async {
        change();
        scheduler().interactionEnded();
        await first;
        await pumpEventQueue();
        expect(active(), left);
        expect(ai.asked, isEmpty);
      });
    }

    test('importing a photo while waiting switches to the imported one', () async {
      await shots().addFiles([photo('i.jpg')]);
      expect(active(), 'a.jpg');
      scheduler().interactionEnded();
      await first;
      await pumpEventQueue();
      expect(active(), 'i.jpg');
      expect(visited, ['i.jpg']);
      expect(ai.asked, isEmpty);
    });
  });

  test('an import switches even while cropping and closes the crop', () async {
    await build();
    await start(['a.jpg']);
    c.read(cropEditModeProvider.notifier).set(true);
    await shots().addFiles([photo('i.jpg')]);
    expect(active(), 'i.jpg');
    expect(c.read(cropEditModeProvider), isFalse);
  });

  test('"RAW first" with the JPG active, hand down and cropping: its RAW opens at once, with no other photo in between', () async {
    await build(mode: ImportMode.rawPriority);
    await start(['a.jpg', 'x.jpg']);
    c.read(shotFilterProvider.notifier).setFlag(FlagFilter.pickOnly);
    c.read(cropEditModeProvider.notifier).set(true);
    scheduler().interactionBegan();
    await shots().onNewShot(File(photo('a.nef')));
    expect(visited, ['a.nef']);
    expect(c.read(cropEditModeProvider), isFalse);
    expect(ai.asked.map(p.basename), ['a.nef']);
    scheduler().interactionEnded();
  });

  test('the log tells which photos came in and why others were left out', () async {
    Future<List<String>> arriving(List<String> names) async {
      final lines = await logLines(() async {
        for (final name in names) {
          await shots().onNewShot(File(photo(name)));
        }
      });
      return [
        for (final line in lines)
          if (line.startsWith('[Tether]')) line,
      ];
    }

    await build(mode: ImportMode.rawPriority);
    expect(await arriving(['a.nef', 'a.jpg', 'notes.txt']), [
      startsWith('[Tether] new photo "a.nef"'),
      '[Tether] left out "a.jpg": its RAW file is listed',
      '[Tether] left out "notes.txt": not a supported photo',
    ]);
    c.read(importModeProvider.notifier).set(ImportMode.rawOnly);
    expect(await arriving(['b.jpg', 'b.nef']), [
      '[Tether] left out "b.jpg": only RAW files are wanted',
      startsWith('[Tether] new photo "b.nef", cannot read its thumbnail: '),
    ]);
  });

  // A test with a fake clock fails when a timer is still pending at its end.
  testWidgets('a lift with nobody waiting leaves no timer; one is set only when someone waits', (tester) async {
    final s = RenderScheduler();
    expect(s.handsOff(), isNull);
    s
      ..interactionBegan()
      ..interactionEnded()
      ..handleDragBegan()
      ..handleDragEnded()
      ..setDragging(true)
      ..setDragging(false);
    expect(tester.binding.transientCallbackCount, 0);
    var done = false;
    s.handleDragBegan();
    unawaited(s.handsOff()!.then((_) => done = true));
    await tester.pump(const Duration(seconds: 5));
    expect(done, isFalse);
    s.handleDragEnded();
    await tester.pump(RenderScheduler.handsOffDelay - const Duration(milliseconds: 100));
    expect(done, isFalse);
    await tester.pump(const Duration(milliseconds: 100));
    expect(done, isTrue);
    // Disposed while waiting: the timer is canceled.
    unawaited(s.handsOff() ?? SynchronousFuture<void>(null));
    s.dispose();
  });
}
