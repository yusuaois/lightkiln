// 进后台、退出时立即把等着的保存写盘（阶段 6 审查的收尾，最后一轮第 3 项）
//
// 修改提交之后的保存是防抖的（`SidecarWriter`，500 ms）。进了后台的进程随时可能被冻结或杀掉（Android 从最近任务
// 划掉、系统回收内存）；确认退出之后 Windows 的窗口马上关、Android 的 activity 马上 finish。原来这两种时候只提交
// 事务，保存还在防抖里等着：最后 500 ms 之内的修改丢了。
//
// 规则：
//   - 生命周期变成 hidden / paused / detached：提交开着的事务，然后把等着的保存全部立即写盘（不等防抖）；
//   - 退出确认之后（Windows 关窗口走 `didRequestAppExit`，Android 返回键 / 手势走 `DevelopScreen` 的 `PopScope`，
//     两条路都只经过 `AppExitGuard.confirmExit`）：提交、写盘、**写完才退出**；
//   - 以前没存上的，进后台、退出时都再试一次；
//   - 写盘失败不是静默的：照平时的规则提示（`SidecarService.notices`，界面上是提示条）。退出时提示条来不及看，
//     所以还有没存上的、或者 15 秒还没写完，就另外问一次「仍然退出？」。
//
// 真实的 `DocumentNotifier`、`SidecarSyncNotifier`、文件读写。测试在 `testWidgets` 的假时钟里：防抖的 500 ms
// 计时器是假的，这里**从不推进假时钟**（`pump()` 不带时长），所以磁盘上出现了这次修改只能是因为立即写了盘。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/services/export/sidecar_service.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/app/app_exit_guard.dart';

const _grid = SourceInfo(800, 600);

void main() {
  late ProviderContainer c;
  late Directory dir;

  setUp(() async {
    // 自动保存开着；退出不弹确认（弹窗的那一条单独测）
    SharedPreferences.setMockInitialValues({'skip_exit_confirm': true});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('e4pix_exit_flush_');
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    addTearDown(() {
      SourceProbe.debugOverride = null;
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException catch (_) {}
    });
  });

  /// 让真实的异步（文件读写、isolate）走一段，再把假时钟区里排着的微任务走完。**假时钟不动**
  Future<void> step(WidgetTester tester) async {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump();
  }

  /// 等 [done] 成立（真实时间，最多 [seconds] 秒）
  Future<bool> until(WidgetTester tester, bool Function() done, {int seconds = 10}) async {
    final sw = Stopwatch()..start();
    while (!done()) {
      if (sw.elapsed.inSeconds >= seconds) return false;
      await step(tester);
    }
    return true;
  }

  /// 导入并选中一张（假字节的）图，等它的 sidecar 状态和「不再询问」的偏好读完
  Future<String> open(WidgetTester tester, String name) async {
    final path = p.join(dir.path, name);
    await tester.runAsync(() async {
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([path]);
      c.read(skipExitConfirmProvider);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    c.read(selectShotProvider)(c.read(shotsNotifierProvider.notifier).shotByPath(path)!);
    expect(c.read(skipExitConfirmProvider), isTrue);
    return path;
  }

  Future<void> pumpGuard(WidgetTester tester) => tester.pumpWidget(
    UncontrolledProviderScope(
      container: c,
      child: const MaterialApp(home: AppExitGuard(child: Scaffold(body: SizedBox.shrink()))),
    ),
  );

  DocumentNotifier docs() => c.read(documentProvider.notifier);
  EditDocument Function(EditDocument) setExposure(double v) =>
      (d) => d.copyWith(develop: d.develop.copyWith(exposure: v));

  /// 磁盘上现在的 sidecar 里的曝光（文件不存在、正在写时为 null）。**不**催保存
  double? exposureOnDisk(String path) {
    final f = File(SidecarService.sidecarPath(path));
    try {
      if (!f.existsSync()) return null;
      final json = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
      return (((json['document'] as Map)['develop'] as Map)['exposure'] as num?)?.toDouble();
    } on FormatException catch (_) {
      return null;
    } on FileSystemException catch (_) {
      return null;
    }
  }

  /// 发出退出请求（Windows 关窗口时引擎问的那一次），等到有答复。[onDialog]：弹窗出来之后要做的（点哪个按钮）
  Future<AppExitResponse> requestExit(WidgetTester tester, {Future<void> Function()? onDialog}) async {
    AppExitResponse? response;
    tester.binding.handleRequestAppExit().then((r) => response = r);
    await tester.pump();
    if (onDialog != null) {
      expect(await until(tester, () => find.byType(AlertDialog).evaluate().isNotEmpty), isTrue, reason: '应该弹窗');
      await onDialog();
    }
    expect(await until(tester, () => response != null), isTrue, reason: '退出请求没有答复');
    return response!;
  }

  for (final state in const [AppLifecycleState.hidden, AppLifecycleState.paused, AppLifecycleState.detached]) {
    testWidgets('改一个参数 → 生命周期变成 ${state.name}：不等 500 ms，磁盘上的 sidecar 已经有这次修改', (tester) async {
      final path = await open(tester, 'a.jpg');
      await pumpGuard(tester);
      docs().apply(setExposure(0.7));
      await tester.pump();
      expect(exposureOnDisk(path), isNull, reason: '保存还在防抖里等着');

      tester.binding.handleAppLifecycleStateChanged(state);
      expect(
        await until(tester, () => exposureOnDisk(path) == 0.7),
        isTrue,
        reason: '进后台时立即写盘（假时钟没有走：防抖的计时器不可能到点）',
      );

      // 回到前台再改、再进后台：同样
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      docs().apply(setExposure(-0.3));
      tester.binding.handleAppLifecycleStateChanged(state);
      expect(await until(tester, () => exposureOnDisk(path) == -0.3), isTrue);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    });
  }

  testWidgets('事务还开着（手指按着滑块）时进后台：先提交，这一步也写进磁盘', (tester) async {
    final path = await open(tester, 'a.jpg');
    await pumpGuard(tester);
    c.read(isUserDraggingSliderProvider.notifier).set(true);
    docs().edit(setExposure(0.4));
    expect(c.read(documentProvider).inTransaction, isTrue);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    expect(c.read(documentProvider).inTransaction, isFalse);
    expect(await until(tester, () => exposureOnDisk(path) == 0.4), isTrue);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  });

  testWidgets('退出确认之后（Windows 关窗口：didRequestAppExit）：写完才答应退出', (tester) async {
    final path = await open(tester, 'a.jpg');
    await pumpGuard(tester);
    docs().apply(setExposure(1.2));
    await tester.pump();
    expect(exposureOnDisk(path), isNull);

    expect(await requestExit(tester), AppExitResponse.exit);
    // 答应退出的时候已经在磁盘上了（这里没有再等）
    expect(exposureOnDisk(path), 1.2);
  });

  testWidgets('要确认时：点「取消」不退出，保存照旧走防抖；点「退出」才写盘、才退出', (tester) async {
    final path = await open(tester, 'a.jpg');
    c.read(skipExitConfirmProvider.notifier).set(false);
    await pumpGuard(tester);
    docs().apply(setExposure(0.25));

    var response = await requestExit(
      tester,
      onDialog: () async {
        expect(find.text('exitConfirmTitle'), findsOneWidget);
        await tester.tap(find.text('cancel'));
        await tester.pump();
      },
    );
    expect(response, AppExitResponse.cancel);
    for (var i = 0; i < 5; i++) {
      await step(tester);
    }
    expect(exposureOnDisk(path), isNull, reason: '没有退出：保存照旧走防抖');

    response = await requestExit(
      tester,
      onDialog: () async {
        await tester.tap(find.text('exit'));
        await tester.pump();
      },
    );
    expect(response, AppExitResponse.exit);
    expect(exposureOnDisk(path), 0.25);
  });

  testWidgets('事务开着时确认退出：先提交再写盘', (tester) async {
    final path = await open(tester, 'a.jpg');
    await pumpGuard(tester);
    docs().begin();
    docs().preview(setExposure(-1.5));

    expect(await requestExit(tester), AppExitResponse.exit);
    expect(c.read(documentProvider).inTransaction, isFalse);
    expect(exposureOnDisk(path), -1.5);
  });

  testWidgets('没有等着的保存：退出不被拖住；自动保存关着：不写', (tester) async {
    final path = await open(tester, 'a.jpg');
    await pumpGuard(tester);
    expect(await requestExit(tester), AppExitResponse.exit);
    expect(exposureOnDisk(path), isNull);

    await tester.runAsync(() => c.read(sidecarEnabledProvider.notifier).loaded);
    c.read(sidecarEnabledProvider.notifier).set(false);
    docs().apply(setExposure(0.9));
    expect(await requestExit(tester), AppExitResponse.exit);
    expect(exposureOnDisk(path), isNull, reason: '自动保存关着：退出时也不写');
  });

  testWidgets('写盘失败不是静默的：照平时的规则提示；退出时另外问一次「仍然退出？」', (tester) async {
    final path = await open(tester, 'a.jpg');
    await pumpGuard(tester);
    final notices = <SidecarNotice>[];
    final sub = SidecarService.notices.listen(notices.add);
    addTearDown(sub.cancel);
    // sidecar 的位置上是一个目录：写不进去
    Directory(SidecarService.sidecarPath(path)).createSync();
    docs().apply(setExposure(0.6));

    // 第一次：问「仍然退出？」，选取消 → 不退出
    var response = await requestExit(
      tester,
      onDialog: () async {
        expect(find.text('exitUnsavedTitle'), findsOneWidget);
        await tester.tap(find.text('cancel'));
        await tester.pump();
      },
    );
    expect(response, AppExitResponse.cancel);
    expect(notices, isNotEmpty, reason: '失败按平时的规则报出来（界面上是提示条）');
    expect(notices.every((n) => n.rawPath == path), isTrue);

    // 再改一次、再退出：还是写不进去，再问；选「仍然退出」→ 退出
    docs().apply(setExposure(0.65));
    response = await requestExit(
      tester,
      onDialog: () async {
        expect(find.text('exitUnsavedTitle'), findsOneWidget);
        await tester.tap(find.text('exitAnyway'));
        await tester.pump();
      },
    );
    expect(response, AppExitResponse.exit);

    // 没有新的修改，也还是没存上：再问，原因再提示一次
    notices.clear();
    response = await requestExit(
      tester,
      onDialog: () async {
        expect(find.text('exitUnsavedBody'), findsOneWidget);
        await tester.tap(find.text('cancel'));
        await tester.pump();
      },
    );
    expect(response, AppExitResponse.cancel);
    expect(notices.map((n) => n.rawPath), [path]);

    // 进后台时的失败同样走平时的提示（同一路径连续的相同失败只提示一次是阶段 2 的规则，这里换一个原因看）
    notices.clear();
    Directory(SidecarService.sidecarPath(path)).deleteSync();
    File(SidecarService.sidecarPath(path)).writeAsStringSync('{"someone else wrote this": true}');
    docs().apply(setExposure(0.8));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    expect(await until(tester, () => notices.isNotEmpty), isTrue, reason: '进后台时写不进去：照平时的规则提示');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(const SizedBox.shrink());
    c.dispose();
  });

  testWidgets('失败过一次，问题解除之后不再编辑：退出时写上了，不问', (tester) async {
    final path = await open(tester, 'a.jpg');
    await pumpGuard(tester);
    final notices = <SidecarNotice>[];
    final sub = SidecarService.notices.listen(notices.add);
    addTearDown(sub.cancel);
    final blocker = Directory(SidecarService.sidecarPath(path))..createSync();
    docs().apply(setExposure(0.6));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    expect(await until(tester, () => notices.isNotEmpty), isTrue);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    blocker.deleteSync();

    expect(await requestExit(tester), AppExitResponse.exit);
    expect(exposureOnDisk(path), 0.6);
    await tester.pumpWidget(const SizedBox.shrink());
    c.dispose();
  });

  testWidgets('写入一直没有结果：15 秒之后问；取消之后接着写，写成了', (tester) async {
    final path = await open(tester, 'a.jpg');
    await pumpGuard(tester);
    // 还没有文档的照片只打了星：写的时候要先读出尺寸，让它一直读不完
    final probe = Completer<SourceInfo?>();
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) => probe.future;
    c.read(shotsNotifierProvider.notifier).updateRating(path, 4);

    AppExitResponse? response;
    tester.binding.handleRequestAppExit().then((r) => response = r);
    await step(tester);
    await tester.pump(const Duration(milliseconds: 14900));
    expect(find.byType(AlertDialog), findsNothing);
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('exitStillSaving'), findsOneWidget);
    await tester.tap(find.text('cancel'));
    expect(await until(tester, () => response != null), isTrue);
    expect(response, AppExitResponse.cancel);

    probe.complete(_grid);
    final file = File(SidecarService.sidecarPath(path));
    expect(await until(tester, () => file.existsSync() && file.readAsStringSync().contains('"rating":4')), isTrue);
  });

  test('退出的两条路（Windows 关窗口、Android 返回键 / 手势）都只经过 AppExitGuard.confirmExit', () {
    // Android 的返回键 / 手势在 DevelopScreen 的 PopScope 里：整个 DevelopScreen 搭不进测试，这里从源码上核对它
    // 调的是 confirmExit（确认 + 提交 + 写盘），而不是只弹确认框
    final screen = File('lib/screens/develop_screen.dart').readAsStringSync();
    final popScope = screen.substring(screen.indexOf('onPopInvokedWithResult'));
    expect(popScope, contains('await AppExitGuard.confirmExit('));
    expect(RegExp(r'confirmed\)\s*SystemNavigator\.pop\(\)').hasMatch(popScope), isTrue);
    // 确认框不能单独调用（不带保存）
    final guard = File('lib/widgets/app/app_exit_guard.dart').readAsStringSync();
    expect(guard, contains('static Future<bool> _showExitConfirmDialog('));
    // lib/ 里没有别的地方能绕过它直接退出；「重启并更新」存好编辑才退出，见 update_flow_test.dart
    final direct = RegExp(r'SystemNavigator\.pop\(|exitApplication\(|\bexit\(\d');
    final hits = [
      for (final f in Directory('lib').listSync(recursive: true).whereType<File>())
        if (f.path.endsWith('.dart'))
          for (final (i, line) in f.readAsLinesSync().indexed)
            if (direct.hasMatch(line) && !line.trimLeft().startsWith('//'))
              '${f.path.replaceAll(r'\', '/')}:${i + 1}',
    ];
    expect(hits, hasLength(2), reason: '$hits');
    expect(hits, contains(startsWith('lib/screens/develop_screen.dart:')));
    expect(hits, contains(startsWith('lib/widgets/app/app_exit_guard.dart:')));
    expect('await quit();'.allMatches(guard), hasLength(1));
    expect(guard.indexOf('await quit();'), greaterThan(guard.indexOf("return refuse('updateUnsaved')")));
  });
}
