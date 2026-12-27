import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:easy_localization/easy_localization.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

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
import '../services/hdr/hdr_merge_job.dart';
import '../services/hdr/raw_merge_auto.dart';
import '../services/export/sidecar_service.dart';
import '../services/ai/ai_color_service.dart';
import '../services/ai/ai_input_renderer.dart';
import '../services/ai/ai_settings.dart';
import '../services/lens/lensfun_update_service.dart';
import '../services/notifications/export_notification_service.dart';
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
import '../widgets/app/update_notice.dart';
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

  // 底部面板动态高度
  double _bottomPanelHeight = 400;
  // 裁剪时面板的高：进裁剪时最矮，拉过才有数；退出裁剪就丢掉，上面那个不动
  double? _cropPanelHeight;
  static const _bottomPanelMinHeight = 250.0; // 再矮就放不下缩略图条
  static const _bottomPanelMaxHeight = 520.0;
  static const _bottomPanelLowest = 160.0; // 手柄、信息栏和标签加起来
  static const _handleBarHeight = 14.0; // 拖拽手柄高度

  // 底部面板折叠状态（仅隐藏图片滑块，不改变面板高度）
  bool _bottomPanelCollapsed = false;

  // 拖拽去抖累加器（避免每帧 setState 重建子树）
  double _panelDragAccum = 0;
  Offset _histDragAccum = Offset.zero;
  static const _panelDragThreshold = 4.0;
  static const _histDragThreshold = 3.0;

  /// 快捷键所在的一层；进出全屏是同一个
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

  /// 启动时设置文件是坏的：说换上了哪一份
  void _settingsRepairNotice() {
    final repair = PreferencesFile.repaired;
    if (repair == null) return;
    PreferencesFile.repaired = null;
    _snack(tr(repair.restored ? 'settingsRestored' : 'settingsReset', args: [repair.damagedPath]), seconds: 10);
  }

  /// 文字框放掉焦点（点别处、按 Enter、被卸载）后焦点落在路由的作用域上，那在快捷键这一层的外面，按键到不了这里：
  /// 接回来。只认这一个作用域：切走窗口时焦点暂时在根作用域上，回来时要还给原来的控件
  void _keepKeysFocused() {
    final scope = _keysNode.enclosingScope;
    if (scope != null && FocusManager.instance.primaryFocus == scope) _keysNode.requestFocus();
  }

  /// 切走窗口之后，正按着的键松开时这里收不到
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) return;
    releaseHeldActions(ref);
    ref.read(altHeldProvider.notifier).appLeft();
  }

  /// 打开对话框、别的页面时同样
  void _onKeysFocusChange(bool focused) {
    if (!focused && mounted) releaseHeldActions(ref);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _cameraArrivals.dispose();
    FocusManager.instance.removeListener(_keepKeysFocused);
    _keysNode.dispose();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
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
      final exists = await Directory(folder).exists();
      if (!exists) {
        await ref.read(tetherFolderProvider.notifier).set(null);
        folder = null;
      }
    }

    if (folder == null) {
      final picked = await FilePicker.getDirectoryPath(
        dialogTitle: tr('tetherFolderChoose'),
      );
      if (picked == null || picked.isEmpty) return;

      if (!mounted) return;
      final remember = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(tr("settingsRememberFolder")),
          content: Text(
            '${tr("settingsRememberAsDefaultDesc")}\n\n$picked',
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

  /// 窗口看得见、上面没有盖着别的，并且没有在联机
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
        final folder = ref.read(tetherFolderProvider);
        if (folder != null && await Directory(folder).exists()) {
          await _tetherTo(ref.read(newCameraControllerProvider)(), camera, folder);
        } else if (mounted) {
          await _startCameraTether();
        }
      },
    ),
  );

  Future<void> _stopAllTether() => stopTethering(ProviderScope.containerOf(context, listen: false));

  /// 全局调色面板的修改：写回文档的全局部分（滑块拖动中预览、松手提交）
  void _onParamsChanged(AdjustmentParams p) {
    ref.read(documentProvider.notifier).edit((d) => d.withV1Global(p));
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
    // 换照片时文档先换、图后到：不是同一张，就当还没有图。存不了编辑的照片不去问
    if (path == null || doc == null || readOnly || image.path != path) return;

    final result = await showDialog<AIColorSuggestion>(
      context: context,
      barrierDismissible: false,
      builder: (_) => AISuggestionDialog(
        currentParams: doc.v1Global,
        renderPreviewToFile: () async {
          return AIInputRenderer.renderToTempFile(
            shaders,
            sourceImage: image.uiImage,
            params: doc,
            maxEdge: await AISettings.getMaxEdge(),
          );
        },
      ),
    );

    if (result == null || !mounted) return;
    // 对话框开着的时候，联机来了新照片会换过去
    final applied = ref.read(aiAutoNotifierProvider.notifier).applyTo(path, result);
    _snack(
      applied ? tr("aiColorSuggestionApplied", args: [result.mood]) : tr('photoChangedNotApplied'),
      floating: true,
      seconds: 2,
    );
  }

  // Export：弹配置对话框 → 选目录 → 组装 jobs → 入队
  Future<void> _showExportDialog() async {
    final shaders = ref.read(shaderRegistryProvider).value;
    if (shaders == null) return;

    final tasks = ref.read(exportTasksProvider);
    if (tasks.isEmpty) {
      _snack(tr('noShotsSelected'));
      return;
    }

    final watermark = ref.read(watermarkConfigProvider);
    final result = await showExportDialog(
      context,
      tasks: tasks,
      withWatermark: watermark.enabled,
      initialFormat: ref.read(exportFormatProvider),
      initialQuality: ref.read(exportQualityProvider),
      initialTemplate: ref.read(exportTemplateProvider),
    );
    if (result == null) return;
    if (!mounted) return;

    // 记住格式、模板、文件夹
    ref.read(exportFormatProvider.notifier).set(result.format);
    ref.read(exportTemplateProvider.notifier).set(result.filenameTemplate);
    final last = ref.read(exportFolderProvider);
    final folder = await FilePicker.getDirectoryPath(
      dialogTitle: tr('saveTo'),
      // Windows 上从一个没有了的文件夹开始会出错
      initialDirectory: last != null && await Directory(last).exists() ? last : null,
    );
    if (folder == null || !mounted) return;
    ref.read(exportFolderProvider.notifier).set(folder);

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

    // 退出多选（若批量）
    if (tasks.length > 1) {
      ref.read(exportSelectionNotifierProvider.notifier).toggleMode();
    }

    _snack(
      tr('exportQueued', args: ['${tasks.length}']),
      floating: true,
      seconds: 2,
    );
  }

  /// 首页下方的更新提示的顶离窗口底多远；没有它，或者它高过窗口下面三分之一（矮的窗口）时是 null
  double? _aboveStartNotice() {
    final box = startPageUpdateNotice.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.hasSize || box.size.isEmpty) return null;
    final height = MediaQuery.sizeOf(context).height;
    final above = height - box.localToGlobal(Offset.zero).dy;
    return above > 0 && above <= height / 3 ? above : null;
  }

  /// [extraAction]：SnackBar 只能放一个 action，第二个按钮放在文字下方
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
    // 首页有更新提示：浮到它上面，不盖住它的按钮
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
        // 带按钮的默认一直留着，后面的提示就都排在它后面
        persist: false,
        action: action,
      ),
    );
  }

  // Build
  @override
  Widget build(BuildContext context) {
    final width = MediaQuery.of(context).size.width;
    final landscape =
        MediaQuery.of(context).orientation == Orientation.landscape;
    // 再窄，横向布局里照片就剩不到一百像素宽了；竖着的窗口（折叠屏）要更宽一些才比竖向布局划算
    final isVertical = width < (landscape ? 600 : 720);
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
        SystemChrome.setEnabledSystemUIMode(
          landscape ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge,
        );
      });
    }
  }

  void _setupListeners(WidgetRef ref) {
    // 污点修复的源点（搜索、写回）：这个页面在的时候一直开着；它要告诉用户的事走提示条
    ref.listen(spotHealResolverProvider, (_, _) {});
    ref.listen(editNoticesProvider, (prev, next) {
      final notice = next.value;
      if (notice == null || !mounted) return;
      // 导出的两种：留久一点，带「查看」打开导出队列
      final export = notice.kind == EditNoticeKind.exportFailed || notice.kind == EditNoticeKind.exportSelectionMissing;
      _snack(
        switch (notice.kind) {
          EditNoticeKind.spotHealNoSource => tr('spotHealNoSource'),
          EditNoticeKind.spotHealFailed => tr('spotHealFailed'),
          EditNoticeKind.newShotHidden => tr('newShotHidden'),
          EditNoticeKind.exportFailed => tr('exportSomeFailed', args: ['${notice.count}']),
          EditNoticeKind.exportSelectionMissing => ExportNotificationService.selectionMissingText(
            notice.count,
            notice.name,
          ),
        },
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
      // 读不出、对不上的图修改不会保存：提示里给「重新读取」
      final reloadable =
          notice is SidecarReadFailedNotice || notice is SidecarConflictNotice;
      // 批量导入时可能连续出现多条，只留最新的一条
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
        // 只对内容读不懂（损坏）的文件：暂时读不出、对不上的原文件可能是好的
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
      // 当前这张不合筛选了换到哪一张，在 [ShotsNotifier.leaveHidden]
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

  /// 返回键收起盖在最上面的一样，一次一样；什么都没有开着时回 false。曲线浮层只有竖屏有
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
        // 确认 + 提交 + 把等着的保存写完（AppExitGuard.confirmExit），然后才退出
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
                  // 按着移动画面的键时，点两下也只是平移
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

  // 集中读取两个布局共用的 9 个 provider，消除重复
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
      // 每次编辑都写回照片列表：整个页面只看有几张，内容由缩略图条自己看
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

  /// 统一卡片包裹器 — 圆角 + 悬浮间距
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
    // 窗口矮（分屏）：面板让一截给预览区，也能拉得更矮
    final windowHeight = MediaQuery.of(context).size.height;
    // 标签行跟着系统字号长高，最矮的两档跟着加
    final tabGrowth = VerticalAdjustmentPanel.tabGrowth(context);
    final stripHeight = _bottomPanelMinHeight + tabGrowth;
    final lowest = (windowHeight * 0.4).clamp(_bottomPanelLowest + tabGrowth, stripHeight);
    final highest = math.max(lowest, math.min(_bottomPanelMaxHeight, windowHeight * 0.6));
    // 裁剪时面板收到只剩手柄、信息栏和标签行，地方让给照片；还能往上拉
    final cropLowest = _bottomPanelLowest + tabGrowth;
    double panelHeight() => d.cropEditMode
        ? (_cropPanelHeight ?? cropLowest).clamp(cropLowest, highest)
        : _bottomPanelHeight.clamp(lowest, highest);
    // 缩略图条：裁剪时不用；收起了、面板太矮、曲线浮层占着面板时没有地方放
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
          // ── 预览区域：悬浮卡片 ──
          Expanded(
            child: _buildFloatingCard(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final previewSize = Size(
                    constraints.maxWidth,
                    constraints.maxHeight,
                  );
                  final overlayWidget = overlay.buildOverlay(context);
                  // 预览区矮了，小直方图跟着往里让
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
            // 底部调整面板：悬浮卡片 可拖拽高度 + 折叠；自己一层，预览区每帧重画时不连带重画面板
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
                      // 进裁剪时一步到位：裁剪面板摆在预览区里，预览区慢慢长高的那几帧它放不下
                      duration: d.cropEditMode ? Duration.zero : const Duration(milliseconds: 120),
                      curve: Curves.easeOut,
                      height: panelHeight(),
                      child: LayoutBuilder(
                        builder: (_, box) {
                          final stripFits = box.maxHeight >= stripHeight;
                          return Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              // 拖拽手柄 — 点击折叠 / 恢复图片滑块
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
                              // 图片滑块 — 点击手柄折叠 / 恢复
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
                              // 信息栏
                              ImageInfoBar(onImport: () => importPhotos(context)),
                              // 调整面板 — 填充剩余空间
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

  /// 要在缩略图条上挑照片：条先摆回来
  void _multiSelectOnStrip() {
    ref.read(activeOverlayProvider.notifier).close();
    setState(() => _bottomPanelCollapsed = false);
    ref.read(exportSelectionNotifierProvider.notifier).toggleMode();
  }

  Widget _buildHorizontalLayout() {
    final d = _buildLayoutData();
    final showHistogram = !ref.watch(histogramCollapsedProvider);

    return Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        children: [
          _buildFloatingCard(
            child: DevelopTopBar(
              onExport: _showExportDialog,
              onSync: _syncToSelected,
              onHdrMerge: _hdrMergeSelected,
              onTetherFolder: _startFolderTether,
              onTetherCamera: _startCameraTether,
              onStopTether: _stopAllTether,
              onAI: _showAISuggestion,
              onAILongPress: _showAISettings,
            ),
          ),
          const SizedBox(height: 12),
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
        ],
      ),
    );
  }

  Widget _buildThumbStrip(TetheredShot? active, bool multiSelect, {Axis axis = Axis.horizontal}) => Consumer(
    builder: (context, ref, _) => TetherThumbStrip(
      // 换了筛选就当是刚出来的：露出当前这张
      key: ObjectKey(ref.watch(shotFilterProvider)),
      shots: ref.watch(filteredShotsProvider),
      activeShot: active,
      onSelect: _onThumbTap,
      multiSelectMode: multiSelect,
      selectedShots: ref.watch(selectedShotsProvider),
      axis: axis,
    ),
  );

  /// 横向布局的右侧面板：全局参数只在这里读，改一次只重建这块面板（直方图那一块由外面建好传进来，不跟着重建）；
  /// 自己一层，预览区每帧重画时不连带重画面板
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
          : session.watchPath,
      shotCount: shotCount,
      lastShotAt: session.lastShotAt,
      onStop: _stopAllTether,
      waitingFor: cameraState.isWaiting ? cameraState.modelName : null,
      camera: showsCamera && cameraState.isActive ? cameraState : null,
      preserveParams: preserve,
      onPreserveChanged: _togglePreserve,
    );
  }

  /// 文档只在这里面读：每次编辑只重建直方图，不重建整个页面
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

    // 更新并保存被同步的图（局部调整按目标图的网格换算）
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

  /// 选的全是 RAW：先问存成什么，能再调的 DNG 走 [RawMergeJob]。其余的（普通图片、混着选、要存成 PNG 的）走
  /// [HdrMergeJob]
  Future<void> _hdrMergeSelected() async {
    final paths = ref.read(exportSelectionNotifierProvider).selectedPaths.toList();
    if (paths.length < 2) return;
    // 合到一半这一页没了，合好的照样加进去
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

  /// 跑 [job]。做不了时说明原因；取消了、没做成都回 null
  Future<T?> _runMerge<T>(MergeJob<T> job) async {
    try {
      return await runHdrMerge(context, job);
    } catch (e, st) {
      debugPrint('[HDR] Merge failed: $e\n$st');
      _snack(mergeErrorText(e) ?? tr('hdrMergeFailed'));
      return null;
    }
  }

  /// 合好的 [file] 加进列表、打开，说 [notes] 这几句，退出多选（画面换成了合出来的那一张，导出、同步不该还冲着
  /// 原来选的几张）。[develop]：一开始就调好的
  void _addMerged(ShotsNotifier shots, File file, List<String> notes, {DevelopParams? develop}) {
    shots.addFiles([file.path], anyMode: true, develop: develop);
    if (!mounted) return;
    final selection = ref.read(exportSelectionNotifierProvider.notifier);
    if (ref.read(exportSelectionNotifierProvider).multiSelectMode) selection.toggleMode();
    _snack(notes.map((key) => tr(key)).join('\n'), floating: true);
  }
}
