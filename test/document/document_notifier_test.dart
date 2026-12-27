// Transactional history (DocumentNotifier): explicit commits, undo and redo within one list, a new
// edit after a jump drops the later entries, a limit on entries, no edits on a read-only document,
// and a commit that updates the photo and schedules a save.
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/models/tethered_shot.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';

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
    dir = await Directory.systemTemp.createTemp('lightkiln_doc_notifier_');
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

  test('a photo without a sidecar gets an original document once decoded, and its history has only the opening entry', () async {
    await open('a.jpg');
    expect(st().doc, EditDocument.original(_grid));
    expect(st().history, hasLength(1));
    expect(st().history.single.labelKeys, isEmpty);
    expect(st().canUndo, isFalse);
  });

  test('transaction: a preview changes the document but not the history, a commit adds one entry, a cancel restores the start', () async {
    await open('a.jpg');
    docs().begin();
    docs().preview(setExposure(0.3));
    docs().preview(setExposure(0.6));
    expect(exposure(), 0.6);
    expect(st().history, hasLength(1), reason: 'a preview does not enter the history');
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

  test('a preview dragged back to the original value ends the transaction without an entry', () async {
    await open('a.jpg');
    docs().begin();
    docs().preview(setExposure(1));
    docs().preview(setExposure(0));
    docs().commit();
    expect(st().history, hasLength(1));
    expect(st().doc!.revision, 0);
  });

  test('two quick separate edits are two undo steps, not merged', () async {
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

  test('slider: previews while dragging, one entry on release', () async {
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

  test('a jump keeps the later entries until a new edit drops them', () async {
    await open('a.jpg');
    for (final v in [0.1, 0.2, 0.3]) {
      docs().apply(setExposure(v));
    }
    docs().jumpTo(1);
    expect(exposure(), 0.1);
    expect(st().history, hasLength(4));
    docs().apply(setExposure(0.9));
    expect(st().history.map((e) => e.doc.develop.exposure), [0, 0.1, 0.9]);
    expect(st().doc!.revision, 2, reason: 'an edit after a jump back continues from the revision of that entry');
  });

  test('the history keeps at most ${DocumentNotifier.maxHistory} entries and drops the oldest', () async {
    await open('a.jpg');
    for (var i = 1; i <= DocumentNotifier.maxHistory + 5; i++) {
      docs().apply(setExposure(i / 1000));
    }
    expect(st().history, hasLength(DocumentNotifier.maxHistory));
    expect(st().index, DocumentNotifier.maxHistory - 1);
    expect(st().history.first.doc.develop.exposure, 6 / 1000);
  });

  for (final preserve in [true, false]) {
    test('a commit updates the photo; after switching away and back the document is there, and the history ${preserve ? 'is kept' : 'has one entry'}'
        ' ("keep edit history" ${preserve ? 'on' : 'off'})', () async {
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
        expect(exposure(), 0, reason: 'a kept history can be undone further');
      }
    });
  }

  group('undo and redo with an open transaction', () {
    setUp(() async {
      await open('a.jpg');
      docs().apply(setExposure(0.3));
    });

    test('after changes, undo reverts only this one and redo brings it back', () {
      docs()
        ..begin()
        ..preview(setExposure(0.5))
        ..undo();
      expect(exposure(), 0.3);
      expect(st().inTransaction, isFalse);
      docs().redo();
      expect(exposure(), 0.5);
    });

    test('without changes, undo goes back one step as usual', () {
      docs()
        ..begin()
        ..undo();
      expect(exposure(), 0);
      expect(st().history, hasLength(2));
    });

    test('after changes, redo finds nothing because the later entries are gone, and stays on this one', () {
      docs()
        ..undo()
        ..begin()
        ..preview(setExposure(0.5))
        ..redo();
      expect(exposure(), 0.5);
      expect(st().history, hasLength(2));
    });
  });

  group('the document is replaced during a slider drag: the rest of the drag is ignored', () {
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
      test('another photo (${before.isEmpty ? 'before the first move' : 'in the middle of the drag'}): the new photo is unchanged and can then be dragged as usual', () async {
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
      ('undo', () => docs().undo(), 0.3),
      ('jump in the history', () => docs().jumpTo(0), 0),
      ('reload', () => docs().applyLoaded(setExposure(2)(const EditDocument(source: _grid))), 2),
    ]) {
      test('$name: the document stays as it was after that, with no extra history', () async {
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

    test('a redo with nothing to redo does not replace the document, and the rest of the drag is written', () async {
      await open('a.jpg');
      drag(true);
      editEach([0.4, 0.5]);
      docs().redo();
      editEach([0.7, 0.8]);
      drag(false);
      expect(exposure(), 0.8);
    });
  });

  test('read-only (the sidecar was recorded for another grid): edits and undo are refused', () async {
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
    expect(exposure(), 1, reason: 'a read-only document does not change');
    expect(st().canUndo, isFalse);
    // For display it is scaled to the decoded grid.
    expect(c.read(renderDocumentProvider)!.source.width, 600);
  });

  test('reset goes back to the original, keeps unknown data and can be undone', () async {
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
