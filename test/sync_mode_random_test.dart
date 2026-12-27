// Random test of sync mode. The photo list, documents, history and edit files are real; the test
// provides the tether session, the end of decoding and the size probe.
//
// Each seed takes a random series of steps: choose a photo, finish decoding, finish probing, change
// something (sometimes undone at once), reset, drag a slider, undo or redo, rewrite the history,
// switch sync mode, connect or disconnect the camera, add a new photo (sometimes the RAW of an
// existing name), import, batch sync, read again, discard an unreadable edit file.
//
// After every step:
// - Another photo that had edits may change only if it was equal to the current photo before the
//   change, which means that it follows it.
// - The document on screen equals the one in the list.
// - After a change and its undo, all other photos with edits are back to what they were.
// - A change made while no slider is dragged is not lost.
//
// At the end, when everything is written, the edits on disk equal those in memory.
//
// Seeds are fixed, and a failure prints the seed and every step. For longer runs:
// --dart-define=SYNC_SEEDS=… --dart-define=SYNC_STEPS=…
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/models/sync_options.dart';
import 'package:lightkiln/persistence/codec_v2/sidecar_v2_io.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/services/tether/tether_watcher.dart';
import 'package:lightkiln/state/providers.dart';

const _groups = 4;
const _seeds = int.fromEnvironment('SYNC_SEEDS', defaultValue: 120);
const _steps = int.fromEnvironment('SYNC_STEPS', defaultValue: 40);

class _FakeSession extends TetherSessionNotifier {
  @override
  TetherSession? build() => null;

  static final _session = TetherSession(watcher: TetherWatcher('unused'), watchPath: 'unused');
  void connect(bool on) => state = on ? _session : null;
}

/// Photos that are not decoded yet.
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
      for (var seed = group; seed < _seeds; seed += _groups) {
        await _Walk(seed).run();
      }
    }, timeout: const Timeout(Duration(minutes: 2 + _seeds ~/ 200)));
  }
}

/// What gets changed: two that batch sync includes with tone and color, while sharpening is not
/// included.
final _fields = <DevelopParams Function(DevelopParams d, double v)>[
  (d, v) => d.copyWith(exposure: v),
  (d, v) => d.copyWith(contrast: v),
  (d, v) => d.copyWith(saturation: v),
  (d, v) => d.copyWith(sharpenAmount: v),
];

class _Walk {
  _Walk(this.seed) : random = math.Random(seed);

  final int seed;
  final math.Random random;
  final log = <String>[];
  final grids = <String, SourceInfo>{};

  /// Photos whose probe has not returned.
  final probing = <String, Completer<void>>{};
  late final dir = Directory.systemTemp.createTempSync('lightkiln_sync_random_');
  late final c = ProviderContainer(
    overrides: [
      tetherSessionNotifierProvider.overrideWith(_FakeSession.new),
      activeSourceInfoProvider.overrideWith((ref) {
        final path = ref.watch(activeShotPathProvider);
        return path == null || ref.watch(_decoding).contains(path) ? null : grids[path];
      }),
    ],
  );
  var _names = 0, _values = 0;

  bool chance(int percent) => random.nextInt(100) < percent;
  T pick<T>(List<T> from) => from[random.nextInt(from.length)];

  /// A different number each time.
  double value() => ++_values / 1000;

  ShotsNotifier get shots => c.read(shotsNotifierProvider.notifier);
  DocumentNotifier get docs => c.read(documentProvider.notifier);
  SidecarSyncNotifier get sidecar => c.read(sidecarSyncProvider.notifier);
  List<String> get paths => [for (final s in c.read(shotsNotifierProvider)) s.path];
  String? get active => c.read(activeShotPathProvider);
  DevelopParams saved(String path) => shots.shotByPath(path)?.document?.develop ?? DevelopParams.neutral;

  Future<void> run() async {
    SharedPreferences.setMockInitialValues({});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (path) async {
      await probing[path]?.future;
      return grids[path];
    };
    // A new photo is shown once the hand is off. Let the release count as off, so that the order of
    // steps is the same every time.
    final handsOff = RenderScheduler.handsOffDelay;
    RenderScheduler.handsOffDelay = Duration.zero;
    addTearDown(() {
      SourceProbe.debugOverride = null;
      RenderScheduler.handsOffDelay = handsOff;
    });
    try {
      c.listen(documentProvider, (_, _) {});
      await c.read(preserveHistoryProvider.notifier).set(chance(60));
      await c.read(importModeProvider.notifier).set(chance(70) ? ImportMode.rawPriority : ImportMode.all);
      await _import(1 + random.nextInt(4));
      _session(chance(85));
      c.read(preserveParamsProvider.notifier).set(chance(80));
      await pumpEventQueue(times: 3);
      for (var i = 0; i < _steps; i++) {
        await _step();
      }
      c.read(isUserDraggingSliderProvider.notifier).set(false);
      await _finish();
      await _checkDisk();
    } finally {
      await _finish();
      c.dispose();
      dir.deleteSync(recursive: true);
    }
  }

  /// Lets all probes return and all writes finish.
  Future<void> _finish() async {
    for (final waiting in probing.values) {
      waiting.complete();
    }
    probing.clear();
    await pumpEventQueue(times: 3);
    await sidecar.settle();
  }

  void _session(bool on) => (c.read(tetherSessionNotifierProvider.notifier) as _FakeSession).connect(on);

  // ---- Photos ----

  File _sidecarOf(String path) => File(SidecarV2Io.sidecarPath(path));

  void _write(String path, Map<String, Object?> params) =>
      _sidecarOf(path).writeAsStringSync(jsonEncode({'version': 1, 'params': params, 'rating': 3, 'flag': 'none'}));

  /// A new photo: half have no edit file, the others have edits, only a rating, or an unreadable
  /// file.
  String _photo(String name, {required bool raw}) {
    final path = (File(p.join(dir.path, '$name.${raw ? 'nef' : 'jpg'}'))..writeAsBytesSync([0, 1, 2, 3])).path;
    grids[path] = chance(65) ? const SourceInfo(600, 400) : const SourceInfo(300, 200);
    switch (random.nextInt(20)) {
      case < 5:
        _write(path, {'exposure': value()});
      case < 8:
        _write(path, const {});
      case 8:
        _sidecarOf(path).writeAsStringSync('{"version": 1, "params": {"expo');
      default:
        if (chance(40)) probing[path] = Completer();
    }
    return path;
  }

  Future<void> _import(int count) async {
    final fresh = [for (var i = 0; i < count; i++) _photo('p${++_names}', raw: chance(65))];
    c.read(_decoding.notifier).start(fresh.first);
    await shots.addFiles(fresh);
  }

  /// Adds a new photo and waits until it is in the list. While the pointer is down, the switch to
  /// it waits for the release, so do not wait for that. Returns its path.
  Future<String> _newShot() async {
    final twins = [
      for (final path in paths)
        if (path.endsWith('.jpg') && !paths.contains(p.setExtension(path, '.nef'))) p.basenameWithoutExtension(path),
    ];
    final twin = twins.isNotEmpty && chance(50);
    final path = _photo(twin ? pick(twins) : 'p${++_names}', raw: twin || chance(60));
    // The probe of a tethered photo returns, because a photo that inherits from this group waits
    // for it.
    probing.remove(path);
    c.read(_decoding.notifier).start(path);
    var done = false;
    unawaited(shots.onNewShot(File(path)).whenComplete(() => done = true));
    while (!done && shots.shotByPath(path) == null) {
      await pumpEventQueue(times: 1);
    }
    return path;
  }

  void _select(String path) {
    if (path != active) c.read(_decoding.notifier).start(path);
    c.read(selectShotProvider)(shots.shotByPath(path)!);
  }

  // ---- One step ----

  EditDocument _changed(EditDocument d) => d.copyWith(develop: pick(_fields)(d.develop, value()));

  /// A stroke that is not settled and that a later rewrite of the history settles, like the source
  /// found by spot heal.
  static EditDocument _settled(EditDocument d) =>
      d.develop.denoiseColor == 1 ? d.copyWith(develop: d.develop.copyWith(denoiseColor: 2)) : d;

  Future<void> _step() async {
    final before = {for (final path in paths) path: saved(path)};
    final current = active;
    // Photos replaced on purpose are not checked.
    final replaced = <String>{};
    Map<String, DevelopParams>? restored;
    EditDocument? edited;
    final String what;
    switch (random.nextInt(100)) {
      case < 20:
        final path = pick(paths), decodes = chance(60);
        what = 'choose ${p.basename(path)}${decodes ? ', decoded' : ''}';
        _select(path);
        if (decodes) c.read(_decoding.notifier).finish(path);
      case < 25:
        what = 'decoded';
        if (current != null) c.read(_decoding.notifier).finish(current);
      case < 29:
        final path = pick(paths);
        what = 'probed ${p.basename(path)}';
        probing.remove(path)?.complete();
      case < 48:
        what = 'edit';
        final state = c.read(documentProvider), canEdit = docs.canEdit;
        final next = canEdit ? _changed(state.doc!) : null;
        docs.apply((_) => next!);
        if (canEdit && !state.inTransaction && !c.read(isUserDraggingSliderProvider)) edited = next;
      case < 53:
        what = 'change and undo';
        docs.commit();
        final base = {for (final path in paths) path: saved(path)};
        final length = c.read(documentProvider).history.length;
        docs.apply(_changed);
        if (c.read(documentProvider).history.length > length) {
          docs.undo();
          restored = base;
        }
      case < 57:
        what = 'reset';
        docs.apply((d) => EditDocument.original(d.source));
      case < 60:
        what = 'slider down';
        c.read(isUserDraggingSliderProvider.notifier).set(true);
      case < 65:
        what = 'drag';
        docs.edit(_changed);
      case < 69:
        what = 'slider released';
        c.read(isUserDraggingSliderProvider.notifier).set(false);
      case < 75:
        what = 'undo';
        docs.undo();
      case < 78:
        what = '重做';
        docs.redo();
      case < 80:
        what = 'unsettled stroke';
        docs.apply((d) => d.copyWith(develop: d.develop.copyWith(denoiseColor: 1)));
      case < 82:
        what = 'rewrite history';
        docs.rewriteHistory(_settled);
      case < 84:
        final on = !c.read(preserveParamsProvider);
        what = 'sync mode $on';
        c.read(preserveParamsProvider.notifier).set(on);
      case < 85:
        final on = c.read(tetherSessionNotifierProvider) == null;
        what = 'camera $on';
        _session(on);
      case < 89 when paths.length < 8:
        what = 'new photo ${p.basename(await _newShot())}';
      case < 90 when paths.length < 8:
        await _import(1 + random.nextInt(2));
        what = 'import ${p.basename(active!)}';
      case < 97:
        final targets = {
          for (final path in paths)
            if (chance(50) && SourceProbe.peek(path) != null) path,
        };
        what = 'batch sync ${targets.map(p.basename)}';
        docs.commit();
        final source = c.read(documentProvider).doc;
        if (source != null) {
          await shots.syncToPaths(targets, source, {SyncItem.tone, if (chance(50)) SyncItem.presence});
        }
        replaced.addAll(targets);
      case < 99:
        final path = pick(paths);
        what = 'reload ${p.basename(path)}';
        if (SourceProbe.peek(path) != null) {
          await sidecar.settle();
          if (_sidecarOf(path).existsSync()) _sidecarOf(path).deleteSync();
          if (chance(50)) _write(path, {'exposure': value()});
          await sidecar.reload(path);
          replaced.add(path);
        }
      default:
        final path = pick(paths);
        what = 'discard unreadable ${p.basename(path)}';
        await sidecar.discardCorrupt(path);
    }
    await pumpEventQueue(times: 4);
    log.add('$what; current ${active == null ? null : p.basename(active!)}');
    _check(before, current, replaced, restored);
    if (edited != null && c.read(documentProvider).doc?.develop != edited.develop) _fail('a change was lost');
  }

  // ---- Checks ----

  Never _fail(String what) => fail('seed $seed: $what\n  ${log.join('\n  ')}');

  void _check(
    Map<String, DevelopParams> before,
    String? current,
    Set<String> replaced,
    Map<String, DevelopParams>? restored,
  ) {
    for (final path in paths) {
      final old = before[path], now = saved(path);
      if (path == current || replaced.contains(path)) continue;
      if (old == null || old == now || old == DevelopParams.neutral) continue;
      if (old != before[current]) _fail('the own edits of ${p.basename(path)} were replaced');
    }
    for (final MapEntry(key: path, value: old) in {...?restored}.entries) {
      if (path != current && old != DevelopParams.neutral && old != saved(path)) {
        _fail('${p.basename(path)} did not go back to what it was');
      }
    }
    final state = c.read(documentProvider);
    final path = state.path;
    if (path != null && state.doc != null && !state.inTransaction && state.doc!.develop != saved(path)) {
      _fail('screen and list differ: ${p.basename(path)}');
    }
  }

  Future<void> _checkDisk() async {
    for (final path in paths) {
      if (!sidecar.acceptsEdits(path)) continue;
      final onDisk = switch (await SidecarV2Io.read(path, source: grids[path]!)) {
        SidecarV2Absent() => DevelopParams.neutral,
        SidecarV2Loaded(:final file) => file.document.develop,
        SidecarV2Failed(:final failure) => _fail('${p.basename(path)} is unreadable: $failure'),
      };
      if (onDisk != saved(path)) _fail('${p.basename(path)} differs between disk and memory');
    }
  }
}
