// 同步模式的随机测试：照片列表、文档、历史、编辑文件的读写都是真的；联机会话、「解码完成」、尺寸的探测由测试给。
//
// 每个种子随机地走一串：选照片、解码完、探测完、改一下（有时接着撤销）、重置、拖滑块、撤销 / 重做、改写历史、开关同步
// 模式、连上 / 断开相机、来新照片（有时是同名的 RAW）、导入、批量同步、重新读取、放弃读不出的编辑文件。每一步之后查：
//   ① 别的照片原来有编辑的，只有和当前照片改之前一样（跟着它变的）才许换掉；
//   ② 画面上的文档和列表里的一样；
//   ③ 改一下、接着撤销，别的有编辑的照片都回到原来的；
//   ④ 不在拖滑块时改的一下不会被丢掉。
// 走完、都写完之后：⑤ 磁盘上的编辑和内存里的一样。
// 种子固定，失败时写出种子和走过的每一步。要走得更久：--dart-define=SYNC_SEEDS=… --dart-define=SYNC_STEPS=…
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/models/sync_options.dart';
import 'package:e4pix/persistence/codec_v2/sidecar_v2_io.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/services/tether/tether_watcher.dart';
import 'package:e4pix/state/providers.dart';

const _groups = 4;
const _seeds = int.fromEnvironment('SYNC_SEEDS', defaultValue: 120);
const _steps = int.fromEnvironment('SYNC_STEPS', defaultValue: 40);

class _FakeSession extends TetherSessionNotifier {
  @override
  TetherSession? build() => null;

  static final _session = TetherSession(watcher: TetherWatcher('unused'), watchPath: 'unused');
  void connect(bool on) => state = on ? _session : null;
}

/// 还没解码完的照片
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
    test('随机地走：第 ${group + 1} 组种子', () async {
      for (var seed = group; seed < _seeds; seed += _groups) {
        await _Walk(seed).run();
      }
    }, timeout: const Timeout(Duration(minutes: 2 + _seeds ~/ 200)));
  }
}

/// 改的几样：批量同步带「影调」和「颜色」的，锐化不带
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

  /// 探测还没有回来的照片
  final probing = <String, Completer<void>>{};
  late final dir = Directory.systemTemp.createTempSync('e4pix_sync_random_');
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

  /// 每次都不一样的数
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
    // 新照片等手离开了才切过去：松手就算离开，走的次序才每次都一样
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

  /// 探测都回来，该写的都写完
  Future<void> _finish() async {
    for (final waiting in probing.values) {
      waiting.complete();
    }
    probing.clear();
    await pumpEventQueue(times: 3);
    await sidecar.settle();
  }

  void _session(bool on) => (c.read(tetherSessionNotifierProvider.notifier) as _FakeSession).connect(on);

  // ── 照片 ──

  File _sidecarOf(String path) => File(SidecarV2Io.sidecarPath(path));

  void _write(String path, Map<String, Object?> params) =>
      _sidecarOf(path).writeAsStringSync(jsonEncode({'version': 1, 'params': params, 'rating': 3, 'flag': 'none'}));

  /// 一张新照片：一半没有编辑文件，别的有编辑、只打过星，或者读不出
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

  /// 来一张新照片，等它进了列表。手按着时切过去要等到松手，不等。返回它的路径
  Future<String> _newShot() async {
    final twins = [
      for (final path in paths)
        if (path.endsWith('.jpg') && !paths.contains(p.setExtension(path, '.nef'))) p.basenameWithoutExtension(path),
    ];
    final twin = twins.isNotEmpty && chance(50);
    final path = _photo(twin ? pick(twins) : 'p${++_names}', raw: twin || chance(60));
    // 联机来的探测得到：沿用这一组的要等它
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

  // ── 一步 ──

  EditDocument _changed(EditDocument d) => d.copyWith(develop: pick(_fields)(d.develop, value()));

  /// 还没定下来的一笔，之后改写历史时定下来（像污点修复搜到源点）
  static EditDocument _settled(EditDocument d) =>
      d.develop.denoiseColor == 1 ? d.copyWith(develop: d.develop.copyWith(denoiseColor: 2)) : d;

  Future<void> _step() async {
    final before = {for (final path in paths) path: saved(path)};
    final current = active;
    // 自己换掉的几张不查
    final replaced = <String>{};
    Map<String, DevelopParams>? restored;
    EditDocument? edited;
    final String what;
    switch (random.nextInt(100)) {
      case < 20:
        final path = pick(paths), decodes = chance(60);
        what = '选 ${p.basename(path)}${decodes ? '，解码完' : ''}';
        _select(path);
        if (decodes) c.read(_decoding.notifier).finish(path);
      case < 25:
        what = '解码完';
        if (current != null) c.read(_decoding.notifier).finish(current);
      case < 29:
        final path = pick(paths);
        what = '探测完 ${p.basename(path)}';
        probing.remove(path)?.complete();
      case < 48:
        what = '改一下';
        final state = c.read(documentProvider), canEdit = docs.canEdit;
        final next = canEdit ? _changed(state.doc!) : null;
        docs.apply((_) => next!);
        if (canEdit && !state.inTransaction && !c.read(isUserDraggingSliderProvider)) edited = next;
      case < 53:
        what = '改一下，撤销';
        docs.commit();
        final base = {for (final path in paths) path: saved(path)};
        final length = c.read(documentProvider).history.length;
        docs.apply(_changed);
        if (c.read(documentProvider).history.length > length) {
          docs.undo();
          restored = base;
        }
      case < 57:
        what = '重置';
        docs.apply((d) => EditDocument.original(d.source));
      case < 60:
        what = '按下滑块';
        c.read(isUserDraggingSliderProvider.notifier).set(true);
      case < 65:
        what = '拖一下';
        docs.edit(_changed);
      case < 69:
        what = '松开滑块';
        c.read(isUserDraggingSliderProvider.notifier).set(false);
      case < 75:
        what = '撤销';
        docs.undo();
      case < 78:
        what = '重做';
        docs.redo();
      case < 80:
        what = '一笔没定下来的';
        docs.apply((d) => d.copyWith(develop: d.develop.copyWith(denoiseColor: 1)));
      case < 82:
        what = '改写历史';
        docs.rewriteHistory(_settled);
      case < 84:
        final on = !c.read(preserveParamsProvider);
        what = '同步模式 $on';
        c.read(preserveParamsProvider.notifier).set(on);
      case < 85:
        final on = c.read(tetherSessionNotifierProvider) == null;
        what = '相机 $on';
        _session(on);
      case < 89 when paths.length < 8:
        what = '新照片 ${p.basename(await _newShot())}';
      case < 90 when paths.length < 8:
        await _import(1 + random.nextInt(2));
        what = '导入 ${p.basename(active!)}';
      case < 97:
        final targets = {
          for (final path in paths)
            if (chance(50) && SourceProbe.peek(path) != null) path,
        };
        what = '批量同步 ${targets.map(p.basename)}';
        docs.commit();
        final source = c.read(documentProvider).doc;
        if (source != null) {
          await shots.syncToPaths(targets, source, {SyncItem.tone, if (chance(50)) SyncItem.presence});
        }
        replaced.addAll(targets);
      case < 99:
        final path = pick(paths);
        what = '重新读取 ${p.basename(path)}';
        if (SourceProbe.peek(path) != null) {
          await sidecar.settle();
          if (_sidecarOf(path).existsSync()) _sidecarOf(path).deleteSync();
          if (chance(50)) _write(path, {'exposure': value()});
          await sidecar.reload(path);
          replaced.add(path);
        }
      default:
        final path = pick(paths);
        what = '放弃读不出的 ${p.basename(path)}';
        await sidecar.discardCorrupt(path);
    }
    await pumpEventQueue(times: 4);
    log.add('$what；当前 ${active == null ? null : p.basename(active!)}');
    _check(before, current, replaced, restored);
    if (edited != null && c.read(documentProvider).doc?.develop != edited.develop) _fail('④ 改的一下丢了');
  }

  // ── 查 ──

  Never _fail(String what) => fail('种子 $seed：$what\n  ${log.join('\n  ')}');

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
      if (old != before[current]) _fail('① ${p.basename(path)} 自己的编辑被换掉了');
    }
    for (final MapEntry(key: path, value: old) in {...?restored}.entries) {
      if (path != current && old != DevelopParams.neutral && old != saved(path)) {
        _fail('③ ${p.basename(path)} 没有回到原来的');
      }
    }
    final state = c.read(documentProvider);
    final path = state.path;
    if (path != null && state.doc != null && !state.inTransaction && state.doc!.develop != saved(path)) {
      _fail('② 画面和列表不一样：${p.basename(path)}');
    }
  }

  Future<void> _checkDisk() async {
    for (final path in paths) {
      if (!sidecar.acceptsEdits(path)) continue;
      final onDisk = switch (await SidecarV2Io.read(path, source: grids[path]!)) {
        SidecarV2Absent() => DevelopParams.neutral,
        SidecarV2Loaded(:final file) => file.document.develop,
        SidecarV2Failed(:final failure) => _fail('⑤ ${p.basename(path)} 读不出：$failure'),
      };
      if (onDisk != saved(path)) _fail('⑤ ${p.basename(path)} 磁盘上的和内存里的不一样');
    }
  }
}
