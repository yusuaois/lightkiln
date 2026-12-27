// Random test that a drag belongs to one photo. The photo list, the document, the history, reading
// and writing edit files and the scheduler are real. The test supplies the end of decoding and the
// probed size.
//
// Each seed walks through a random sequence:
// - choose a photo, finish decoding, reload, sync a batch, receive a new photo (sometimes the RAW
//   with the same name)
// - press, drag or release a slider, drag a curve (which opens its own transaction, sometimes with
//   two fingers), tap
// - undo, redo, click on a history step, switch the crop on or off
//
// A model that contains only the rules walks through the same sequence. After each step the two are
// compared: the adjustments of every photo, the whole history and position of the current photo,
// and which photo is current. At the end, when everything is written, the edits on disk equal those
// in memory.
//
// The seeds are fixed, and a failure prints the seed and all steps. For a longer walk:
// --dart-define=DRAG_SEEDS=… --dart-define=DRAG_STEPS=…
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/constants/raw_formats.dart';
import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/models/sync_options.dart';
import 'package:lightkiln/persistence/codec_v2/sidecar_v2_io.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';

const _groups = 4;
const _seeds = int.fromEnvironment('DRAG_SEEDS', defaultValue: 160);
const _steps = int.fromEnvironment('DRAG_STEPS', defaultValue: 50);
const _base = int.fromEnvironment('DRAG_BASE');
const _source = SourceInfo(600, 400);

class _Decoding extends Notifier<Set<String>> {
  @override
  Set<String> build() => const {};
  void start(String path) => state = {...state, path};
  void finish(String path) => state = {...state}..remove(path);
}

final _decoding = NotifierProvider<_Decoding, Set<String>>(_Decoding.new);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (var group = 0; group < _groups; group++) {
    test('random walk, seed group ${group + 1}', () async {
      for (var seed = _base + group; seed < _base + _seeds; seed += _groups) {
        await _Walk(seed).run();
      }
    }, timeout: const Timeout(Duration(minutes: 2 + _seeds ~/ 200)));
  }
}

/// A photo in the model.
class _Photo {
  /// The history, whose first entry is the state when opened. Null means that there is no document
  /// yet.
  List<DevelopParams>? history;
  int index = 0;

  /// The adjustments in the list (written back). Null means never written back.
  DevelopParams? saved;

  /// Whether the current history entry is the one in the list. It is not after a reload, and then
  /// the history starts over when the photo is opened again.
  bool attached = true;

  DevelopParams? get now => history?[index];
}

/// A drag in progress.
class _Drag {
  _Drag(this.photo, {required this.curve});

  /// The photo at the press.
  final String? photo;
  final bool curve;

  /// The transaction number of the curve.
  int? tx;

  /// All parameters of the slider page at the press. The panel writes these and not the current
  /// document.
  DevelopParams? panel;

  /// Whether it still counts. It no longer does after a change of the photo, an undo or a reload.
  bool alive = true;

  /// The current value in the transaction, or null before the first move.
  DevelopParams? value;
}

class _Walk {
  _Walk(this.seed) : random = math.Random(seed);

  final int seed;
  final math.Random random;
  final log = <String>[];
  final model = <String, _Photo>{};
  _Drag? drag;

  /// Fingers that were down before another curve was pressed. They still move and are not released,
  /// but no longer count.
  final older = <_Drag>[];
  String? active;
  bool cropping = false;

  /// The photo that arrived while a finger was down and waits to be shown.
  String? waiting;
  bool keepsHistory = true;

  late final dir = Directory.systemTemp.createTempSync('lightkiln_drag_random_');
  late final c = ProviderContainer(
    overrides: [
      activeSourceInfoProvider.overrideWith((ref) {
        final path = ref.watch(activeShotPathProvider);
        return path == null || ref.watch(_decoding).contains(path) ? null : _source;
      }),
    ],
  );
  var _names = 0, _values = 0;

  bool chance(int percent) => random.nextInt(100) < percent;
  T pick<T>(List<T> from) => from[random.nextInt(from.length)];
  double value() => ++_values / 1000;

  ShotsNotifier get shots => c.read(shotsNotifierProvider.notifier);
  DocumentNotifier get docs => c.read(documentProvider.notifier);
  SidecarSyncNotifier get sidecar => c.read(sidecarSyncProvider.notifier);
  RenderScheduler get scheduler => c.read(renderSchedulerProvider);
  List<String> get paths => [for (final s in c.read(shotsNotifierProvider)) s.path];
  _Photo? get current => active == null ? null : model[active];

  Future<void> run() async {
    SharedPreferences.setMockInitialValues({});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _source;
    final hands = RenderScheduler.handsOffDelay;
    RenderScheduler.handsOffDelay = Duration.zero;
    addTearDown(() {
      SourceProbe.debugOverride = null;
      RenderScheduler.handsOffDelay = hands;
    });
    try {
      c.listen(documentProvider, (_, _) {});
      c.listen(cropEditModeProvider, (_, _) {});
      c.listen(renderSchedulerProvider, (_, _) {});
      keepsHistory = chance(60);
      await c.read(preserveHistoryProvider.notifier).set(keepsHistory);
      await c.read(importModeProvider.notifier).set(chance(50) ? ImportMode.rawPriority : ImportMode.all);
      final fresh = [for (var i = 0; i < 2 + random.nextInt(3); i++) _photo('p${++_names}', raw: chance(60))];
      await shots.addFiles(fresh);
      _switched(fresh.first);
      await pumpEventQueue(times: 3);
      _check('import ${fresh.map(p.basename)}');
      for (var i = 0; i < _steps; i++) {
        final what = await _step();
        await pumpEventQueue(times: 5);
        _check(what);
      }
      while (held) {
        _release();
      }
      await pumpEventQueue(times: 5);
      _check('let go');
      await sidecar.settle();
      await _checkDisk();
    } finally {
      await sidecar.settle();
      c.dispose();
      dir.deleteSync(recursive: true);
    }
  }

  // ---- Photos ----

  String _photo(String name, {required bool raw}) {
    final path = (File(p.join(dir.path, '$name.${raw ? 'nef' : 'jpg'}'))..writeAsBytesSync([0, 1, 2, 3])).path;
    final photo = model[path] = _Photo();
    if (chance(40)) {
      final v = value();
      File(SidecarV2Io.sidecarPath(path)).writeAsStringSync(
        jsonEncode({
          'version': 1,
          'params': {'exposure': v},
          'rating': 0,
          'flag': 'none',
        }),
      );
      photo.saved = DevelopParams.neutral.copyWith(exposure: v);
    }
    return path;
  }

  // Model.

  /// Adds a history step.
  void _record(_Photo photo, DevelopParams next) {
    if (photo.now == next) return;
    photo.history = [...photo.history!.take(photo.index + 1), next];
    photo
      ..index = photo.history!.length - 1
      ..saved = next
      ..attached = true;
  }

  /// The transaction ends. If it still counts and was moved, it adds a step to the photo at the
  /// press.
  void _commit() {
    final d = drag;
    if (d == null || !d.alive) return;
    // The transaction of a curve is gone when it ends. A slider can open another one before the
    // release.
    if (d.curve) d.alive = false;
    if (d.value case final value?) _record(model[d.photo]!, value);
    d.value = null;
  }

  void _switched(String? next) {
    if (next == active) return;
    _commit();
    drag?.alive = false;
    if (active != null && !keepsHistory && !synced.contains(active)) current?.history = null;
    active = next;
    // For a photo that was never written back or was reloaded, the history starts over on return.
    if (current case final photo? when photo.saved == null || !photo.attached) photo.history = null;
    waiting = null;
    cropping = false;
    _opened();
  }

  /// The current photo has a size and a document now.
  void _opened() {
    final photo = current;
    if (photo == null || photo.history != null) return;
    final doc = photo.saved ?? (c.read(_decoding).contains(active) ? null : DevelopParams.neutral);
    if (doc == null) return;
    photo
      ..history = [doc]
      ..index = 0
      ..attached = true;
  }

  bool get held => drag != null || older.isNotEmpty;

  /// [path] arrived: decides whether to show it.
  void _arrived(String path, {bool replacesActive = false}) {
    if (active == null || replacesActive) return _switched(path);
    if (path == active || cropping) return;
    if (held) {
      waiting = path;
    } else {
      _switched(path);
    }
  }

  void _handsOff() {
    final path = waiting;
    waiting = null;
    if (path != null && model.containsKey(path) && !cropping) _switched(path);
  }

  // ---- One step ----

  /// Releases a finger and returns whether it still counts.
  bool _release() {
    final d = older.isNotEmpty && (drag == null || chance(50)) ? older.removeAt(random.nextInt(older.length)) : drag!;
    final alive = d.alive;
    if (d == drag) {
      _commit();
      drag = null;
    }
    if (d.curve) {
      if (d.tx != null) docs.commitIn(d.tx!);
      scheduler.handleDragEnded();
    } else {
      c.read(isUserDraggingSliderProvider.notifier).set(false);
    }
    if (!held) _handsOff();
    return alive;
  }

  /// Presses on a curve.
  void _press() {
    final tx = docs.begin(labelKeys: const ['curve']);
    scheduler.handleDragBegan();
    drag = _Drag(active, curve: true)
      ..tx = tx
      ..alive = tx != null;
  }

  DevelopParams _bump(DevelopParams d) => switch (random.nextInt(3)) {
    0 => d.copyWith(exposure: value()),
    1 => d.copyWith(contrast: value()),
    _ => d.copyWith(saturation: value()),
  };

  Future<String> _step() async {
    final photo = current;
    switch (random.nextInt(100)) {
      case < 14:
        final path = pick(paths);
        if (path != active && chance(30)) c.read(_decoding.notifier).start(path);
        // A photo without a document cannot be changed before it is decoded.
        _switched(path);
        c.read(selectShotProvider)(shots.shotByPath(path)!);
        return 'select ${p.basename(path)}';
      case < 19:
        if (active == null) return '—';
        c.read(_decoding.notifier).finish(active!);
        _opened();
        return 'decoded';
      case < 27 when !held:
        c.read(isUserDraggingSliderProvider.notifier).set(true);
        drag = _Drag(active, curve: false)..panel = photo?.now;
        return 'slider down';
      case < 33 when !held:
        _press();
        return 'press a curve${drag!.tx == null ? ', cannot change' : ''}';
      case < 31 when drag?.curve ?? older.isNotEmpty:
        // Another finger presses another curve, so the drag of the previous one ends here.
        if (drag case final d?) {
          _commit();
          d.alive = false;
          older.add(d);
        }
        _press();
        return 'press another curve';
      case < 58 when held:
        final d = older.isNotEmpty && (drag == null || chance(40)) ? pick(older) : drag!;
        // Half of the time it writes all parameters from the press plus this one, as a panel does,
        // and otherwise only this one.
        final base = !d.curve && d.panel != null && chance(50) ? d.panel : null;
        final next = _bump(base ?? d.value ?? photo?.now ?? DevelopParams.neutral);
        if (d.curve) {
          final there = d.tx != null && docs.previewIn(d.tx!, (doc) => doc.copyWith(develop: next));
          if (there != d.alive) _fail('previewIn returned $there, should be ${d.alive}');
        } else {
          docs.edit((doc) => doc.copyWith(develop: next));
        }
        if (d.alive && photo?.now != null) d.value = next;
        return 'drag${d.alive ? '' : ' (no longer counts)'}';
      case < 68 when held:
        return 'release${_release() ? '' : ' (no longer counts)'}';
      case < 74:
        _commit();
        _jumped(photo, photo == null ? 0 : photo.index - 1);
        docs.undo();
        return 'undo';
      case < 78:
        _commit();
        _jumped(photo, photo == null ? 0 : photo.index + 1);
        docs.redo();
        return '重做';
      case < 81 when photo?.history != null:
        // Clicks on a step in the history panel. It commits first and then jumps to the position of
        // that step.
        final i = random.nextInt(photo!.history!.length);
        _commit();
        _jumped(photo, i);
        docs.jumpTo(i);
        return 'click history step $i';
      case < 86 when !held:
        final next = photo?.now == null ? null : _bump(photo!.now!);
        docs.apply((doc) => doc.copyWith(develop: next));
        if (next != null) _record(photo!, next);
        return 'one click';
      case < 89:
        cropping = !cropping && photo?.now != null;
        c.read(cropEditModeProvider.notifier).set(cropping);
        return 'crop $cropping';
      case < 92:
        return _reload(pick(paths));
      case < 94:
        return _sync();
      case < 100 when paths.length < 9:
        return _newShot();
      default:
        return '—';
    }
  }

  void _jumped(_Photo? photo, int i) {
    if (photo?.history == null || i < 0 || i >= photo!.history!.length || i == photo.index) return;
    photo
      ..index = i
      ..saved = photo.now
      ..attached = true;
    drag?.alive = false;
  }

  Future<String> _reload(String path) async {
    await sidecar.settle();
    final file = File(SidecarV2Io.sidecarPath(path));
    if (file.existsSync()) file.deleteSync();
    double? v;
    if (chance(60)) {
      v = value();
      file.writeAsStringSync(
        jsonEncode({
          'version': 1,
          'params': {'exposure': v},
          'rating': 0,
          'flag': 'none',
        }),
      );
    }
    await sidecar.reload(path);
    final photo = model[path]!;
    final next = v == null ? null : DevelopParams.neutral.copyWith(exposure: v);
    photo.saved = next;
    if (path == active) {
      // The current drag is dropped, and loading counts as one history step.
      drag
        ?..value = null
        ..alive = false;
      if (photo.history == null) {
        // Not decoded yet, but with a size seen before it has a document now.
        if (SourceProbe.peek(path) != null || next != null) {
          photo
            ..history = [next ?? DevelopParams.neutral]
            ..index = 0
            ..attached = true;
        }
      } else {
        photo
          ..history = [...photo.history!.take(photo.index + 1), next ?? DevelopParams.neutral]
          ..index = photo.index + 1
          ..attached = false;
      }
    } else {
      photo.history = null;
    }
    return 'reload ${p.basename(path)}${v == null ? ' (gone)' : ''}';
  }

  Future<String> _sync() async {
    final targets = {
      for (final path in paths)
        if (chance(50)) path,
    };
    final from = c.read(documentProvider).doc;
    if (from == null || held) return '—';
    final source = from.develop;
    await shots.syncToPaths(targets, from, {SyncItem.tone});
    for (final path in targets) {
      final photo = model[path]!;
      final old = photo.now ?? photo.saved ?? DevelopParams.neutral;
      final before = photo.history != null && (path == active || photo.attached)
          ? photo.history!.take(photo.index + 1)
          : [old];
      final next = shots.shotByPath(path)!.document?.develop ?? DevelopParams.neutral;
      if (next.exposure != source.exposure) _fail('the sync did not replace ${p.basename(path)}');
      if (old == next) continue;
      photo
        ..history = [...before, next]
        ..index = photo.history!.length - 1
        ..saved = next
        ..attached = true;
      synced.add(path);
    }
    return 'batch sync ${targets.map(p.basename)}';
  }

  /// Photos from a batch sync. They keep their history even when keeping the edit history is off.
  final synced = <String>{};

  Future<String> _newShot() async {
    final twins = [
      for (final path in paths)
        if (path.endsWith('.jpg') && !paths.contains(p.setExtension(path, '.nef'))) p.basenameWithoutExtension(path),
    ];
    final twin = twins.isNotEmpty && chance(40);
    final path = _photo(twin ? pick(twins) : 'p${++_names}', raw: twin || chance(60));
    final replaces = {
      if (c.read(importModeProvider) == ImportMode.rawPriority && RawFormats.isRaw(path))
        for (final other in paths)
          if (RawFormats.isStandard(other) && RawFormats.baseKey(other) == RawFormats.baseKey(path)) other,
    };
    // With a finger down it returns only after the release, so do not wait for it. Go on once it is
    // in the list.
    shots.onNewShot(File(path)).ignore();
    for (var i = 0; i < 200 && !paths.contains(path); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    if (!paths.contains(path)) _fail('${p.basename(path)} did not get into the list');
    final replacesActive = replaces.contains(active);
    if (replacesActive) _commit();
    if (waiting != null && replaces.contains(waiting)) waiting = null;
    _arrived(path, replacesActive: replacesActive);
    replaces.forEach(model.remove);
    return "new photo ${p.basename(path)}${replaces.isEmpty ? '' : ' (replaces ${replaces.map(p.basename)})'}";
  }

  // ---- Checks ----

  Never _fail(String what) => fail('seed $seed: $what\n  ${log.join('\n  ')}');

  String _show(DevelopParams? d) => d == null ? 'null' : '(${d.exposure}, ${d.contrast}, ${d.saturation})';

  void _check(String what) {
    log.add('$what; current ${active == null ? null : p.basename(active!)}');
    if (paths.toSet().difference(model.keys.toSet()).isNotEmpty || model.length != paths.length) {
      _fail('the list has ${paths.map(p.basename)}, should be ${model.keys.map(p.basename)}');
    }
    final shown = c.read(activeShotPathProvider);
    if (shown != active) _fail('current is $shown, should be $active');
    if (c.read(cropEditModeProvider) != cropping) _fail('crop is on: ${!cropping}, should be $cropping');
    for (final path in paths) {
      final saved = shots.shotByPath(path)!.document?.develop;
      final want = model[path]!.saved;
      if ((saved ?? DevelopParams.neutral) != (want ?? DevelopParams.neutral)) {
        _fail('${p.basename(path)} is ${_show(saved)}, should be ${_show(want)}');
      }
    }
    final state = c.read(documentProvider);
    final photo = current;
    if (state.path != active) _fail('the document belongs to ${state.path}');
    final d = drag;
    final want = d != null && d.alive && d.value != null ? d.value : photo?.now;
    if (state.doc?.develop != want) _fail('the picture shows ${_show(state.doc?.develop)}, should be ${_show(want)}');
    final history = [for (final e in state.history) e.doc.develop], wanted = photo?.history ?? const [];
    if (history.length != wanted.length || state.index != (photo?.history == null ? 0 : photo!.index)) {
      _fail('history has ${history.length} steps at ${state.index}, should be ${wanted.length} steps at ${photo?.index}');
    }
    for (var i = 0; i < history.length; i++) {
      if (history[i] != wanted[i]) _fail('history step $i is ${_show(history[i])}, should be ${_show(wanted[i])}');
    }
    if (scheduler.interacting != held) _fail('interacting is ${!held}');
  }

  Future<void> _checkDisk() async {
    for (final path in paths) {
      final onDisk = switch (await SidecarV2Io.read(path, source: _source)) {
        SidecarV2Absent() => DevelopParams.neutral,
        SidecarV2Loaded(:final file) => file.document.develop,
        SidecarV2Failed(:final failure) => _fail('${p.basename(path)} cannot be read: $failure'),
      };
      final want = model[path]!.saved ?? DevelopParams.neutral;
      if (onDisk != want) _fail('${p.basename(path)} on disk is ${_show(onDisk)}, should be ${_show(want)}');
    }
  }
}
