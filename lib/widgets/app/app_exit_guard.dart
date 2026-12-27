import 'dart:async';
import 'dart:ui' show AppExitResponse, AppExitType;

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/camera/gphoto2_camera_controller.dart';
import '../../services/debug/run_log.dart';
import '../../state/providers.dart';
import 'blocking_dialog.dart';

/// Handles exits: asks before closing the window when needed, and writes unsaved edits when the app
/// goes to the background or exits.
///
/// Sits above the Navigator through [MaterialApp.builder], so it works on every page. The back key
/// and gesture on Android use the same [confirmExit] from the [PopScope] of each page.
///
/// Saving is debounced (`SidecarWriter`), so:
/// - When the app is hidden, paused or detached, it commits an open transaction and writes pending
///   saves at once ([_commitAndFlush]), because a process in the background may be frozen or killed
///   at any time.
/// - An exit commits, writes and waits for the writes before it is allowed.
/// - Both also retry earlier failures.
/// - Write failures are reported as usual (`SidecarService.notices`). On exit there is no time to
///   read them, so it asks "Exit anyway?" when something is unsaved or not written within
///   [exitWait].
///
/// Before an exit the camera and folder watcher are stopped ([_stopTether]): if native code still
/// used the camera, the next connection would crash.
///
/// Not covered: edits of the last 500 ms when the process is killed.
class AppExitGuard extends ConsumerStatefulWidget {
  const AppExitGuard({super.key, required this.child});
  final Widget child;

  @override
  ConsumerState<AppExitGuard> createState() => _AppExitGuardState();

  /// Longest wait for saving on exit. With an unreachable folder a single photo can block for tens
  /// of seconds.
  static const exitWait = Duration(seconds: 15);

  /// Longest wait for stopping the tether, and for saving edits made meanwhile.
  static const tetherWait = Duration(seconds: 5);

  /// Delay before the "Saving" notice appears.
  static const _noticeAfter = Duration(seconds: 1);

  /// The running exit, by container.
  static final _leaving = Expando<Future<bool>>();

  /// The only entry point for exits (`didRequestAppExit` when a window is closed on Windows,
  /// `PopScope` on Android): asks, commits an open transaction, writes and waits for pending saves,
  /// and stops the tether. The app may exit only when it returns `true`.
  ///
  /// Asks again when edits are unsaved ([SidecarSyncNotifier.flushAll] returns false) or not
  /// written within [exitWait]; writing then goes on. A second call while one is running returns
  /// the result of that one.
  static Future<bool> confirmExit(BuildContext context, WidgetRef ref) {
    // Take the container before the awaits below: a WidgetRef is invalid once the widget is
    // unmounted.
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
      if (context.mounted) await _installOnExit(context, container, saved: saved == true);
      RunLog.close();
      return true;
    } finally {
      notice.close();
    }
  }

  /// Installs a downloaded update on exit without restarting, unless edits are not [saved]. Exits even when that fails.
  static Future<void> _installOnExit(BuildContext context, ProviderContainer container, {required bool saved}) async {
    final update = container.read(updateProvider);
    if (update is! UpdateReady || !update.installsOnExit) return;
    if (!saved) return debugPrint('[Update] not installed on exit, because some edits are not saved');
    final notice = _Notice(context, 'updateInstalling');
    try {
      await container
          .read(updateProvider.notifier)
          .install(reopen: false, language: Localizations.localeOf(context).languageCode)
          .timeout(exitWait);
    } on TimeoutException {
      debugPrint('[Update] installation on exit did not finish');
    } finally {
      notice.close();
    }
  }

  /// Exits without asking. Replaced in tests.
  @visibleForTesting
  static Future<void> Function() quit = () => ServicesBinding.instance.exitApplication(AppExitType.required);

  /// "Restart and update": saves the edits, then installs the download behind a blocking dialog.
  /// Does not install while something is unfinished or unsaved, and says what.
  static Future<void> restartToUpdate(BuildContext context, WidgetRef ref) async {
    final container = ProviderScope.containerOf(context, listen: false);
    final messenger = ScaffoldMessenger.of(context);
    final language = Localizations.localeOf(context).languageCode;
    void refuse(String key) => messenger.showSnackBar(SnackBar(content: Text(tr(key))));

    if (container.read(exportQueueProvider).any((j) => !j.isFinished)) return refuse('updateBusyExport');
    if (isTethering(container)) return refuse('updateBusyTether');
    // With auto save off, ask first as on a normal exit.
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
      RunLog.close();
      await quit();
    } finally {
      notice.close();
    }
  }

  /// Stops the tether and saves again, because the UI still works during those seconds. Neither an
  /// error nor a timeout prevents the exit. When not tethering, only ends the processes that are
  /// looking for cameras.
  static Future<void> _stopTether(ProviderContainer container) async {
    await Gphoto2CameraController.stopDetecting();
    if (!isTethering(container)) return;
    try {
      await stopTethering(container).timeout(tetherWait);
    } catch (e) {
      debugPrint('[Tether] did not stop cleanly on exit: $e');
    }
    await _commitAndFlush(container).timeout(tetherWait, onTimeout: () => false);
  }

  /// Commits an open transaction and writes pending saves without the debounce. Returns whether all
  /// are saved.
  static Future<bool> _commitAndFlush(ProviderContainer container, {bool remind = false}) {
    // Setting the flag to false counts as release, on which DocumentNotifier commits. Transactions
    // opened without it (curves) are committed by the next line.
    container.read(isUserDraggingSliderProvider.notifier).set(false);
    container.read(documentProvider.notifier).commit();
    return container.read(sidecarSyncProvider.notifier).flushAll(remind: remind);
  }

  /// Asks before exiting, with a warning when exports are running. Returns true to exit, also when
  /// the user chose "Don't ask again".
  static Future<bool> _showExitConfirmDialog(
    BuildContext context,
    WidgetRef ref,
  ) async {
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

/// A "Saving" or "Installing" notice that appears only after a while, so that quick work does not
/// flash it.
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

  /// In the background (hidden, paused, detached): commits an open transaction and writes pending
  /// saves at once, since the process may be frozen or killed.
  ///
  /// Dragged controls end their own transactions on release or unmount; this covers whatever they
  /// miss. Does not wait for the writes; failures are reported as usual.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Heavy idle work runs only in the foreground, see appForegroundProvider.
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
