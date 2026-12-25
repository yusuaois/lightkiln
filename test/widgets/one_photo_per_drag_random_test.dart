// 「一次拖动只属于一张照片」的随机测试：照片列表、文档、历史、编辑文件的读写、调度器都是真的；「解码完成」、尺寸的探测由测试给。
//
// 每个种子随机地走一串：选照片、解码完、按下 / 拖 / 松开滑块、拖曲线（自己开事务的那一种，有时两根手指）、点一下、撤销、重做、点历史、
// 重新读取、批量同步、来新照片（有时是同名的 RAW）、开关裁剪。旁边用一份只有规矩的模型走同样的一串，每一步之后比：
// 每张照片的调整、当前照片的整条历史和位置、当前是哪一张。走完、都写完之后，磁盘上的编辑和内存里的一样。
// 种子固定，失败时写出种子和走过的每一步。要走得更久：--dart-define=DRAG_SEEDS=… --dart-define=DRAG_STEPS=…
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/constants/raw_formats.dart';
import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/models/sync_options.dart';
import 'package:e4pix/persistence/codec_v2/sidecar_v2_io.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';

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
    test('随机地走：第 ${group + 1} 组种子', () async {
      for (var seed = _base + group; seed < _base + _seeds; seed += _groups) {
        await _Walk(seed).run();
      }
    }, timeout: const Timeout(Duration(minutes: 2 + _seeds ~/ 200)));
  }
}

/// 一张照片在模型里的样子
class _Photo {
  /// 历史，第一条是打开时的；null = 还没有文档
  List<DevelopParams>? history;
  int index = 0;

  /// 列表里的（写回过的）；null = 还没有写回过
  DevelopParams? saved;

  /// 现在的这一条历史就是列表里的那一份。重新读取之后不是，切走再回来历史从头开始
  bool attached = true;

  DevelopParams? get now => history?[index];
}

/// 手上的拖动
class _Drag {
  _Drag(this.photo, {required this.curve});

  /// 按下时的照片
  final String? photo;
  final bool curve;

  /// 曲线的事务编号
  int? tx;

  /// 滑块那一页在按下时的整份参数：面板写的是它，不是现在的文档
  DevelopParams? panel;

  /// 还作数吗：换了照片、撤销了、重新读取了，就不作数了
  bool alive = true;

  /// 事务里现在的值；null = 还没有拖过
  DevelopParams? value;
}

class _Walk {
  _Walk(this.seed) : random = math.Random(seed);

  final int seed;
  final math.Random random;
  final log = <String>[];
  final model = <String, _Photo>{};
  _Drag? drag;

  /// 又按下了一条曲线之后，先按着的那几根手指：还在动、还没松，但都不作数了
  final older = <_Drag>[];
  String? active;
  bool cropping = false;

  /// 手按着时来的、等着切过去的
  String? waiting;
  bool keepsHistory = true;

  late final dir = Directory.systemTemp.createTempSync('e4pix_drag_random_');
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
      _check('导入 ${fresh.map(p.basename)}');
      for (var i = 0; i < _steps; i++) {
        final what = await _step();
        await pumpEventQueue(times: 5);
        _check(what);
      }
      while (held) {
        _release();
      }
      await pumpEventQueue(times: 5);
      _check('放手');
      await sidecar.settle();
      await _checkDisk();
    } finally {
      await sidecar.settle();
      c.dispose();
      dir.deleteSync(recursive: true);
    }
  }

  // ── 照片 ──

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

  // ── 模型 ──

  /// 记一条历史
  void _record(_Photo photo, DevelopParams next) {
    if (photo.now == next) return;
    photo.history = [...photo.history!.take(photo.index + 1), next];
    photo
      ..index = photo.history!.length - 1
      ..saved = next
      ..attached = true;
  }

  /// 事务结束：还作数、拖过，就在按下时的那张上记一条
  void _commit() {
    final d = drag;
    if (d == null || !d.alive) return;
    // 曲线的事务结束就没有了；滑块松手之前还能再开一个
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
    // 没有写回过的、重新读取过的，回来时历史从头开始
    if (current case final photo? when photo.saved == null || !photo.attached) photo.history = null;
    waiting = null;
    cropping = false;
    _opened();
  }

  /// 当前这张知道尺寸了、有文档了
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

  /// 来了 [path]：切不切过去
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

  // ── 一步 ──

  /// 松开一根手指，回它还作不作数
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

  /// 按下一条曲线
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
        // 没有文档的照片解码完之前不能改
        _switched(path);
        c.read(selectShotProvider)(shots.shotByPath(path)!);
        return '选 ${p.basename(path)}';
      case < 19:
        if (active == null) return '—';
        c.read(_decoding.notifier).finish(active!);
        _opened();
        return '解码完';
      case < 27 when !held:
        c.read(isUserDraggingSliderProvider.notifier).set(true);
        drag = _Drag(active, curve: false)..panel = photo?.now;
        return '按下滑块';
      case < 33 when !held:
        _press();
        return '按下曲线${drag!.tx == null ? '，不能改' : ''}';
      case < 31 when drag?.curve ?? older.isNotEmpty:
        // 又一根手指按下另一条曲线：前一根拖到这里为止
        if (drag case final d?) {
          _commit();
          d.alive = false;
          older.add(d);
        }
        _press();
        return '再按下一条曲线';
      case < 58 when held:
        final d = older.isNotEmpty && (drag == null || chance(40)) ? pick(older) : drag!;
        // 一半写按下时的整份参数加这一项（面板），一半只改这一项
        final base = !d.curve && d.panel != null && chance(50) ? d.panel : null;
        final next = _bump(base ?? d.value ?? photo?.now ?? DevelopParams.neutral);
        if (d.curve) {
          final there = d.tx != null && docs.previewIn(d.tx!, (doc) => doc.copyWith(develop: next));
          if (there != d.alive) _fail('previewIn 回 $there，应当是 ${d.alive}');
        } else {
          docs.edit((doc) => doc.copyWith(develop: next));
        }
        if (d.alive && photo?.now != null) d.value = next;
        return '拖一下${d.alive ? '' : '（不作数了）'}';
      case < 68 when held:
        return '松手${_release() ? '' : '（不作数了）'}';
      case < 74:
        _commit();
        _jumped(photo, photo == null ? 0 : photo.index - 1);
        docs.undo();
        return '撤销';
      case < 78:
        _commit();
        _jumped(photo, photo == null ? 0 : photo.index + 1);
        docs.redo();
        return '重做';
      case < 81 when photo?.history != null:
        // 点历史面板里的一条：提交之后按那一条的位置跳
        final i = random.nextInt(photo!.history!.length);
        _commit();
        _jumped(photo, i);
        docs.jumpTo(i);
        return '点第 $i 条历史';
      case < 86 when !held:
        final next = photo?.now == null ? null : _bump(photo!.now!);
        docs.apply((doc) => doc.copyWith(develop: next));
        if (next != null) _record(photo!, next);
        return '点一下';
      case < 89:
        cropping = !cropping && photo?.now != null;
        c.read(cropEditModeProvider.notifier).set(cropping);
        return '裁剪 $cropping';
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
      // 手上那一下丢掉，载入的算一条历史
      drag
        ?..value = null
        ..alive = false;
      if (photo.history == null) {
        // 还没解码完，尺寸以前见过的话现在就有文档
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
    return '重新读取 ${p.basename(path)}${v == null ? '（没有了）' : ''}';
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
      if (next.exposure != source.exposure) _fail('同步没有换上 ${p.basename(path)}');
      if (old == next) continue;
      photo
        ..history = [...before, next]
        ..index = photo.history!.length - 1
        ..saved = next
        ..attached = true;
      synced.add(path);
    }
    return '批量同步 ${targets.map(p.basename)}';
  }

  /// 批量同步过的：关着「保留编辑历史」也留着历史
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
    // 手按着时它要等到松手才回来：不等它，等它进了列表就接着走
    shots.onNewShot(File(path)).ignore();
    for (var i = 0; i < 200 && !paths.contains(path); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    if (!paths.contains(path)) _fail('${p.basename(path)} 没有进列表');
    final replacesActive = replaces.contains(active);
    if (replacesActive) _commit();
    if (waiting != null && replaces.contains(waiting)) waiting = null;
    _arrived(path, replacesActive: replacesActive);
    replaces.forEach(model.remove);
    return '新照片 ${p.basename(path)}${replaces.isEmpty ? '' : '（顶掉 ${replaces.map(p.basename)}）'}';
  }

  // ── 查 ──

  Never _fail(String what) => fail('种子 $seed：$what\n  ${log.join('\n  ')}');

  String _show(DevelopParams? d) => d == null ? 'null' : '(${d.exposure}, ${d.contrast}, ${d.saturation})';

  void _check(String what) {
    log.add('$what；当前 ${active == null ? null : p.basename(active!)}');
    if (paths.toSet().difference(model.keys.toSet()).isNotEmpty || model.length != paths.length) {
      _fail('列表里是 ${paths.map(p.basename)}，应当是 ${model.keys.map(p.basename)}');
    }
    final shown = c.read(activeShotPathProvider);
    if (shown != active) _fail('当前是 $shown，应当是 $active');
    if (c.read(cropEditModeProvider) != cropping) _fail('裁剪开着：${!cropping}，应当是 $cropping');
    for (final path in paths) {
      final saved = shots.shotByPath(path)!.document?.develop;
      final want = model[path]!.saved;
      if ((saved ?? DevelopParams.neutral) != (want ?? DevelopParams.neutral)) {
        _fail('${p.basename(path)} 是 ${_show(saved)}，应当是 ${_show(want)}');
      }
    }
    final state = c.read(documentProvider);
    final photo = current;
    if (state.path != active) _fail('文档是 ${state.path} 的');
    final d = drag;
    final want = d != null && d.alive && d.value != null ? d.value : photo?.now;
    if (state.doc?.develop != want) _fail('画面上是 ${_show(state.doc?.develop)}，应当是 ${_show(want)}');
    final history = [for (final e in state.history) e.doc.develop], wanted = photo?.history ?? const [];
    if (history.length != wanted.length || state.index != (photo?.history == null ? 0 : photo!.index)) {
      _fail('历史 ${history.length} 条、在第 ${state.index} 条，应当是 ${wanted.length} 条、第 ${photo?.index} 条');
    }
    for (var i = 0; i < history.length; i++) {
      if (history[i] != wanted[i]) _fail('第 $i 条历史是 ${_show(history[i])}，应当是 ${_show(wanted[i])}');
    }
    if (scheduler.interacting != held) _fail('interacting 是 ${!held}');
  }

  Future<void> _checkDisk() async {
    for (final path in paths) {
      final onDisk = switch (await SidecarV2Io.read(path, source: _source)) {
        SidecarV2Absent() => DevelopParams.neutral,
        SidecarV2Loaded(:final file) => file.document.develop,
        SidecarV2Failed(:final failure) => _fail('${p.basename(path)} 读不出：$failure'),
      };
      final want = model[path]!.saved ?? DevelopParams.neutral;
      if (onDisk != want) _fail('${p.basename(path)} 磁盘上是 ${_show(onDisk)}，应当是 ${_show(want)}');
    }
  }
}
