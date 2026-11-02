// sidecar 加载状态（03-architecture §3.5.9 记下的丢数据路径）
//
// 用真实文件和真实调用路径：导入（ShotsNotifier.addFiles）、切图
// （selectShotProvider）、编辑（CurrentParamsNotifier.update）、改星级
// （ShotsNotifier.updateRating）、打开「自动保存编辑」（sidecarEnabledProvider）、
// 重新读取（SidecarSyncNotifier.reload）。每个用例在修复前都会失败：sidecar 被删除，
// 或被「中性参数 + 这次改动」覆盖，或切图时被改写。

import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/models/adjustment_params.dart';
import 'package:e4pix/persistence/sidecar_envelope.dart';
import 'package:e4pix/services/export/sidecar_service.dart';
import 'package:e4pix/state/providers.dart';

import 'helpers/sidecar_helpers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late ProviderContainer c;
  late List<SidecarNotice> notices;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('e4pix_sidecar_state_');
    c = ProviderContainer();
    c.listen(currentParamsNotifierProvider, (_, _) {});
    notices = [];
    final sub = SidecarService.notices.listen(notices.add);
    addTearDown(() async {
      await c.read(sidecarSyncProvider.notifier).settle();
      c.dispose();
      await sub.cancel();
      if (await dir.exists()) await dir.delete(recursive: true);
    });
  });

  String photo(String name) {
    final path = p.join(dir.path, name);
    File(path).writeAsBytesSync([0, 1, 2, 3]);
    return path;
  }

  File sidecarOf(String path) => File(SidecarService.sidecarPath(path));

  /// 别的程序 / 上次会话写下的 sidecar
  List<int> putSidecar(String path, {double exposure = 1.0, int rating = 3}) {
    sidecarOf(path).writeAsStringSync(
      jsonEncode({
        'version': kSidecarVersion,
        'params': AdjustmentParams(exposure: exposure).toJson(),
        'rating': rating,
        'flag': 'none',
      }),
    );
    return sidecarOf(path).readAsBytesSync();
  }

  Map<String, dynamic> onDisk(String path) =>
      jsonDecode(sidecarOf(path).readAsStringSync()) as Map<String, dynamic>;

  ShotsNotifier shots() => c.read(shotsNotifierProvider.notifier);
  SidecarSyncNotifier sync() => c.read(sidecarSyncProvider.notifier);
  SidecarStatus status(String path) => sync().statusOf(path);
  Future<void> import(List<String> paths) => shots().addFiles(paths);
  void select(String path) =>
      c.read(selectShotProvider)(shots().shotByPath(path)!);
  void edit(double exposure) => c
      .read(currentParamsNotifierProvider.notifier)
      .update(
        c.read(currentParamsNotifierProvider).copyWith(exposure: exposure),
      );
  Future<void> setAutoSave(bool on) =>
      c.read(sidecarEnabledProvider.notifier).set(on);
  Future<void> settle() async {
    await sync().settle();
    // 提示走 broadcast stream，下一个微任务才送到
    await Future<void>.delayed(Duration.zero);
  }

  List<String> noticed<T extends SidecarNotice>() =>
      notices.whereType<T>().map((n) => n.rawPath).toList();

  test('未读：「自动保存编辑」关闭时导入，打开后补读；切图不会删掉它', () async {
    final a = photo('a.jpg'), b = photo('b.jpg');
    final original = putSidecar(b);
    await setAutoSave(false);
    await import([a, b]);
    expect(status(b), isA<SidecarNotLoaded>());

    await setAutoSave(true);
    await settle();
    expect(status(b), isA<SidecarLoaded>());
    expect(shots().shotByPath(b)!.params.exposure, 1.0);
    expect(shots().shotByPath(b)!.rating, 3);

    edit(0.5); // 当前图是 a
    select(b);
    await settle();
    expect(sidecarOf(b).readAsBytesSync(), original);
    expect(c.read(currentParamsNotifierProvider).exposure, 1.0);
  });

  test('「自动保存编辑」关着时重启：第一次导入也不读 sidecar（S8 B5）', () async {
    // 重启：偏好里存的是「关」，新容器里还没有人读过这个开关（设置页没打开过）。
    // 开关先给默认值「开」、偏好是异步读回来的；以前导入在这之前就判断了开关，
    // 同一批的第一个文件读了 sidecar，其余的没读
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    c.dispose();
    c = ProviderContainer();

    final a = photo('a.jpg'), b = photo('b.jpg');
    final onDiskA = putSidecar(a);
    putSidecar(b);
    await import([a, b]);
    for (final path in [a, b]) {
      expect(status(path), isA<SidecarNotLoaded>(), reason: path);
      expect(shots().shotByPath(path)!.params, AdjustmentParams.neutral);
      expect(shots().shotByPath(path)!.rating, 0);
    }
    expect(c.read(sidecarEnabledProvider), isFalse);

    edit(0.5); // 当前图是 a
    await settle();
    expect(sidecarOf(a).readAsBytesSync(), onDiskA, reason: '关着时不写');
  });

  test('暂时读不出：保持读取失败，切图、改星级都不写不删；重新读取后恢复', () async {
    final a = photo('a.jpg'), b = photo('b.jpg');
    final original = putSidecar(b);
    final unlock = await lockForRead(sidecarOf(b).path);
    if (unlock == null) {
      markTestSkipped('无法在本平台 / 当前用户下让文件暂时读不出');
      return;
    }
    try {
      await import([a, b]);
    } finally {
      await unlock();
    }
    expect(status(b), isA<SidecarLoadFailed>());
    expect(
      (status(b) as SidecarLoadFailed).failure,
      SidecarReadFailure.unreadable,
    );
    expect(noticed<SidecarReadFailedNotice>(), [b]);

    edit(0.5);
    select(b);
    await settle();
    expect(sidecarOf(b).readAsBytesSync(), original, reason: '切图不能删除');

    shots().updateRating(b, 5);
    await settle();
    expect(sidecarOf(b).readAsBytesSync(), original, reason: '改星级不能覆盖');
    expect(status(b), isA<SidecarLoadFailed>());

    await sync().reload(b);
    expect(status(b), isA<SidecarLoaded>());
    expect(shots().shotByPath(b)!.rating, 3, reason: '以磁盘为准');
    expect(c.read(currentParamsNotifierProvider).exposure, 1.0);

    shots().updateRating(b, 4);
    await settle();
    expect(onDisk(b)['rating'], 4, reason: '重新读到之后照常保存');
    expect(onDisk(b)['params']['exposure'], 1.0);
  });

  test('读时文件尚不存在：之后出现的 sidecar 切图不删、改星级不覆盖', () async {
    final a = photo('a.jpg'), b = photo('b.jpg');
    await import([a, b]);
    expect(status(b), isA<SidecarAbsent>());

    final appeared = putSidecar(b, exposure: 1.0, rating: 2);
    edit(0.5);
    select(b);
    await settle();
    expect(sidecarOf(b).readAsBytesSync(), appeared, reason: '切图不能删除');

    shots().updateRating(b, 4);
    await settle();
    expect(sidecarOf(b).readAsBytesSync(), appeared, reason: '改星级不能覆盖');
    expect(status(b), isA<SidecarConflict>());
    expect(
      (status(b) as SidecarConflict).kind,
      SidecarConflictKind.changedOnDisk,
    );
    expect(noticed<SidecarConflictNotice>(), [b]);

    edit(0.7);
    await settle();
    expect(sidecarOf(b).readAsBytesSync(), appeared, reason: '对不上之后不再写');

    await sync().reload(b);
    expect(status(b), isA<SidecarLoaded>());
    expect(shots().shotByPath(b)!.rating, 2);
    expect(c.read(currentParamsNotifierProvider).exposure, 1.0);
  });

  test('读之后被外部修改：编辑不覆盖，重新读取载入磁盘上的版本', () async {
    final b = photo('b.jpg');
    putSidecar(b);
    await import([b]);
    expect(status(b), isA<SidecarLoaded>());

    final changed = putSidecar(b, exposure: 2.0, rating: 1);
    edit(1.5);
    await settle();
    expect(sidecarOf(b).readAsBytesSync(), changed);
    expect(status(b), isA<SidecarConflict>());
    expect(noticed<SidecarConflictNotice>(), [b]);

    await sync().reload(b);
    expect(c.read(currentParamsNotifierProvider).exposure, 2.0);
    expect(shots().shotByPath(b)!.rating, 1);
  });

  test('关闭期间改过的图：打开后两边都不覆盖，记为对不上', () async {
    final b = photo('b.jpg');
    final original = putSidecar(b);
    await setAutoSave(false);
    await import([b]);
    shots().updateRating(b, 2);

    await setAutoSave(true);
    await settle();
    expect(status(b), isA<SidecarConflict>());
    expect(
      (status(b) as SidecarConflict).kind,
      SidecarConflictKind.editedWhileOff,
    );
    expect(noticed<SidecarConflictNotice>(), [b]);
    expect(shots().shotByPath(b)!.rating, 2, reason: '内存里的修改也不丢');

    shots().updateRating(b, 3);
    await settle();
    expect(sidecarOf(b).readAsBytesSync(), original);
  });

  test('切图不写入：浏览已读到的图不改写 sidecar', () async {
    final a = photo('a.jpg'), b = photo('b.jpg');
    final originalA = putSidecar(a);
    final originalB = putSidecar(b, exposure: 2.0);
    await import([a, b]);
    select(b);
    select(a);
    await settle();
    expect(sidecarOf(a).readAsBytesSync(), originalA);
    expect(sidecarOf(b).readAsBytesSync(), originalB);
  });

  test('删除只发生在已读到之后、用户把参数改回默认时', () async {
    final b = photo('b.jpg');
    putSidecar(b, rating: 0);
    await import([b]);
    edit(0.4);
    await settle();
    expect(onDisk(b)['params']['exposure'], 0.4);

    edit(0);
    await settle();
    expect(sidecarOf(b).existsSync(), isFalse);
    expect(status(b), isA<SidecarAbsent>());

    edit(0.2);
    await settle();
    expect(onDisk(b)['params']['exposure'], 0.2, reason: '删除后可以再写');
  });
}
