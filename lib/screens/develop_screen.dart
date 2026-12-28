import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:permission_handler/permission_handler.dart' show openAppSettings;

import '../core/constants/raw_formats.dart';
import '../core/document/document.dart';
import '../core/models/adjustment_params.dart';
import '../core/models/v1_document_interop.dart';
import '../core/models/export_config.dart';
import '../core/models/sync_options.dart';
import '../core/models/tethered_shot.dart';
import '../core/theme/app_colors.dart';
import '../core/theme/app_typography.dart';
import '../render/graph/shader_registry.dart';
import '../services/camera/camera_arrivals.dart';
import '../services/camera/camera_controller.dart';
import '../services/files/folder_access.dart';
import '../services/hdr/hdr_merge_job.dart';
import '../services/hdr/raw_merge_auto.dart';
import '../services/export/sidecar_service.dart';
import '../services/ai/ai_color_service.dart';
import '../services/ai/ai_settings.dart';
import '../services/lens/lensfun_update_service.dart';
import '../services/notifications/export_notification_service.dart';
import '../services/permission/notification_permission_service.dart';
import '../services/photos/photo_saver.dart';
import '../services/app/preferences_file.dart';
import '../services/app/user_error.dart';
import '../state/providers.dart';
import '../widgets/app/app_exit_guard.dart';
import '../widgets/develop/horizontal_adjustment_panel.dart';
import '../widgets/ai/ai_settings_dialog.dart';
import '../widgets/ai/ai_suggestion_dialog.dart';
import '../widgets/tether/camera_picker_dialog.dart';
import '../widgets/develop/develop_misc_widgets.dart';
import '../widgets/develop/develop_top_bar.dart';
import '../widgets/develop/portrait_top_bar.dart';
import '../widgets/develop/hdr_merge_dialog.dart';
import '../widgets/develop/raw_merge_dialog.dart';
import '../widgets/export/export_dialog.dart';
import '../widgets/export/export_queue_panel.dart';
import '../widgets/preview/preview_area.dart';
import '../core/keybindings/develop_key_handler.dart';
import '../widgets/develop/histogram_panel.dart';
import '../widgets/develop/histogram_info_combo.dart';
import '../widgets/app/image_info_bar.dart';
import '../widgets/app/import_photos.dart';
import '../widgets/app/text_dialog.dart';
import '../widgets/app/update_notice.dart';
import '../widgets/app/window_frame.dart';
import '../widgets/develop/vertical_adjustment_panel.dart';
import '../widgets/develop/sections/preset/preset_section.dart';
import '../widgets/tether/tether_widgets.dart';

class DevelopScreen extends ConsumerStatefulWidget {
  const DevelopScreen({super.key});
  @override
  ConsumerState<DevelopScreen> createState() => _DevelopScreenState();
}

class _DevelopScreenState extends ConsumerState<DevelopScreen> with WidgetsBindingObserver {
  Offset _histogramPosition = const Offset(8, 8);
  bool _immersiveOn = false;
  static const _miniHistogramW = 140.0;
  static const _miniHistogramH = 70.0;

  // Null until the user drags the panel.
  double? _bottomPanelHeight;
  // Height of the panel while cropping: the lowest until the user drags it. Forgotten afterwards,
  // and the height above does not change.
  double? _cropPanelHeight;
  static const _bottomPanelFirstHeight = 400.0; // Until dragged, or half of a higher window
  static const _bottomPanelMinHeight = 250.0; // Below this the filmstrip does not fit
  static const _bottomPanelMaxHeight = 520.0;
  static const _bottomPanelLowest = 160.0; // Handle, info bar and tabs together
  static const _handleBarHeight = 14.0;

  // Collapsing hides only the filmstrip; the panel keeps its height.
  bool _bottomPanelCollapsed = false;

  // Accumulates drag distance, so that not every frame calls setState.
  double _panelDragAccum = 0;
  Offset _histDragAccum = Offset.zero;
  static const _panelDragThreshold = 4.0;
  static const _histDragThreshold = 3.0;

  /// Focus node of the shortcuts, shared by the page and fullscreen.
  final _keysNode = FocusNode(debugLabel: 'develop keys');

  late final CameraArrivals _cameraArrivals;

  @override
  void initState() {
    super.initState();
    FocusManager.instance.addListener(_keepKeysFocused);
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _settingsRepairNotice();
      _silentUpdateCheck();
    });
    _cameraArrivals = CameraArrivals(
      detect: () => ref.read(newCameraControllerProvider)().detectCameras(),
      isWanted: _wantsCameraPrompt,
      onArrived: _promptCamera,
    );
  }

  /// Tells the user which copy replaced settings that were damaged at startup.
  void _settingsRepairNotice() {
    final repair = PreferencesFile.repaired;
    if (repair == null) return;
    PreferencesFile.repaired = null;
    _snack(tr(repair.restored ? 'settingsRestored' : 'settingsReset', args: [repair.damagedPath]), seconds: 10);
  }

  /// Takes the focus back when a text field drops it into the scope of the route, which is outside
  /// the shortcut node.
  ///
  /// Only for that scope: while the window is inactive the focus is at the root scope, and must
  /// return to its control.
  void _keepKeysFocused() {
    final scope = _keysNode.enclosingScope;
    if (scope != null && FocusManager.instance.primaryFocus == scope) _keysNode.requestFocus();
  }

  /// After the window is switched away, key-up events no longer arrive.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) return;
    releaseHeldActions(ref);
    ref.read(altHeldProvider.notifier).appLeft();
  }

  /// The same when a dialog or another page opens.
  void _onKeysFocusChange(bool focused) {
    if (!focused && mounted) releaseHeldActions(ref);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _cameraArrivals.dispose();
    FocusManager.instance.removeListener(_keepKeysFocused);
    _keysNode.dispose();
    _showSystemBars();
    super.dispose();
  }

  Future<void> _silentUpdateCheck() async {
    unawaited(ref.read(updateProvider.notifier).start());
    await ref.read(lensfunAutoUpdateProvider.notifier).loaded;
    if (mounted && ref.read(lensfunAutoUpdateProvider)) LensfunUpdateService.autoUpdate();
  }

  Future<void> _startFolderTether() async {
    String? folder = ref.read(tetherFolderProvider);

    if (folder != null) {
      final opened = await reopenFolder(folder);
      if (opened != folder) await ref.read(tetherFolderProvider.notifier).set(opened);
      folder = opened;
    }

    if (folder == null) {
      final picked = await pickFolder(title: tr('tetherFolderChoose'));
      if (picked == null || picked.isEmpty) return;

      if (!mounted) return;
      final remember = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(tr("settingsRememberFolder")),
          content: Text(
            '${tr("settingsRememberAsDefaultDesc")}\n\n${shownPath(picked)}',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(tr("settingsRememberOnlyOnce")),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(tr("settingsRememberSave")),
            ),
          ],
        ),
      );

      if (remember == true) {
        await ref.read(tetherFolderProvider.notifier).set(picked);
      }
      folder = picked;
    }

    try {
      await ref.read(tetherSessionNotifierProvider.notifier).start(folder);
    } catch (e) {
      _snack(tr('tetherFailed', args: [e.toString()]));
    }
  }

  Future<void> _startCameraTether() async {
    final controller = ref.read(newCameraControllerProvider)();
    final pick = await showDialog<CameraPickResult>(
      context: context,
      builder: (_) => CameraPickerDialog(controller: controller),
    );
    if (pick != null) await _tetherTo(controller, pick.camera, pick.saveFolder);
  }

  Future<void> _tetherTo(CameraController controller, DetectedCamera camera, String saveFolder) async {
    if (!mounted) return;
    _cameraArrivals.markKnown(camera);
    try {
      await ref
          .read(cameraNotifierProvider.notifier)
          .start(controller: controller, camera: camera, saveFolder: saveFolder);
    } catch (e) {
      _snack(tr('cameraError', args: [e.toString()]));
    }
  }

  /// Whether to show it: the window is visible, nothing covers the page, and no tethering session
  /// is running.
  bool _wantsCameraPrompt() {
    if (!mounted || ModalRoute.of(context)?.isCurrent == false) return false;
    if (WidgetsBinding.instance.lifecycleState case AppLifecycleState.hidden || AppLifecycleState.paused) return false;
    return !isTethering(ProviderScope.containerOf(context, listen: false));
  }

  void _promptCamera(DetectedCamera camera) => _snack(
    tr('cameraDetected', args: [camera.model]),
    seconds: 10,
    action: SnackBarAction(
      label: tr('startCameraTether'),
      onPressed: () async {
        final saved = ref.read(tetherFolderProvider);
        final folder = saved == null ? null : await reopenFolder(saved);
        if (folder != null) {
          await _tetherTo(ref.read(newCameraControllerProvider)(), camera, folder);
        } else if (mounted) {
          await _startCameraTether();
        }
      },
    ),
  );

  Future<void> _stopAllTether() => stopTethering(ProviderScope.containerOf(context, listen: false));

  /// Writes global develop changes to the document: preview while dragging, commit on release.
  void _onParamsChanged(ParamsEdit edit) {
    ref.read(documentProvider.notifier).edit((d) => d.withV1Global(edit(d.v1Global)));
  }



  void _togglePreserve(bool v) {
    ref.read(preserveParamsProvider.notifier).set(v);
  }

  void _onThumbTap(TetheredShot shot) {
    final selection = ref.read(exportSelectionNotifierProvider);
    if (selection.multiSelectMode) {
      ref.read(exportSelectionNotifierProvider.notifier).toggleShot(shot.path);
    } else {
      ref.read(selectShotProvider)(shot);
    }
  }

  // AI Suggestion (manual + auto)
  Future<void> _showAISettings() => showDialog<bool>(
    context: context,
    builder: (_) => const AISettingsDialog(),
  );

  Future<void> _showAISuggestion() async {
    final hasKey = (await AISettings.getApiKey())?.isNotEmpty ?? false;
    if (!hasKey) {
      if (!mounted) return;
      final ok = await showDialog<bool>(
        context: context,
        builder: (_) => const AISettingsDialog(),
      );
      if (ok != true) return;
      final nowHasKey = (await AISettings.getApiKey())?.isNotEmpty ?? false;
      if (!nowHasKey) return;
    }
    if (!mounted) return;

    final shaders = ref.read(shaderRegistryProvider).value;
    final image = ref.read(imageNotifierProvider).value;
    if (shaders == null || image == null) return;
    final DocumentState(:path, :doc, :readOnly) = ref.read(documentProvider);
    // When the photo changes, the document changes before the image arrives. If they differ, act as
    // if there were no image. Photos whose edits cannot be saved are not asked about.
    if (path == null || doc == null || readOnly || image.path != path) return;

    final result = await showDialog<AIColorSuggestion>(
      context: context,
      barrierDismissible: false,
      builder: (_) => AISuggestionDialog(
        currentParams: doc.v1Global,
        renderPreviewToFile: () => ref.read(aiAutoNotifierProvider.notifier).renderInput(path, doc),
      ),
    );

    if (result == null || !mounted) return;
    // A new tethered photo may have become current while the dialog was open.
    final applied = ref.read(aiAutoNotifierProvider.notifier).applyTo(path, result);
    _snack(
      applied ? tr("aiColorSuggestionApplied", args: [result.mood]) : tr('photoChangedNotApplied'),
      floating: true,
      seconds: 2,
    );
  }

  // Asks for the settings and the folder, then queues the jobs.
  Future<void> _showExportDialog() async {
    final shaders = ref.read(shaderRegistryProvider).value;
    if (shaders == null) return;

    final tasks = ref.read(exportTasksProvider);
    if (tasks.isEmpty) {
      _snack(tr('noShotsSelected'));
      return;
    }

    final watermark = ref.read(watermarkConfigProvider);
    final opened = ref.read(imageNotifierProvider).value;
    final result = await showExportDialog(
      context,
      tasks: tasks,
      metadata: opened?.path == tasks.first.path ? opened?.metadata : null,
      withWatermark: watermark.enabled,
      initialFormat: ref.read(exportFormatProvider),
      initialQuality: ref.read(exportQualityProvider),
      initialTemplate: ref.read(exportTemplateProvider),
      initialToPhotos: PhotoSaver.supported ? ref.read(exportToPhotosProvider) : null,
    );
    if (result == null) return;
    if (!mounted) return;

    // Remember format, template and where to.
    ref.read(exportFormatProvider.notifier).set(result.format);
    ref.read(exportTemplateProvider.notifier).set(result.filenameTemplate);
    if (PhotoSaver.supported) ref.read(exportToPhotosProvider.notifier).set(result.toPhotos);
    String? folder;
    if (result.toPhotos) {
      final allowed = await PhotoSaver.access();
      if (!mounted) return;
      if (!allowed) {
        _snack(
          tr('exportToPhotosDenied'),
          floating: true,
          action: SnackBarAction(label: tr('settings'), onPressed: openAppSettings),
        );
        return;
      }
    } else {
      final last = ref.read(exportFolderProvider);
      // A folder that no longer exists causes an error on Windows.
      folder = await pickFolder(title: tr('saveTo'), initial: last == null ? null : await reopenFolder(last));
      if (folder == null || !mounted) return;
      ref.read(exportFolderProvider.notifier).set(folder);
    }

    final config = ExportConfig(
      format: result.format,
      jpegQuality: result.jpegQuality,
      filenameTemplate: result.filenameTemplate,
      outputDir: folder,
      writeExif: result.writeExif,
      watermark: watermark.enabled ? watermark.copyWith(locale: Localizations.localeOf(context)) : null,
    );

    final baseId = DateTime.now().microsecondsSinceEpoch;
    ref.read(exportQueueProvider.notifier).enqueue(ExportTask.toJobs(tasks, config, batchId: baseId));
    unawaited(NotificationPermissionService.requestOnce());

    // Leave multi-selection after a batch.
    if (tasks.length > 1) {
      ref.read(exportSelectionNotifierProvider.notifier).toggleMode();
    }

    _snack(
      tr('exportQueued', args: ['${tasks.length}']),
      floating: true,
      seconds: 2,
    );
  }

  /// Returns how far the top of the update notice on the start page is above the bottom of the
  /// window. Null without a notice, and in low windows where it reaches above the bottom third.
  double? _aboveStartNotice() {
    final box = startPageUpdateNotice.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.hasSize || box.size.isEmpty) return null;
    final page = context.findRenderObject()! as RenderBox;
    final height = page.size.height;
    final above = height - box.localToGlobal(Offset.zero, ancestor: page).dy;
    return above > 0 && above <= height / 3 ? above : null;
  }

  /// Shows a snack bar. It has room for one action, so [extraAction] goes below the text.
  void _snack(
    String msg, {
    bool floating = false,
    int seconds = 4,
    SnackBarAction? action,
    ({String label, VoidCallback onPressed})? extraAction,
  }) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    final theme = Theme.of(context);
    // Floats above the update notice on the start page, so that its buttons stay free.
    final lift = _aboveStartNotice();
    messenger.showSnackBar(
      SnackBar(
        content: extraAction == null
            ? Text(msg)
            : Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(msg),
                  Align(
                    alignment: Alignment.centerRight,
                    child: TextButton(
                      style: TextButton.styleFrom(
                        foregroundColor:
                            theme.snackBarTheme.actionTextColor ??
                            theme.colorScheme.inversePrimary,
                      ),
                      onPressed: () {
                        messenger.hideCurrentSnackBar();
                        extraAction.onPressed();
                      },
                      child: Text(extraAction.label),
                    ),
                  ),
                ],
              ),
        behavior: floating || lift != null ? SnackBarBehavior.floating : SnackBarBehavior.fixed,
        margin: lift == null ? null : EdgeInsets.fromLTRB(15, 5, 15, lift),
        duration: Duration(seconds: seconds),
        // With an action it would stay until dismissed and hold back later messages.
        persist: false,
        action: action,
      ),
    );
  }

  // Build
  @override
  Widget build(BuildContext context) {
    final landscape =
        MediaQuery.of(context).orientation == Orientation.landscape;
    final isVertical = isNarrowWindow(context);
    _syncImmersiveMode(landscape);
    final isFullscreen = ref.watch(fullscreenPreviewProvider);
    final keys = ref.watch(keybindingServiceProvider);
    _setupListeners(ref);
    if (isFullscreen) return _buildFullscreen(keys);
    return _buildScaffold(context, ref, isVertical, keys);
  }

  void _syncImmersiveMode(bool landscape) {
    if (landscape != _immersiveOn) {
      _immersiveOn = landscape;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (landscape) {
          SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
        } else {
          _showSystemBars();
        }
        if (Platform.isAndroid) debugPrint('[Window] ${landscape ? 'hides' : 'shows'} the system bars');
      });
    }
  }

  /// Shows the system bars, with the app drawn behind them.
  ///
  /// On Android, [SystemUiMode.edgeToEdge] alone leaves them hidden after
  /// [SystemUiMode.immersiveSticky].
  static void _showSystemBars() {
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: SystemUiOverlay.values);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }

  void _setupListeners(WidgetRef ref) {
    // Keeps the spot-heal search alive while this page exists.
    ref.listen(spotHealResolverProvider, (_, _) {});
    // Nothing else watches it without a photo, and it would change during the build that shows the next one.
    ref.listen(debouncedDocumentProvider, (_, _) {});
    ref.listen(editNoticesProvider, (prev, next) {
      final notice = next.value;
      if (notice == null || !mounted) return;
      // A problem with an export stays longer and has a View button that opens the queue.
      final export = notice.kind == EditNoticeKind.exportFailed || notice.kind == EditNoticeKind.exportSelectionMissing;
      _snack(
        switch (notice.kind) {
          EditNoticeKind.spotHealNoSource => tr('spotHealNoSource'),
          EditNoticeKind.spotHealFailed => tr('spotHealFailed'),
          EditNoticeKind.newShotHidden => tr('newShotHidden'),
          EditNoticeKind.exportDone when notice.name != null => tr('exportDoneOne', args: [notice.name!]),
          EditNoticeKind.exportDone => tr('exportNotifyBatchDoneBody', args: ['${notice.count}']),
          EditNoticeKind.exportFailed => tr('exportSomeFailed', args: ['${notice.count}']),
          EditNoticeKind.exportSelectionMissing => ExportNotificationService.selectionMissingText(
            notice.count,
            notice.name,
          ),
        },
        floating: notice.kind == EditNoticeKind.exportDone,
        seconds: export ? 10 : 4,
        action: export ? SnackBarAction(label: tr('view'), onPressed: () => showExportQueue(context)) : null,
      );
    });
    ref.listen(sidecarNoticesProvider, (prev, next) {
      final notice = next.value;
      if (notice == null || !mounted) return;
      final name = p.basename(notice.rawPath);
      final msg = switch (notice) {
        SidecarReadFailedNotice(failure: SidecarReadFailure.newerVersion) =>
          tr('sidecarNewerVersion', args: [name]),
        SidecarReadFailedNotice() => tr('sidecarReadFailed', args: [name]),
        SidecarQuarantinedNotice(:final movedTo) => tr(
          'sidecarQuarantined',
          args: [name, p.basename(movedTo)],
        ),
        SidecarWriteFailedNotice(:final result, :final more) => [
          tr('sidecarWriteFailed', args: [name, result.message]),
          if (more > 0) tr('sidecarMoreUnsaved', args: ['$more']),
        ].join('\n'),
        SidecarConflictNotice(:final kind) => tr(
          switch (kind) {
            SidecarConflictKind.changedOnDisk => 'sidecarChangedOnDisk',
            SidecarConflictKind.removedOnDisk => 'sidecarRemovedOnDisk',
            SidecarConflictKind.editedWhileOff => 'sidecarEditedWhileOff',
          },
          args: [name],
        ),
      };
      // Edits of photos whose file is unreadable or in conflict are not saved, so offer to read
      // again.
      final reloadable =
          notice is SidecarReadFailedNotice || notice is SidecarConflictNotice;
      // A batch import can cause several in a row: show only the latest.
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      _snack(
        msg,
        floating: true,
        seconds: reloadable ? 10 : 6,
        action: reloadable
            ? SnackBarAction(
                label: tr('sidecarReload'),
                onPressed: () => ref
                    .read(sidecarSyncProvider.notifier)
                    .reload(notice.rawPath),
              )
            : null,
        // Only for damaged content. Files that cannot be read now or are in conflict may be fine.
        extraAction: notice is SidecarReadFailedNotice && notice.canDiscard
            ? (
                label: tr('sidecarDiscard'),
                onPressed: () =>
                    confirmDiscardCorruptSidecar(context, ref, notice.rawPath),
              )
            : null,
      );
    });
    ref.listen(filteredShotsProvider, (prev, next) {
      // [ShotsNotifier.leaveHidden] decides which photo follows one that the filter hides.
      if (next.isNotEmpty && ref.read(activeShotPathProvider) == null) {
        final first = next.first;
        ref.read(activeShotPathProvider.notifier).set(first.path);
        ref.read(activeFilePathProvider.notifier).set(first.path);
      }
    });
    ref.listen(cameraNotifierProvider, (prev, next) {
      if (next.lastError != null && prev?.lastError != next.lastError) {
        _snack(tr('cameraError', args: [next.lastError!]));
      }
    });
    ref.listen(cropEditModeProvider, (_, cropping) {
      if (!cropping) _cropPanelHeight = null;
    });
    ref.listen(imageNotifierProvider, (prev, next) {
      final prevPath = prev?.value?.path;
      final nextPath = next.value?.path;
      if (prevPath != null && nextPath != null && prevPath != nextPath) {
        exitCurrentTool(ref);
      }
      final image = next.value;
      if (image?.shrunkFrom != null && !identical(image, prev?.value)) {
        _snack(tr('photoShrunk', args: ['${image!.width} × ${image.height}']));
      }
    });
  }

  /// Closes the topmost open thing for the back button, one per press. Returns false when nothing
  /// is open.
  ///
  /// Only the portrait layout has the curve overlay.
  bool _closeTopmost(bool isVertical) {
    if (ref.read(cropEditModeProvider)) {
      cancelCrop(ref);
    } else if (isVertical && ref.read(activeOverlayProvider) is! NoActiveOverlay) {
      ref.read(activeOverlayProvider.notifier).close();
    } else if (ref.read(colorPickerModeProvider)) {
      ref.read(colorPickerModeProvider.notifier).set(false);
    } else if (ref.read(componentSampleProvider) != null) {
      ref.read(componentSampleProvider.notifier).close();
    } else if (ref.read(strokeSelectionProvider).local != null) {
      ref.read(strokeSelectionProvider.notifier).close();
    } else if (ref.read(compareViewModeProvider) == CompareViewMode.split) {
      ref.read(compareViewModeProvider.notifier).turnOff();
    } else if (ref.read(exportSelectionNotifierProvider).multiSelectMode) {
      ref.read(exportSelectionNotifierProvider.notifier).toggleMode();
    } else {
      return false;
    }
    return true;
  }

  Widget _buildScaffold(
    BuildContext context,
    WidgetRef ref,
    bool isVertical,
    KeybindingState keys,
  ) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) async {
        if (didPop) return;
        if (!context.mounted) return;
        if (_closeTopmost(isVertical)) return;
        // Asks, commits and finishes pending saves before the app exits.
        final confirmed = await AppExitGuard.confirmExit(context, ref);
        if (context.mounted && confirmed) SystemNavigator.pop();
      },
      child: Focus(
        focusNode: _keysNode,
        autofocus: true,
        onFocusChange: _onKeysFocusChange,
        onKeyEvent: (node, event) => handleDevelopKeyEvent(ref, event, keys),
        child: Scaffold(
          body: SafeArea(
            left: isVertical,
            top: !TitleBar.isInPage(context),
            child: isVertical
                ? _buildVerticalLayout()
                : _buildHorizontalLayout(),
          ),
        ),
      ),
    );
  }

  Widget _buildFullscreen(KeybindingState keys) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        ref.read(fullscreenPreviewProvider.notifier).set(false);
      },
      child: Focus(
        focusNode: _keysNode,
        autofocus: true,
        onFocusChange: _onKeysFocusChange,
        onKeyEvent: (node, event) => handleFullscreenKeyEvent(ref, event, keys),
        child: Scaffold(
          backgroundColor: Colors.black,
          body: Stack(
            children: [
              Positioned.fill(
                child: Consumer(
                  // While the pan key is held, a double click only pans.
                  builder: (context, ref, child) => GestureDetector(
                    onDoubleTap: ref.watch(previewPanHoldProvider)
                        ? null
                        : () => ref.read(fullscreenPreviewProvider.notifier).set(false),
                    child: child,
                  ),
                  child: const PreviewArea(),
                ),
              ),
              Positioned(
                top: MediaQuery.of(context).padding.top + 8,
                right: 8,
                child: const FullscreenExitButton(),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // Reads the providers used by both layouts.
  ({
    TetherSession? session,
    int shotCount,
    TetheredShot? activeShot,
    ExportSelection selection,
    bool preserve,
    DecodedImageState? image,
    ShaderRegistry? shaders,
    CameraState cameraState,
    bool cropEditMode,
  })
  _buildLayoutData() {
    return (
      session: ref.watch(tetherSessionNotifierProvider),
      // Every edit replaces a shot in the list. The page needs only the count; the filmstrip
      // watches the rest.
      shotCount: ref.watch(shotsNotifierProvider.select((s) => s.length)),
      activeShot: ref.watch(activeShotProvider),
      selection: ref.watch(exportSelectionNotifierProvider),
      preserve: ref.watch(preserveParamsProvider),
      image: ref.watch(imageNotifierProvider).value,
      shaders: ref.watch(shaderRegistryProvider).value,
      cameraState: ref.watch(cameraNotifierProvider),
      cropEditMode: ref.watch(cropEditModeProvider),
    );
  }

  /// Wraps a child in a card with rounded corners and a margin.
  Widget _buildFloatingCard({
    required Widget child,
    double? width,
    BorderRadius borderRadius = const BorderRadius.all(Radius.circular(10)),
  }) {
    return Container(
      width: width,
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: borderRadius,
      ),
      clipBehavior: Clip.antiAlias,
      child: child,
    );
  }

  static Offset _histogramInside(Offset at, Size preview) => Offset(
    at.dx.clamp(0.0, math.max(0.0, preview.width - _miniHistogramW)),
    at.dy.clamp(0.0, math.max(0.0, preview.height - _miniHistogramH)),
  );

  Widget _buildVerticalLayout() {
    final d = _buildLayoutData();
    final hasImage = d.image != null && d.shaders != null;
    final overlay = ref.watch(activeOverlayProvider);
    // In a low window (split screen) the panel gives way to the preview and can be dragged lower.
    final windowHeight = MediaQuery.of(context).size.height;
    // The tab row grows with the system font size, and so do the two lowest panel heights.
    final tabGrowth = VerticalAdjustmentPanel.tabGrowth(context);
    final stripHeight = _bottomPanelMinHeight + tabGrowth;
    final lowest = (windowHeight * 0.4).clamp(_bottomPanelLowest + tabGrowth, stripHeight);
    final highest = math.max(lowest, math.min(_bottomPanelMaxHeight, windowHeight * 0.6));
    // While cropping, the panel shrinks to the handle, the info bar and the tabs to leave room for
    // the photo. It can still be dragged up.
    final cropLowest = _bottomPanelLowest + tabGrowth;
    double panelHeight() => d.cropEditMode
        ? (_cropPanelHeight ?? cropLowest).clamp(cropLowest, highest)
        : (_bottomPanelHeight ?? math.max(_bottomPanelFirstHeight, windowHeight / 2)).clamp(lowest, highest);
    // No filmstrip while cropping, when collapsed, when the panel is too low, or behind the curve
    // overlay.
    final usesStrip = hasImage && d.shotCount > 0 && !d.cropEditMode;
    final showsStrip =
        usesStrip &&
        !_bottomPanelCollapsed &&
        panelHeight() >= stripHeight &&
        overlay is NoActiveOverlay;

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 12 - PortraitTopBar.overhang, 12, 12),
      child: Column(
        children: [
          PortraitTopBar(
            onExport: _showExportDialog,
            onSync: _syncToSelected,
            onHdrMerge: _hdrMergeSelected,
            onTetherFolder: _startFolderTether,
            onTetherCamera: _startCameraTether,
            onAI: _showAISuggestion,
            onMultiSelect: usesStrip && !showsStrip ? _multiSelectOnStrip : null,
          ),
          const SizedBox(height: 12 - PortraitTopBar.overhang),
          if (d.session != null) ...[
            _buildFloatingCard(
              child: _buildTetherStatusBar(
                d.session!,
                d.shotCount,
                d.preserve,
                d.cameraState,
                showsCamera: true,
              ),
            ),
            const SizedBox(height: 12),
          ],
          const AIBanner(),
          // ---- Preview ----
          Expanded(
            child: _buildFloatingCard(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final previewSize = Size(
                    constraints.maxWidth,
                    constraints.maxHeight,
                  );
                  final overlayWidget = overlay.buildOverlay(context);
                  // When the preview gets lower, the small histogram moves inward.
                  Offset histogramAt() => _histogramInside(_histogramPosition, previewSize);
                  return Stack(
                    children: [
                      const Positioned.fill(child: PreviewArea()),
                      if (hasImage && overlayWidget != null) overlayWidget,
                      if (hasImage && overlayWidget == null)
                        Positioned(
                          left: histogramAt().dx,
                          top: histogramAt().dy,
                          width: _miniHistogramW,
                          height: _miniHistogramH,
                          child: GestureDetector(
                            onPanUpdate: (details) {
                              _histDragAccum += details.delta;
                              if (_histDragAccum.distance <
                                  _histDragThreshold) {
                                return;
                              }
                              setState(() {
                                _histogramPosition = _histogramInside(histogramAt() + _histDragAccum, previewSize);
                              });
                              _histDragAccum = Offset.zero;
                            },
                            onPanEnd: (_) => _histDragAccum = Offset.zero,
                            onPanCancel: () => _histDragAccum = Offset.zero,
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(6),
                              child: Opacity(
                                opacity: 0.9,
                                child: _buildHistogram(d.shaders!, d.image!),
                              ),
                            ),
                          ),
                        ),
                    ],
                  );
                },
              ),
            ),
          ),
          if (hasImage) ...[
            const SizedBox(height: 12),
            // Adjustment panel at the bottom, with a draggable height. It has its own layer, so
            // repainting the preview does not repaint it.
            _buildFloatingCard(
              child: RepaintBoundary(
                child: Builder(
                  builder: (_) {
                    final microBar = overlay.buildMicroBar(
                      context,
                      () => ref.read(activeOverlayProvider.notifier).close(),
                    );
                    if (microBar != null) return microBar;
                    return AnimatedContainer(
                      // At once when cropping starts: the crop panel lies in the preview area and
                      // does not fit while that is still growing.
                      duration: d.cropEditMode ? Duration.zero : const Duration(milliseconds: 120),
                      curve: Curves.easeOut,
                      height: panelHeight(),
                      child: LayoutBuilder(
                        builder: (_, box) {
                          final stripFits = box.maxHeight >= stripHeight;
                          return Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              // Handle: drag to resize, tap to collapse or show the filmstrip.
                              GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: stripFits
                                    ? () => setState(() => _bottomPanelCollapsed = !_bottomPanelCollapsed)
                                    : null,
                                onVerticalDragUpdate: (details) {
                                  _panelDragAccum += details.delta.dy;
                                  if (_panelDragAccum.abs() < _panelDragThreshold) {
                                    return;
                                  }
                                  final height = panelHeight() - _panelDragAccum;
                                  setState(() => d.cropEditMode ? _cropPanelHeight = height : _bottomPanelHeight = height);
                                  _panelDragAccum = 0;
                                },
                                onVerticalDragEnd: (_) => _panelDragAccum = 0,
                                onVerticalDragCancel: () => _panelDragAccum = 0,
                                child: Container(
                                  height: _handleBarHeight,
                                  color: AppColors.subtleBorder,
                                  child: Center(
                                    child: Container(
                                      width: 36,
                                      height: 4,
                                      decoration: BoxDecoration(
                                        color: AppColors.faintText,
                                        borderRadius: BorderRadius.circular(2),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              if (showsStrip && stripFits)
                                Container(
                                  height: 92,
                                  color: AppColors.inset,
                                  child: Row(
                                    children: [
                                      Expanded(child: _buildThumbStrip(d.activeShot, d.selection.multiSelectMode)),
                                      const VerticalDivider(width: 1, indent: 8, endIndent: 8),
                                      const ThumbStripActions(),
                                    ],
                                  ),
                                ),
                              ImageInfoBar(onImport: () => importPhotos(context)),
                              Expanded(
                                child: VerticalAdjustmentPanel(
                                  onChanged: _onParamsChanged,
                                ),
                              ),
                            ],
                          );
                        },
                      ),
                    ); // AnimatedContainer end
                  }, // Builder end
                ),
              ),
            ),
          ] else
            ImageInfoBar(onImport: () => importPhotos(context)),
        ],
      ),
    );
  }

  /// Brings the filmstrip back for selecting photos.
  void _multiSelectOnStrip() {
    ref.read(activeOverlayProvider.notifier).close();
    setState(() => _bottomPanelCollapsed = false);
    ref.read(exportSelectionNotifierProvider.notifier).toggleMode();
  }

  Widget _buildHorizontalLayout() {
    final d = _buildLayoutData();
    final showHistogram = !ref.watch(histogramCollapsedProvider);
    final bar = DevelopTopBar(
      onExport: _showExportDialog,
      onSync: _syncToSelected,
      onHdrMerge: _hdrMergeSelected,
      onTetherFolder: _startFolderTether,
      onTetherCamera: _startCameraTether,
      onStopTether: _stopAllTether,
      onAI: _showAISuggestion,
      onAILongPress: _showAISettings,
    );
    final hasRoom = !keyboardLeavesLittle(context);
    final content = [
      if (hasRoom) ...[
        if (d.session != null) ...[
          _buildFloatingCard(
            child: _buildTetherStatusBar(
              d.session!,
              d.shotCount,
              d.preserve,
              d.cameraState,
            ),
          ),
          const SizedBox(height: 12),
        ],
        const AIBanner(),
      ],
      Expanded(
        child: Row(
          children: [
            if (d.shotCount > 0 && !d.cropEditMode)
              Padding(
                padding: const EdgeInsets.only(right: 12),
                child: _buildFloatingCard(
                  child: RepaintBoundary(
                    child: _buildThumbStrip(
                      d.activeShot,
                      d.selection.multiSelectMode,
                      axis: Axis.vertical,
                    ),
                  ),
                ),
              ),
            Expanded(child: _buildFloatingCard(child: const PreviewArea())),
            if (d.image != null) ...[
              const SizedBox(width: 12),
              _buildFloatingCard(
                width: 340,
                child: _buildParamsPanel(
                  d.shaders == null || !showHistogram
                      ? null
                      : HistogramInfoCombo(
                          shaders: d.shaders!,
                          sourceImage: d.image!.uiImage,
                          onImport: () => importPhotos(context),
                        ),
                ),
              ),
            ],
          ],
        ),
      ),
    ];

    if (TitleBar.isInPage(context)) {
      return TitleBar(
        body: Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
          child: Column(children: content),
        ),
        child: bar,
      );
    }
    return Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        children: [
          if (hasRoom) ...[
            _buildFloatingCard(child: bar),
            const SizedBox(height: 12),
          ],
          ...content,
        ],
      ),
    );
  }

  Widget _buildThumbStrip(TetheredShot? active, bool multiSelect, {Axis axis = Axis.horizontal}) => Consumer(
    builder: (context, ref, _) => TetherThumbStrip(
      // A changed filter counts as a new strip, which scrolls to the current photo.
      key: ObjectKey(ref.watch(shotFilterProvider)),
      shots: ref.watch(filteredShotsProvider),
      activeShot: active,
      onSelect: _onThumbTap,
      multiSelectMode: multiSelect,
      selectedShots: ref.watch(selectedShotsProvider),
      axis: axis,
    ),
  );

  /// Right panel of the horizontal layout.
  ///
  /// Global parameters are read only here, so an edit rebuilds only this panel; the histogram is
  /// built outside and passed in. It has its own layer, so repainting the preview does not repaint
  /// it.
  Widget _buildParamsPanel(Widget? histogramInfoCombo) => RepaintBoundary(
    child: Consumer(
      builder: (context, ref, _) {
        final params = ref.watch(documentProvider.select((s) => s.doc?.v1Global)) ?? AdjustmentParams.neutral;
        return HorizontalAdjustmentPanel(
          params: params,
          onChanged: _onParamsChanged,
          histogramInfoCombo: histogramInfoCombo,
          presetBar: const PresetBar(),
          onCurveDone: () => ref.read(developToolProvider.notifier).set(DevelopTool.light),
        );
      },
    ),
  );

  Widget _buildTetherStatusBar(
    TetherSession session,
    int shotCount,
    bool preserve,
    CameraState cameraState, {
    bool showsCamera = false,
  }) {
    return TetherStatusBar(
      watchPath: cameraState.modelName != null
          ? '${cameraState.modelName} → ${session.watchPath}'
          : shownPath(session.watchPath),
      shotCount: shotCount,
      lastShotAt: session.lastShotAt,
      onStop: _stopAllTether,
      waitingFor: cameraState.isWaiting ? cameraState.modelName : null,
      camera: showsCamera && cameraState.isActive ? cameraState : null,
      preserveParams: preserve,
      onPreserveChanged: _togglePreserve,
    );
  }

  /// Reads the document here, so an edit rebuilds the histogram and not the page.
  Widget _buildHistogram(ShaderRegistry shaders, DecodedImageState image) => Consumer(
    builder: (context, ref, _) => LiveHistogramPanel(
      shaders: shaders,
      sourceImage: image.uiImage,
      params: ref.watch(debouncedDocumentProvider),
    ),
  );

  Future<void> _syncToSelected() async {
    final selection = ref.read(exportSelectionNotifierProvider);
    if (selection.selectedPaths.isEmpty) {
      _snack(tr('syncNoTarget'));
      return;
    }
    final src = ref.read(documentProvider).doc;
    if (src == null) return;

    Set<SyncItem> items = {...kDefaultSyncItems};
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: Text(tr('syncAdjustments')),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  tr(
                    'syncToCount',
                    args: ['${selection.selectedPaths.length}'],
                  ),
                  style: AppTypography.label.copyWith(color: AppColors.text2),
                ),
                const SizedBox(height: 8),
                for (final item in SyncItem.values)
                  CheckboxListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    value: items.contains(item),
                    title: Text(
                      tr(item.labelKey),
                      style: AppTypography.label,
                    ),
                    subtitle: item == SyncItem.locals
                        ? Text(
                            [
                              tr('syncLocalsWarn'),
                              if (src.locals.any((l) => l.effect is HistoryRestoreEffect)) tr('syncSkipsHistoryRestore'),
                            ].join('\n'),
                            style: AppTypography.caption.copyWith(color: AppColors.warning),
                          )
                        : null,
                    onChanged: (v) => setS(() {
                      if (v == true) {
                        items.add(item);
                      } else {
                        items.remove(item);
                      }
                    }),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(tr('cancel')),
            ),
            FilledButton(
              onPressed: items.isEmpty ? null : () => Navigator.pop(ctx, true),
              child: Text(tr('sync')),
            ),
          ],
        ),
      ),
    );

    if (!mounted || ok != true) return;

    // Updates and saves the photos. Local adjustments are converted to the grid of each photo.
    final report = await ref
        .read(shotsNotifierProvider.notifier)
        .syncToPaths(selection.selectedPaths, src, items);
    if (!mounted) return;

    _snack(
      report.describe(
        (key, args) => tr(key, args: args),
        separator: tr('listSeparator'),
      ),
      floating: true,
    );
  }

  /// Merges the selected photos.
  ///
  /// When all are RAW it asks for the output: an editable DNG uses [RawMergeJob]. Everything else,
  /// that is standard images, mixed selections and PNG output, uses [HdrMergeJob].
  Future<void> _hdrMergeSelected() async {
    final paths = ref.read(exportSelectionNotifierProvider).selectedPaths.toList();
    if (paths.length < 2) return;
    // If this page goes away during the merge, the result is still added.
    final shots = ref.read(shotsNotifierProvider.notifier);
    final raws = paths.where(RawFormats.isRaw).length;
    RawMergeOptions? options;
    if (raws == paths.length) {
      options = await showRawMergeDialog(context, count: raws);
      if (options == null || !mounted) return;
    }
    if (options != null && options.dng) {
      final output = await _runMerge(ref.read(rawMergeJobProvider)(paths, deghost: options.deghost));
      if (output == null) return;
      final (:file, :result) = output;
      _addMerged(
        shots,
        file,
        ['hdrMergeComplete', if (result.deghostDropped) 'rawMergeNotDeghosted'],
        develop: options.auto
            ? rawMergeAuto(result.histogram, baselineExposure: result.baselineExposure)
            : null,
      );
    } else {
      final file = await _runMerge(HdrMergeJob(paths));
      if (file == null) return;
      _addMerged(shots, file, ['hdrMergeComplete', if (raws > 0 && raws < paths.length) 'hdrMergeRawOnlyHint']);
    }
  }

  /// Runs [job]. Explains why it is impossible. Returns null when it was cancelled or failed.
  Future<T?> _runMerge<T>(MergeJob<T> job) async {
    try {
      return await runHdrMerge(context, job);
    } catch (e) {
      _snack(mergeErrorText(e) ?? tr('hdrMergeFailed'));
      return null;
    }
  }

  /// Adds the merged [file] to the list, opens it and shows [notes]. [develop] holds its initial
  /// adjustments. Leaves multi-select, because export and sync must no longer apply to the photos
  /// that were merged.
  void _addMerged(ShotsNotifier shots, File file, List<String> notes, {DevelopParams? develop}) {
    shots.addFiles([file.path], anyMode: true, develop: develop);
    if (!mounted) return;
    final selection = ref.read(exportSelectionNotifierProvider.notifier);
    if (ref.read(exportSelectionNotifierProvider).multiSelectMode) selection.toggleMode();
    _snack(notes.map((key) => tr(key)).join('\n'), floating: true);
  }
}
