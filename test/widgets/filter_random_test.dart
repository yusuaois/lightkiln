// 筛选开着时只碰看得见的（随机地走）：真的开发页，真的照片列表、筛选、多选、按键；旁边一份只有规矩的模型，每一步之后比：
// 当前是哪一张、筛选是什么、选中了哪些、「全选」按钮是哪一种。种子固定；要走得更久：--dart-define=FILTER_SEEDS=…
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:e4pix/core/models/tethered_shot.dart';
import 'package:e4pix/state/providers.dart';

import '../helpers/develop_harness.dart';

const _seeds = int.fromEnvironment('FILTER_SEEDS', defaultValue: 10);
const _steps = int.fromEnvironment('FILTER_STEPS', defaultValue: 60);
const _base = int.fromEnvironment('FILTER_BASE');

class _Photo {
  _Photo(this.path);
  final String path;
  int rating = 0;
  ShotFlag flag = ShotFlag.none;
}

void main() {
  for (var seed = _base; seed < _base + _seeds; seed++) {
    testWidgets('随机地走：种子 $seed', (tester) async => _Walk(tester, seed).run());
  }
}

class _Walk {
  _Walk(this.tester, int seed) : random = math.Random(seed);

  final WidgetTester tester;
  final math.Random random;
  final log = <String>[];
  late final DevelopHarness h;
  late final dir = p.dirname(h.a);
  final photos = <_Photo>[];
  ShotFilter filter = const ShotFilter();
  String? active;
  bool multi = false;
  Set<String> selected = {};
  int names = 0;

  bool chance(int percent) => random.nextInt(100) < percent;
  T pick<T>(List<T> from) => from[random.nextInt(from.length)];
  String name(String? path) => path == null ? 'null' : p.basename(path);

  // ── 规矩 ──

  bool shows(_Photo x) =>
      x.rating >= filter.minRating &&
      (filter.flag != FlagFilter.pickOnly || x.flag == ShotFlag.pick) &&
      (filter.flag != FlagFilter.rejectHidden || x.flag != ShotFlag.reject);
  List<String> get visible => [for (final x in photos) if (shows(x)) x.path];
  int get at => photos.indexWhere((x) => x.path == active);

  /// 当前这张不合筛选了：后面最近的一张，后面没有就往前
  void leaveHidden() {
    selected = selected.intersection(visible.toSet());
    if (visible.isEmpty || shows(photos[at])) return;
    final here = at;
    active = [...photos.skip(here), ...photos.take(here).toList().reversed].firstWhere(shows).path;
  }

  void step(int delta) {
    if (visible.isEmpty) return;
    var i = at;
    do {
      i = (i + delta + photos.length) % photos.length;
    } while (!shows(photos[i]));
    active = photos[i].path;
  }

  // ── 走 ──

  ShotsNotifier get shots => h.c.read(shotsNotifierProvider.notifier);

  String file() {
    final path = p.join(dir, 'n${++names}.jpg');
    File(path).writeAsBytesSync([0, 1, 2, 3]);
    return path;
  }

  Future<String> act() async {
    final hidden = !shows(photos[at]);
    final next = pick([
      for (final (act, weight) in [
        (_step, !hidden ? 14 : (visible.length > 1 ? 60 : 4)),
        (_mark, 30),
        (_changeFilter, hidden ? 6 : 16),
        (_click, visible.isEmpty ? 0 : 6),
        (_toggleMulti, multi ? 2 : 10),
        (_toggleOne, multi && visible.isNotEmpty ? 6 : 0),
        (_toggleAll, multi ? 14 : 0),
        (_reload, photos.length > 1 ? 6 : 0),
        (_edit, 4),
        (_newShot, photos.length < 8 ? 3 : 0),
        (_import, photos.length < 8 ? 3 : 0),
      ])
        for (var i = 0; i < weight; i++) act,
    ]);
    return next();
  }

  Future<String> _step() async {
    final next = chance(50);
    await tester.sendKeyEvent(next ? LogicalKeyboardKey.arrowDown : LogicalKeyboardKey.arrowUp);
    step(next ? 1 : -1);
    return next ? '下一张' : '上一张';
  }

  /// 改星级或旗标。当前这张看不见时多改别的，走到「当前这张看不见、别的看得见」
  Future<String> _mark() async {
    final was = shows(photos[at]);
    final seen = photos.where((x) => x.path != active && shows(x)).toList();
    final x = chance(was ? 35 : 10) ? photos[at] : pick(seen.isNotEmpty && chance(60) ? seen : photos);
    if (!was && chance(70)) {
      shots.updateRating(x.path, x.rating = 3);
      shots.updateFlag(x.path, x.flag = ShotFlag.pick);
    } else if (chance(60)) {
      shots.updateRating(x.path, x.rating = random.nextInt(4));
    } else {
      shots.updateFlag(x.path, x.flag = pick(ShotFlag.values));
    }
    if (was) leaveHidden();
    selected = selected.intersection(visible.toSet());
    return '${name(x.path)} 改成 ${x.rating} 星、${x.flag.name}';
  }

  Future<String> _changeFilter() async {
    final n = h.c.read(shotFilterProvider.notifier);
    switch (random.nextInt(6)) {
      case 0:
        // 最严的：常常一张都看不见，当前这张就留在那里
        n.setMinRating(3);
        filter = filter.copyWith(minRating: 3);
        leaveHidden();
        n.setFlag(FlagFilter.pickOnly);
        filter = filter.copyWith(flag: FlagFilter.pickOnly);
      case 1 || 5:
        filter = filter.copyWith(minRating: (filter.minRating + 1 + random.nextInt(3)) % 4);
        n.setMinRating(filter.minRating);
      case 2 || 3:
        filter = filter.copyWith(flag: pick([...FlagFilter.values]..remove(filter.flag)));
        n.setFlag(filter.flag);
      default:
        filter = const ShotFilter();
        n.reset();
    }
    leaveHidden();
    return '筛选 ${filter.minRating} 星、${filter.flag.name}';
  }

  Future<String> _click() async {
    active = pick(visible);
    h.c.read(selectShotProvider)(shots.shotByPath(active!)!);
    return '点 ${name(active)}';
  }

  Future<String> _toggleMulti() async {
    multi = !multi;
    selected = {};
    h.c.read(exportSelectionNotifierProvider.notifier).toggleMode();
    return '多选 $multi';
  }

  Future<String> _toggleOne() async {
    final path = pick(visible);
    selected = selected.contains(path) ? ({...selected}..remove(path)) : {...selected, path};
    h.c.read(exportSelectionNotifierProvider.notifier).toggleShot(path);
    return '选上 / 去掉 ${name(path)}';
  }

  Future<String> _toggleAll() async {
    final all = visible.isNotEmpty && selected.length == visible.length;
    await tester.tap(find.byIcon(all ? Icons.deselect : Icons.select_all));
    selected = all ? {} : visible.toSet();
    return all ? '全不选' : '全选';
  }

  /// 磁盘上的编辑文件换了、重新读取：不是当前这张
  Future<String> _reload() async {
    final x = pick(photos.where((x) => x.path != active).toList());
    x.rating = random.nextInt(4);
    x.flag = pick(ShotFlag.values);
    shots.applySidecar(x.path, null, x.rating, x.flag);
    selected = selected.intersection(visible.toSet());
    return '${name(x.path)} 重新读取：${x.rating} 星、${x.flag.name}';
  }

  Future<String> _edit() async {
    final exposure = random.nextDouble();
    h.c.read(documentProvider.notifier).apply((d) => d.copyWith(develop: d.develop.copyWith(exposure: exposure)));
    return '改一下';
  }

  Future<String> _newShot() async {
    final path = file();
    await tester.runAsync(() => shots.onNewShot(File(path)));
    photos.add(_Photo(path));
    if (shows(photos.last)) active = path;
    return '新照片 ${name(path)}';
  }

  Future<String> _import() async {
    final given = {
      for (var i = 0; i < 1 + random.nextInt(3); i++) chance(50) ? pick(photos).path : file(),
    }.toList();
    await tester.runAsync(() => shots.addFiles(given));
    // 有新的就看新的
    final fresh = given.where((path) => !photos.any((x) => x.path == path)).toList();
    photos.addAll(fresh.map(_Photo.new));
    final from = fresh.isEmpty ? given : fresh, shown = from.where(visible.contains).firstOrNull;
    if (shown == null) filter = const ShotFilter();
    active = shown ?? from.first;
    return '导入 ${given.map(name)}';
  }

  Future<void> run() async {
    h = await DevelopHarness.pump(tester);
    photos.addAll([for (final s in h.c.read(shotsNotifierProvider)) _Photo(s.path)]);
    active = h.a;
    // 先有几张打过星、标过旗标的
    final more = [for (var i = 0; i < 3; i++) file()];
    await tester.runAsync(() => shots.addFiles(more));
    photos.addAll(more.map(_Photo.new));
    active = more.first;
    for (final x in photos) {
      shots.updateRating(x.path, x.rating = random.nextInt(4));
      shots.updateFlag(x.path, x.flag = pick(ShotFlag.values));
    }
    check('开始');
    for (var i = 0; i < _steps; i++) {
      final what = await act();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      check(what);
    }
    await h.finish();
  }

  void check(String what) {
    log.add('$what；当前 ${name(active)}，看得见 ${visible.map(name)}');
    void same(Object? got, Object? want, String of) {
      if ('$got' != '$want') fail('$of 是 $got，应当是 $want\n  ${log.join('\n  ')}');
    }

    same(tester.takeException(), null, '抛错');
    same([for (final s in h.c.read(shotsNotifierProvider)) name(s.path)], [for (final x in photos) name(x.path)], '列表');
    final f = h.c.read(shotFilterProvider);
    same((f.minRating, f.flag), (filter.minRating, filter.flag), '筛选');
    same(name(h.c.read(activeShotPathProvider)), name(active), '当前');
    same(name(h.c.read(activeFilePathProvider)), name(active), '画面');
    final s = h.c.read(exportSelectionNotifierProvider);
    same((s.multiSelectMode, s.selectedPaths.map(name).toList()..sort()), (multi, selected.map(name).toList()..sort()), '选中的');
    if (multi) {
      final all = visible.isNotEmpty && selected.length == visible.length;
      same(find.byIcon(Icons.deselect).evaluate().length, all ? 1 : 0, '「全不选」');
    }
  }
}
