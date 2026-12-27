import 'dart:async';
import 'dart:ui' show AppExitResponse, AppExitType;

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/camera/gphoto2_camera_controller.dart';
import '../../state/providers.dart';
import 'blocking_dialog.dart';

/// 全局退出拦截器：拦截窗口关闭请求，若有必要则弹出确认对话框；应用进后台、退出时把还没写盘的编辑写掉
///
/// 通过 [MaterialApp.builder] 放置在 Navigator 上方，确保任何界面下都能
/// 拦截退出请求 Android 返回键/手势由各页面的 [PopScope] 调用
/// [confirmExit] 复用同一套逻辑
///
/// **保存**（阶段 6 审查的收尾）：编辑提交之后的保存是防抖的（`SidecarWriter`，500 ms）。
/// - 生命周期变成 hidden / paused / detached（切到后台、最小化）：提交还开着的事务，把等着的保存立即写盘
///   （[_commitAndFlush]）。进了后台的进程随时可能被冻结或杀掉：Android 从最近任务里划掉、系统回收内存都
///   拦不住，靠的就是这一步——只要进后台之后进程还活着那几十毫秒，编辑就在磁盘上；
/// - 退出只有 [confirmExit] 这一个入口：确认之后提交、写盘、**写完**才答应退出；
/// - 以前没存上的，进后台、退出时都再试一次；
/// - 写不进去的照平时的规则提示（`SidecarService.notices` → 提示条）；退出时提示条来不及看，所以还有没存上的、
///   或者 [exitWait] 之内没有写完，就另外问一次「仍然退出？」。
///
/// **联机**：答应退出之前停掉相机和文件夹监听（[_stopTether]）。界面没了，原生那一边还在用相机的话，再打开、再连接
/// 时会闪退。
///
/// 拦不住也兜不住的：进程被直接结束（任务管理器、系统关机时不等应用）而且编辑是最后 500 ms 之内做的
class AppExitGuard extends ConsumerStatefulWidget {
  const AppExitGuard({super.key, required this.child});
  final Widget child;

  @override
  ConsumerState<AppExitGuard> createState() => _AppExitGuardState();

  /// 退出最多等保存这么久：文件夹连不上时，一张就可能卡几十秒
  static const exitWait = Duration(seconds: 15);

  /// 停联机最多等这么久；停的时候又改的，存盘也最多等这么久
  static const tetherWait = Duration(seconds: 5);

  /// 等了这么久还没好，盖一个「正在保存」
  static const _noticeAfter = Duration(seconds: 1);

  /// 正在走的那一次退出，跟着容器记
  static final _leaving = Expando<Future<bool>>();

  /// 退出的唯一入口（Windows 关窗口的 `didRequestAppExit`、Android 返回键 / 手势的 `PopScope`）：
  /// 确认 → 提交还开着的事务 → 把等着的保存立即写盘并等它写完 → 停联机。返回 `true` 才可以退出。
  ///
  /// 有编辑没存上（[SidecarSyncNotifier.flushAll] 返回 false，原因由提示条再说一次），或者等了 [exitWait]
  /// 还没写完时再问一次。没写完的在后面照写。
  ///
  /// 正在走的时候又来一次（再点一次关闭、再按返回）：不再走一遍，回那一次的结果
  static Future<bool> confirmExit(BuildContext context, WidgetRef ref) {
    // 之后有 await：WidgetRef 在控件卸载后不能再用，先把容器取出来
    final container = ProviderScope.containerOf(context, listen: false);
    return _leaving[container] ??= _confirmExit(
      context,
      ref,
      container,
    ).whenComplete(() => _leaving[container] = null);
  }

  static Future<bool> _confirmExit(BuildContext context, WidgetRef ref, ProviderContainer container) async {
    if (!await _showExitConfirmDialog(context, ref)) return false;
    if (!context.mounted) return false;
    var notice = _Notice(context, 'exitSaving');
    try {
      final saved = await _commitAndFlush(
        container,
        remind: true,
      ).then<bool?>((saved) => saved).timeout(exitWait, onTimeout: () => null);
      if (saved != true) {
        notice.close();
        if (!context.mounted) return false;
        final leave = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(tr('exitUnsavedTitle')),
            content: Text(tr(saved == null ? 'exitStillSaving' : 'exitUnsavedBody')),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: Text(tr('cancel')),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(tr('exitAnyway')),
              ),
            ],
          ),
        );
        if (leave != true || !context.mounted) return false;
        notice = _Notice(context, 'exitSaving');
      }
      await _stopTether(container);
      notice.close();
      if (saved == true && context.mounted) await _installOnExit(context, container);
      return true;
    } finally {
      notice.close();
    }
  }

  /// 下载好了没有点「重启并更新」的，趁退出装上，不重新打开。装不上照样退出
  static Future<void> _installOnExit(BuildContext context, ProviderContainer container) async {
    final update = container.read(updateProvider);
    if (update is! UpdateReady || !update.installsOnExit) return;
    final notice = _Notice(context, 'updateInstalling');
    try {
      await container
          .read(updateProvider.notifier)
          .install(reopen: false, language: Localizations.localeOf(context).languageCode)
          .timeout(exitWait);
    } on TimeoutException {
      debugPrint('[Update] 退出时没有装完');
    } finally {
      notice.close();
    }
  }

  /// 不再问，直接退出。测试里换掉
  @visibleForTesting
  static Future<void> Function() quit = () => ServicesBinding.instance.exitApplication(AppExitType.required);

  /// 「重启并更新」：先把编辑存好，再装下载好的新版本，装的时候盖住界面。还有事没做完、编辑没存上时不装，说出是哪一样
  static Future<void> restartToUpdate(BuildContext context, WidgetRef ref) async {
    final container = ProviderScope.containerOf(context, listen: false);
    final messenger = ScaffoldMessenger.of(context);
    final language = Localizations.localeOf(context).languageCode;
    void refuse(String key) => messenger.showSnackBar(SnackBar(content: Text(tr(key))));

    if (container.read(exportQueueProvider).any((j) => !j.isFinished)) return refuse('updateBusyExport');
    if (isTethering(container)) return refuse('updateBusyTether');
    // 「自动保存编辑」关着：和平时退出一样，先问
    if (!container.read(sidecarEnabledProvider) && container.read(shotsNotifierProvider).isNotEmpty) {
      if (!await _showExitConfirmDialog(context, ref) || !context.mounted) return;
    }
    final notice = _Notice(context, 'updateInstalling', after: Duration.zero);
    try {
      if (!await _commitAndFlush(container, remind: true).timeout(exitWait, onTimeout: () => false)) {
        return refuse('updateUnsaved');
      }
      await Gphoto2CameraController.stopDetecting();
      if (!await container.read(updateProvider.notifier).install(reopen: true, language: language)) return;
      await quit();
    } finally {
      notice.close();
    }
  }

  /// 停掉联机，再存一次：停的那几秒里界面还能改。出错、停不下来都不拦着退出。没有在联机时只结束还在看相机的进程
  static Future<void> _stopTether(ProviderContainer container) async {
    await Gphoto2CameraController.stopDetecting();
    if (!isTethering(container)) return;
    try {
      await stopTethering(container).timeout(tetherWait);
    } catch (e) {
      debugPrint('[Tether] 退出时没有停好：$e');
    }
    await _commitAndFlush(container).timeout(tetherWait, onTimeout: () => false);
  }

  /// 提交还开着的事务，然后把等着的保存立即写盘（不等防抖）。返回是不是都存上了
  static Future<bool> _commitAndFlush(ProviderContainer container, {bool remind = false}) {
    // 标志从 true 变 false 就是「松手」（提交由 DocumentNotifier 监听它完成）；不经过标志、
    // 直接 begin 的事务（曲线）由下一句提交
    container.read(isUserDraggingSliderProvider.notifier).set(false);
    container.read(documentProvider.notifier).commit();
    return container.read(sidecarSyncProvider.notifier).flushAll(remind: remind);
  }

  /// 退出确认弹窗
  ///
  /// 返回 `true` 表示用户确认退出，`false` 表示取消
  /// 会自动检查：
  /// - 是否有正在进行的导出任务（如有则显示警告）
  /// - 用户是否勾选了「不再询问」
  static Future<bool> _showExitConfirmDialog(
    BuildContext context,
    WidgetRef ref,
  ) async {
    // 检查是否有正在进行的导出任务
    final exportQueue = ref.read(exportQueueProvider);
    final hasActiveExports = exportQueue.where((j) => !j.isFinished).isNotEmpty;

    if (hasActiveExports) {
      final result = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(tr('exitConfirmTitle')),
          content: Text(tr('exitWithActiveExports')),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(tr('cancel')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(tr('exit')),
            ),
          ],
        ),
      );
      return result ?? false;
    }

    // 检查是否跳过确认
    final skip = ref.read(skipExitConfirmProvider);
    if (skip) return true;

    bool dontAskAgain = false;
    final result = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: Text(tr('exitConfirmTitle')),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(tr(ref.read(sidecarEnabledProvider) ? 'exitConfirmBody' : 'exitConfirmBodyNoSave')),
              const SizedBox(height: 12),
              Row(
                children: [
                  Checkbox(
                    value: dontAskAgain,
                    onChanged: (v) {
                      setDialogState(() => dontAskAgain = v ?? false);
                    },
                  ),
                  GestureDetector(
                    onTap: () =>
                        setDialogState(() => dontAskAgain = !dontAskAgain),
                    child: Text(tr('exitConfirmDontAskAgain')),
                  ),
                ],
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(tr('cancel')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(tr('exit')),
            ),
          ],
        ),
      ),
    );

    if (result == true && dontAskAgain) {
      ref.read(skipExitConfirmProvider.notifier).set(true);
    }
    return result ?? false;
  }
}

/// 等得久了才盖上的「正在保存」「正在安装」；很快就好的不闪
class _Notice {
  _Notice(BuildContext context, String key, {Duration after = AppExitGuard._noticeAfter}) {
    _timer = Timer(after, () {
      if (!context.mounted) return;
      _close = showBlockingDialog(
        context,
        (_) => Dialog(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2)),
                const SizedBox(width: 16),
                Flexible(child: Text(tr(key))),
              ],
            ),
          ),
        ),
      );
    });
  }

  late final Timer _timer;
  VoidCallback? _close;

  void close() {
    _timer.cancel();
    _close?.call();
    _close = null;
  }
}

class _AppExitGuardState extends ConsumerState<AppExitGuard>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// 应用进后台（hidden：最小化、切走；paused；detached）时：还开着的事务先提交，等着的保存立即写盘。
  /// 拖动的控件各自负责在松手 / 被卸载时结束事务，这里兜的是没有想到的路径；保存不等防抖，是因为进了后台的
  /// 进程随时可能被冻结或杀掉（见类说明）。写盘是异步的，这里不等它：失败照平时的规则提示
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 前台 / 后台（空闲时的重活只在前台做，见 appForegroundProvider）
    ref
        .read(appForegroundProvider.notifier)
        .set(state == AppLifecycleState.resumed || state == AppLifecycleState.inactive);
    if (state == AppLifecycleState.resumed || state == AppLifecycleState.inactive) return;
    unawaited(AppExitGuard._commitAndFlush(ProviderScope.containerOf(context, listen: false)));
  }

  @override
  Future<AppExitResponse> didRequestAppExit() async {
    if (!mounted) return AppExitResponse.exit;
    final confirmed = await AppExitGuard.confirmExit(context, ref);
    return confirmed ? AppExitResponse.exit : AppExitResponse.cancel;
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
