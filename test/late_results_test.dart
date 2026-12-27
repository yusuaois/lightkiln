// A result goes only to the photo its action was started on and is dropped when the photo has
// changed meanwhile. On a change the document comes first and the image later, and nothing is
// written in between either.
//
// The photo list, documents and smart select are real. The test provides the image and decides when
// the file changes over.

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/services/ai/ai_color_service.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/services/local/canonical_guide.dart';
import 'package:e4pix/services/local/segmentation_service.dart';
import 'package:e4pix/services/local/smart_region_service.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/develop/develop_misc_widgets.dart';

import 'helpers/doc_v2_samples.dart';
import 'helpers/render_helpers.dart';
import 'helpers/translations.dart';

const _w = 96, _h = 64;
const _grid = SourceInfo(_w, _h);
const _local = NodeId('l_same');

/// The file changes over once the LUT is read. The test decides when ([arrive]).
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
    dir = Directory.systemTemp.createTempSync('e4pix_late_results_');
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

  group('智能选区、主体选择', () {
    Future<bool> wand(WidgetRef ref) =>
        SmartRegionService.compute(ref, localId: _local, seed: const ui.Offset(0.5, 0.5));

    testWidgets('还没算完就换了照片：两张都不变', (tester) async {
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

    testWidgets('没有换：写到这一张上', (tester) async {
      final ref = await widgetRef(tester);
      await tester.runAsync(() async {
        await import();
        final other = docOf(b);
        expect(await wand(ref), isTrue);
        expect(docOf(a)!.locals.single.components.single, isA<RasterComponent>());
        expect(docOf(b), other);
      });
    });

    testWidgets('文档换过来了、图还是前一张的：当作还没有图，两张都不变', (tester) async {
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

    testWidgets('主体选择：写之前核对是不是同一张', (tester) async {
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
  });

  group('AI 建议', () {
    final suggestion = AIColorSuggestion(reasoning: 'r', mood: 'm', raw: {'exposure': 0.5});
    _AutoAI ai() => c.read(aiAutoNotifierProvider.notifier) as _AutoAI;

    testWidgets('自动的：换到别的照片，横幅不出现，也应用不上；换回来还在，写到那一张上', (tester) async {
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

    test('手动的：对话框开着时换了照片，不写', () async {
      await import();
      final before = docOf(b);
      select(b);
      expect(ai().applyTo(a, suggestion), isFalse);
      expect([docOf(a)!.develop.exposure, docOf(b)], [0, before]);
      expect(ai().applyTo(b, suggestion), isTrue);
      expect(docOf(b)!.develop.exposure, 0.5);
    });
  });

  group('只导出当前这一张', () {
    void expose(String path, double v) {
      open(path);
      c.read(documentProvider.notifier).apply((d) => d.copyWith(develop: d.develop.copyWith(exposure: v)));
    }

    test('文档换过来了、文件还没有：文件和编辑是同一张的', () async {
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

    test('那个文件刚被 RAW 顶掉、不在列表里了：没有任务', () async {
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
