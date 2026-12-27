// Transactional history (DocumentNotifier): explicit commits, undo and redo within one list, a new
// edit after a jump drops the later entries, a limit on entries, no edits on a read-only document,
// and a commit that updates the photo and schedules a save.
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/models/tethered_shot.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';

const _grid = SourceInfo(600, 400);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late ProviderContainer c;

  setUp(() async {
    // Only the state in memory is tested, so auto-save is off.
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = await Directory.systemTemp.createTemp('e4pix_doc_notifier_');
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith(
          (ref) => ref.watch(activeShotPathProvider) == null ? null : _grid,
        ),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    addTearDown(() async {
      SourceProbe.debugOverride = null;
      await dir.delete(recursive: true);
    });
  });

  Future<String> open(String name) async {
    final path = p.join(dir.path, name);
    File(path).writeAsBytesSync([0, 1, 2, 3]);
    await c.read(shotsNotifierProvider.notifier).addFiles([path]);
    c.read(selectShotProvider)(
      c.read(shotsNotifierProvider.notifier).shotByPath(path)!,
    );
    return path;
  }

  DocumentNotifier docs() => c.read(documentProvider.notifier);
  DocumentState st() => c.read(documentProvider);
  double exposure() => st().doc!.develop.exposure;
  EditDocument Function(EditDocument) setExposure(double v) =>
      (d) => d.copyWith(develop: d.develop.copyWith(exposure: v));

  test('没有 sidecar 的图解码后有一份原始文档，历史只有「打开时」一条', () async {
    await open('a.jpg');
    expect(st().doc, EditDocument.original(_grid));
    expect(st().history, hasLength(1));
    expect(st().history.single.labelKeys, isEmpty);
    expect(st().canUndo, isFalse);
  });

  test('事务：预览参与文档但不进历史；提交生成一条；取消回到开始前', () async {
    await open('a.jpg');
    docs().begin();
    docs().preview(setExposure(0.3));
    docs().preview(setExposure(0.6));
    expect(exposure(), 0.6);
    expect(st().history, hasLength(1), reason: '预览不进历史');
    expect(st().inTransaction, isTrue);
    docs().commit();
    expect(st().history, hasLength(2));
    expect(st().history.last.labelKeys, ['exposure']);
    expect(st().doc!.revision, 1);

    docs().begin();
    docs().preview(setExposure(2));
    docs().cancel();
    expect(exposure(), 0.6);
    expect(st().history, hasLength(2));
  });

  test('预览后又拖回原值：只结束事务，不生成历史', () async {
    await open('a.jpg');
    docs().begin();
    docs().preview(setExposure(1));
    docs().preview(setExposure(0));
    docs().commit();
    expect(st().history, hasLength(1));
    expect(st().doc!.revision, 0);
  });

  test('快速连续的两次离散修改是两步撤销（没有防抖合并）', () async {
    await open('a.jpg');
    docs().apply(setExposure(0.1));
    docs().apply(setExposure(0.2));
    expect(st().history, hasLength(3));
    docs().undo();
    expect(exposure(), 0.1);
    docs().undo();
    expect(exposure(), 0);
    expect(st().canUndo, isFalse);
    docs().redo();
    docs().redo();
    expect(exposure(), 0.2);
    expect(st().canRedo, isFalse);
  });

  test('滑块：拖动中预览，松手时提交为一条', () async {
    await open('a.jpg');
    final drag = c.read(isUserDraggingSliderProvider.notifier);
    drag.set(true);
    for (final v in [0.1, 0.2, 0.3]) {
      docs().edit(setExposure(v));
    }
    expect(st().history, hasLength(1));
    drag.set(false);
    expect(st().history, hasLength(2));
    expect(exposure(), 0.3);
  });

  test('跳到某条：后面的条目保留，直到新的编辑把它们截掉', () async {
    await open('a.jpg');
    for (final v in [0.1, 0.2, 0.3]) {
      docs().apply(setExposure(v));
    }
    docs().jumpTo(1);
    expect(exposure(), 0.1);
    expect(st().history, hasLength(4));
    docs().apply(setExposure(0.9));
    expect(st().history.map((e) => e.doc.develop.exposure), [0, 0.1, 0.9]);
    expect(st().doc!.revision, 2, reason: '跳回后再改：revision 接在那一条后面');
  });

  test('历史最多 ${DocumentNotifier.maxHistory} 条，丢最早的', () async {
    await open('a.jpg');
    for (var i = 1; i <= DocumentNotifier.maxHistory + 5; i++) {
      docs().apply(setExposure(i / 1000));
    }
    expect(st().history, hasLength(DocumentNotifier.maxHistory));
    expect(st().index, DocumentNotifier.maxHistory - 1);
    expect(st().history.first.doc.develop.exposure, 6 / 1000);
  });

  for (final preserve in [true, false]) {
    test('提交写回这张图；切图再切回：文档在，历史${preserve ? '保留' : '只剩一条'}'
        '（「保留编辑历史」${preserve ? '开' : '关'}）', () async {
      await c.read(preserveHistoryProvider.notifier).set(preserve);
      final a = await open('a.jpg');
      docs().apply(setExposure(0.5));
      expect(
        c.read(shotsNotifierProvider.notifier).shotByPath(a)!.document!.develop.exposure,
        0.5,
      );
      final b = await open('b.jpg');
      expect(st().path, b);
      expect(exposure(), 0);
      c.read(selectShotProvider)(c.read(shotsNotifierProvider.notifier).shotByPath(a)!);
      expect(exposure(), 0.5);
      expect(st().history, hasLength(preserve ? 2 : 1));
      if (preserve) {
        docs().undo();
        expect(exposure(), 0, reason: '保留下来的历史可以接着撤销');
      }
    });
  }

  group('事务开着时撤销、重做', () {
    setUp(() async {
      await open('a.jpg');
      docs().apply(setExposure(0.3));
    });

    test('改过了：只退掉这一次，重做能回来', () {
      docs()
        ..begin()
        ..preview(setExposure(0.5))
        ..undo();
      expect(exposure(), 0.3);
      expect(st().inTransaction, isFalse);
      docs().redo();
      expect(exposure(), 0.5);
    });

    test('没改过：照旧退一步', () {
      docs()
        ..begin()
        ..undo();
      expect(exposure(), 0);
      expect(st().history, hasLength(2));
    });

    test('改过了再重做：后面的已经截掉，停在这一次上', () {
      docs()
        ..undo()
        ..begin()
        ..preview(setExposure(0.5))
        ..redo();
      expect(exposure(), 0.5);
      expect(st().history, hasLength(2));
    });
  });

  group('拖着滑块时文档换了：剩下的拖动不算', () {
    void drag(bool v) => c.read(isUserDraggingSliderProvider.notifier).set(v);
    void editEach(List<double> values) {
      for (final v in values) {
        docs().edit(setExposure(v));
      }
    }

    EditDocument docOf(String path) => c.read(shotsNotifierProvider.notifier).shotByPath(path)!.document!;
    void select(String path) => c.read(selectShotProvider)(c.read(shotsNotifierProvider.notifier).shotByPath(path)!);

    for (final before in const [
      [0.1, 0.2, 0.3],
      <double>[],
    ]) {
      test('换了照片（${before.isEmpty ? '第一下之前' : '拖到一半'}）：新照片不变，在它上面重新拖照常', () async {
        await c.read(preserveHistoryProvider.notifier).set(true);
        final b = await open('b.jpg');
        docs().apply(setExposure(-1));
        final docB = docOf(b);
        final a = await open('a.jpg');

        drag(true);
        editEach(before);
        select(b);
        final history = st().history.length;
        editEach([0.7, 0.8, 0.9]);
        drag(false);
        expect(identical(st().doc, docB), isTrue);
        expect(identical(docOf(b), docB), isTrue);
        expect(st().history, hasLength(history));

        drag(true);
        editEach([0.4, 0.6]);
        drag(false);
        expect(exposure(), 0.6);
        expect(st().history, hasLength(history + 1));

        select(a);
        expect(exposure(), before.isEmpty ? 0 : before.last);
        expect(st().history, hasLength(before.isEmpty ? 1 : 2));
      });
    }

    for (final (name, change, left) in <(String, void Function(), double)>[
      ('撤销', () => docs().undo(), 0.3),
      ('点了历史里的一条', () => docs().jumpTo(0), 0),
      ('重新读取', () => docs().applyLoaded(setExposure(2)(const EditDocument(source: _grid))), 2),
    ]) {
      test('$name：停在那之后的样子，不多出历史', () async {
        await open('a.jpg');
        docs().apply(setExposure(0.3));
        drag(true);
        editEach([0.4, 0.5]);
        change();
        final history = st().history.length, index = st().index;
        editEach([0.7, 0.8, 0.9]);
        drag(false);
        expect(exposure(), left);
        expect(st().inTransaction, isFalse);
        expect((st().history.length, st().index), (history, index));
        drag(true);
        editEach([1.5]);
        drag(false);
        expect(exposure(), 1.5);
      });
    }

    test('重做、没有可重做的：文档没有换，剩下的照常写', () async {
      await open('a.jpg');
      drag(true);
      editEach([0.4, 0.5]);
      docs().redo();
      editEach([0.7, 0.8]);
      drag(false);
      expect(exposure(), 0.8);
    });
  });

  test('只读（sidecar 记录的网格与这张图不符）：编辑、撤销都被拒绝', () async {
    await open('a.jpg');
    final path = st().path!;
    // The document of this photo was recorded for another grid, as after a LibRaw update that
    // changes the crop of the borders.
    c.read(shotsNotifierProvider.notifier).applySidecar(
      path,
      const EditDocument(source: SourceInfo(602, 400), develop: DevelopParams(exposure: 1)),
      0,
      ShotFlag.none,
    );
    docs().applyLoaded(c.read(shotsNotifierProvider.notifier).shotByPath(path)!.document);
    expect(st().readOnly, isTrue);
    docs().apply(setExposure(2));
    expect(exposure(), 1, reason: '只读时不改');
    expect(st().canUndo, isFalse);
    // For display it is scaled to the decoded grid.
    expect(c.read(renderDocumentProvider)!.source.width, 600);
  });

  test('重置：回到原图，读不懂的数据保留；可以撤销', () async {
    await open('a.jpg');
    final extras = JsonExtras(const {'future': 1});
    docs().applyLoaded(
      EditDocument(source: _grid, develop: const DevelopParams(exposure: 1), extras: extras),
    );
    docs().apply((d) => EditDocument(source: d.source, extras: d.extras));
    expect(exposure(), 0);
    expect(st().doc!.extras, extras);
    docs().undo();
    expect(exposure(), 1);
  });
}
