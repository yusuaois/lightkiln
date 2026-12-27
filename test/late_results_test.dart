// A result goes only to the photo its action was started on and is dropped when the photo has
// changed meanwhile. On a change the document comes first and the image later, and nothing is
// written in between either.
//
// The photo list, documents and smart select are real. The test provides the image and decides when
// the file changes over.

import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/services/ai/ai_color_service.dart';
import 'package:lightkiln/services/ai/ai_input_renderer.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/services/local/canonical_guide.dart';
import 'package:lightkiln/services/local/sam_session.dart';
import 'package:lightkiln/services/local/segmentation_service.dart';
import 'package:lightkiln/services/local/smart_region_service.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/develop_misc_widgets.dart';

import 'helpers/doc_v2_samples.dart';
import 'helpers/log_lines.dart';
import 'helpers/render_helpers.dart';
import 'helpers/translations.dart';

const _w = 96, _h = 64;
const _grid = SourceInfo(_w, _h);
const _local = NodeId('l_same');

/// Keeps the file on the previous photo after the document has changed, until [arrive].
class _File extends ActiveFilePathNotifier {
  String? _next;

  @override
  Future<void> set(String? newPath) async => _next = newPath;
  void arrive() => state = _next;
}

class _Image extends ImageNotifier {
  @override
  Future<DecodedImageState?> build() async => null;

  void show(String path, ui.Image image) => state = AsyncData(
    DecodedImageState(
      path: path,
      uiImage: image,
      width: image.width,
      height: image.height,
      bitsPerChannel: 8,
      decodeTime: Duration.zero,
      convertTime: Duration.zero,
    ),
  );
}

class _AutoAI extends AIAutoNotifier {
  @override
  AIAutoState build() => const AIAutoState();

  void suggest(String path, AIColorSuggestion s) =>
      state = state.copyWith(pendingShotPath: path, pendingSuggestion: s);
}

/// A provider that never answers. Its request fails once it is aborted, as on a real connection.
class _Waiting extends http.BaseClient {
  int requests = 0;
  bool aborted = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    requests++;
    final answer = Completer<http.StreamedResponse>();
    if (request case http.Abortable(:final abortTrigger?)) {
      abortTrigger.whenComplete(() {
        aborted = true;
        answer.completeError(http.RequestAbortedException(request.url));
      });
    }
    return answer.future;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ShaderRegistry shaders;
  late ui.Image imageA, imageB;
  late Directory dir;
  late ProviderContainer c;
  late String a, b;

  setUpAll(() async {
    loadTranslations('zh-CN');
    shaders = await loadShaderRegistry();
    imageA = await photoLikeSource(_w, _h, seed: 3);
    imageB = await photoLikeSource(_w, _h, seed: 9);
  });

  tearDownAll(() {
    imageA.dispose();
    imageB.dispose();
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('lightkiln_late_results_');
    String photo(String name) => (File(p.join(dir.path, name))..writeAsBytesSync([0, 1, 2, 3])).path;
    a = photo('a.jpg');
    b = photo('b.jpg');
    c = ProviderContainer(
      overrides: [
        shaderRegistryProvider.overrideWith((ref) => shaders),
        activeFilePathProvider.overrideWith(_File.new),
        imageNotifierProvider.overrideWith(_Image.new),
        aiAutoNotifierProvider.overrideWith(_AutoAI.new),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    addTearDown(() {
      c.dispose();
      SourceProbe.debugOverride = null;
      dir.deleteSync(recursive: true);
    });
  });

  ShotsNotifier shots() => c.read(shotsNotifierProvider.notifier);
  EditDocument? docOf(String path) => shots().shotByPath(path)!.document;
  void select(String path) => c.read(selectShotProvider)(shots().shotByPath(path)!);

  /// Switches to [path], with its image.
  void open(String path) {
    select(path);
    (c.read(activeFilePathProvider.notifier) as _File).arrive();
    (c.read(imageNotifierProvider.notifier) as _Image).show(path, path == a ? imageA : imageB);
  }

  /// Two photos whose local adjustments share ids, as after a batch sync. Photo a is active, with
  /// its own image.
  Future<void> import() async {
    await c.read(shaderRegistryProvider.future);
    await c.read(imageNotifierProvider.future);
    await shots().addFiles([a, b]);
    for (final path in [b, a]) {
      open(path);
      c.read(documentProvider.notifier).apply(
        (d) => d.copyWith(locals: [localOf(_local.value, const [], const {'exposure': 0.4})]),
      );
    }
    expect([docOf(a)!.locals.single.id, docOf(b)!.locals.single.id], [_local, _local]);
  }

  Future<WidgetRef> widgetRef(WidgetTester tester) async {
    late WidgetRef captured;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: Consumer(
          builder: (_, ref, _) {
            captured = ref;
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    return captured;
  }

  group('smart select and subject', () {
    Future<bool> wand(WidgetRef ref) =>
        SmartRegionService.compute(ref, localId: _local, seed: const ui.Offset(0.5, 0.5));

    testWidgets('the photo changes before the result: both stay unchanged', (tester) async {
      final ref = await widgetRef(tester);
      await tester.runAsync(() async {
        await import();
        final before = [docOf(a), docOf(b)];
        final done = wand(ref);
        select(b);
        expect(await done, isFalse);
        expect([docOf(a), docOf(b)], before);
        expect(c.read(documentProvider).doc, before[1]);
      });
    });

    testWidgets('no change: written to this photo', (tester) async {
      final ref = await widgetRef(tester);
      await tester.runAsync(() async {
        await import();
        final other = docOf(b);
        expect(await wand(ref), isTrue);
        expect(docOf(a)!.locals.single.components.single, isA<RasterComponent>());
        expect(docOf(b), other);
      });
    });

    testWidgets('the document has changed but the image is still the previous one: treated as no image, and both stay unchanged', (tester) async {
      final ref = await widgetRef(tester);
      await tester.runAsync(() async {
        await import();
        select(b);
        final before = [docOf(a), docOf(b)];
        expect(await wand(ref), isFalse);
        expect([docOf(a), docOf(b)], before);
        for (final purpose in [DocPurpose.samGuide, DocPurpose.smartRegionGuide]) {
          expect(await CanonicalGuide.render(ref, before[1]!, purpose), isNull);
        }
      });
    });

    testWidgets('subject: checks that it is the same photo before writing', (tester) async {
      final ref = await widgetRef(tester);
      await tester.runAsync(() async {
        await import();
        final mask = halfRaster('c_sam', _grid);
        select(b);
        final before = [docOf(a), docOf(b)];
        expect(SegmentationService.write(ref, a, _local, mask), SegmentationResult.photoChanged);
        expect([docOf(a), docOf(b)], before);
        expect(SegmentationService.write(ref, b, _local, mask), SegmentationResult.ok);
        expect(docOf(b)!.locals.single.components.single, isA<RasterComponent>());
        expect(docOf(a), before[0]);
      });
    });

    testWidgets('the log says how each selection ended', (tester) async {
      final ref = await widgetRef(tester);
      await tester.runAsync(() async {
        await import();
        final lines = await logLines(() async {
          await wand(ref);
          final changed = wand(ref);
          select(b);
          await changed;
          await wand(ref);
          await SegmentationService.compute(ref, localId: _local, seed: const ui.Offset(0.5, 0.5), negative: true);
        });
        final modelLoaded = await SamSession.instance.ensureLoaded();
        expect(lines.where((line) => line.startsWith('[SmartRegion]') || line.startsWith('[Segmentation]')), [
          startsWith('[SmartRegion] started: tolerance 0.'),
          matches(RegExp(r'^\[SmartRegion\] done in \d.\d s \(render \d+ ms, select \d+ ms\), \d+x\d+$')),
          startsWith('[SmartRegion] started: '),
          startsWith('[SmartRegion] cancelled in select after '),
          startsWith('[SmartRegion] started: '),
          matches(RegExp(r'^\[SmartRegion\] failed in render .*: there is no picture yet$')),
          startsWith('[Segmentation] started: point 1, negative, '),
          matches(
            RegExp(
              '^\\[Segmentation\\] failed in ${modelLoaded ? 'render .*: there is no picture yet' : 'load .*: the model is not available'}\$',
            ),
          ),
        ]);
      });
    });
  });

  group('AI suggestion', () {
    final suggestion = AIColorSuggestion(reasoning: 'r', mood: 'm', raw: {'exposure': 0.5});
    _AutoAI ai() => c.read(aiAutoNotifierProvider.notifier) as _AutoAI;

    testWidgets('automatic: on another photo the banner is hidden and cannot be applied; back on the photo it is there and is written to it', (tester) async {
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: c,
          child: const MaterialApp(home: Scaffold(body: AIBanner())),
        ),
      );
      await tester.runAsync(import);
      final banner = find.byIcon(Icons.auto_awesome);
      ai().suggest(a, suggestion);
      await tester.pump();
      expect(banner, findsOneWidget);

      select(b);
      await tester.pump();
      expect(banner, findsNothing);
      final before = [docOf(a), docOf(b)];
      ai().applyPending();
      expect([docOf(a), docOf(b)], before);

      select(a);
      await tester.pump();
      expect(banner, findsOneWidget);
      await tester.tap(banner);
      await tester.pump();
      expect([docOf(a)!.develop.exposure, docOf(b)], [0.5, before[1]]);
      expect(banner, findsNothing);
    });

    test('automatic: the request ends when another photo becomes the current one, which then gets its own, and when switched off', () async {
      SharedPreferences.setMockInitialValues({'sidecar_enabled': false, 'ai_key_anthropic': 'k'});
      const paths = MethodChannel('plugins.flutter.io/path_provider');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(paths, (_) async => dir.path);
      addTearDown(() => messenger.setMockMethodCallHandler(paths, null));
      await import();
      final client = _Waiting();
      Future<void> until(bool Function() reached) async {
        while (!reached()) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      }

      await http.runWithClient(() async {
        await ai().setEnabled(true);
        await c.read(importModeProvider.notifier).set(ImportMode.all);
        final first = ai().requestNow();
        await until(() => client.requests == 1);
        expect([client.aborted, c.read(aiAutoNotifierProvider).inProgress], [false, true]);

        // A new shot is shown and then reported, as in a tethered session.
        open(b);
        ai().onNewShotArrived(b);
        await first;
        expect(client.aborted, isTrue);
        await until(() => client.requests == 2);

        client.aborted = false;
        await ai().setEnabled(false);
        await until(() => !c.read(aiAutoNotifierProvider).inProgress);
        expect(client.aborted, isTrue);
      }, () => client);
    });

    test('manual: a sharper picture that replaces the one the dialog was opened with is used, also when it comes while rendering', () async {
      const paths = MethodChannel('plugins.flutter.io/path_provider');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(paths, (_) async => dir.path);
      addTearDown(() => messenger.setMockMethodCallHandler(paths, null));
      await import();
      final images = c.read(imageNotifierProvider.notifier) as _Image;
      final first = imageA.clone();
      images.show(a, first);
      final doc = docOf(a)!;
      File(await ai().renderInput(a, doc)).deleteSync();

      images.show(a, imageB);
      first.dispose();
      File(await ai().renderInput(a, doc)).deleteSync();

      final replaced = imageA.clone();
      final rendering = AIInputRenderer.renderToTempFile(shaders, sourceImage: replaced, params: doc);
      replaced.dispose();
      expect(File(await rendering).lengthSync(), greaterThan(0));

      open(b);
      await expectLater(ai().renderInput(a, doc), throwsA(isA<AIException>()));
    });

    test('manual: nothing is written when the photo changes while the dialog is open', () async {
      await import();
      final before = docOf(b);
      select(b);
      expect(ai().applyTo(a, suggestion), isFalse);
      expect([docOf(a)!.develop.exposure, docOf(b)], [0, before]);
      expect(ai().applyTo(b, suggestion), isTrue);
      expect(docOf(b)!.develop.exposure, 0.5);
    });
  });

  group('exporting only the active photo', () {
    void expose(String path, double v) {
      open(path);
      c.read(documentProvider.notifier).apply((d) => d.copyWith(develop: d.develop.copyWith(exposure: v)));
    }

    test('the document has changed but the file has not: file and edits are of the same photo', () async {
      await import();
      expose(b, 0.7);
      expose(a, 0.3);
      select(b);
      final task = c.read(exportTasksProvider).single;
      expect([task.path, task.document?.develop.exposure], [a, 0.3]);
      (c.read(activeFilePathProvider.notifier) as _File).arrive();
      final next = c.read(exportTasksProvider).single;
      expect([next.path, next.document?.develop.exposure], [b, 0.7]);
    });

    test('the file has just been replaced by its RAW and left the list: no job', () async {
      await import();
      expose(a, 0.3);
      c.read(importModeProvider.notifier).set(ImportMode.rawPriority);
      final raw = (File(p.join(dir.path, 'a.arw'))..writeAsBytesSync([0, 1, 2, 3])).path;
      await shots().onNewShot(File(raw));
      expect([c.read(activeShotPathProvider), c.read(activeFilePathProvider)], [raw, a]);
      expect(c.read(exportTasksProvider), isEmpty);
    });
  });
}
