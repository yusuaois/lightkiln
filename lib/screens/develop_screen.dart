import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' as ui;

import 'package:easy_localization/easy_localization.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image/image.dart' as img_pkg;
import 'package:path/path.dart' as p;

import '../core/document/document.dart';
import '../core/constants/hdr_constants.dart';
import '../core/constants/raw_formats.dart';
import '../core/models/adjustment_params.dart';
import '../core/models/v1_document_interop.dart';
import '../core/models/export_config.dart';
import '../core/models/export_job.dart';
import '../core/models/sync_options.dart';
import '../core/models/tethered_shot.dart';
import '../core/theme/app_colors.dart';
import '../core/theme/app_typography.dart';
import '../native/raw_bridge.dart';
import '../render/graph/shader_registry.dart';
import '../render/raw_to_ui_image.dart';
import '../services/hdr/hdr_isolate.dart';
import '../services/image/image_loader.dart';
import '../services/debug/debug_log_service.dart';
import '../services/export/sidecar_service.dart';
import '../services/ai/ai_color_service.dart';
import '../services/ai/ai_input_renderer.dart';
import '../services/ai/ai_settings.dart';
import '../services/lens/lensfun_database.dart';
import '../services/lens/lensfun_update_service.dart';
import '../services/app/app_settings.dart';
import '../services/app/update_service.dart';
import '../services/app/user_error.dart';
import '../state/providers.dart';
import '../widgets/app/app_exit_guard.dart';
import '../widgets/develop/horizontal_adjustment_panel.dart';
import '../widgets/ai/ai_settings_dialog.dart';
import '../widgets/ai/ai_suggestion_dialog.dart';
import '../widgets/tether/camera_picker_dialog.dart';
import '../widgets/develop/develop_misc_widgets.dart';
import '../widgets/develop/develop_top_bar.dart';
import '../widgets/export/export_dialog.dart';
import '../widgets/preview/preview_area.dart';
import '../core/keybindings/develop_key_handler.dart';
import 'folder_import_screen.dart';
import '../widgets/develop/histogram_panel.dart';
import '../widgets/develop/histogram_info_combo.dart';
import '../widgets/app/image_info_bar.dart';
import '../widgets/develop/vertical_adjustment_panel.dart';
import '../widgets/develop/sections/preset/preset_section.dart';
import '../widgets/tether/tether_widgets.dart';
import 'settings_screen.dart';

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
  static const _bottomPanelMinHeight = 250.0;
  static const _bottomPanelMaxHeight = 520.0;
  static const _handleBarHeight = 14.0; // 拖拽手柄高度

  // HDR 进度对话框的 StateSetter
  StateSetter? _hdrDialogSetState;

  // 底部面板折叠状态（仅隐藏图片滑块，不改变面板高度）
  bool _bottomPanelCollapsed = false;

  // 拖拽去抖累加器（避免每帧 setState 重建子树）
  double _panelDragAccum = 0;
  Offset _histDragAccum = Offset.zero;
  static const _panelDragThreshold = 4.0;
  static const _histDragThreshold = 3.0;

  /// 快捷键所在的一层；进出全屏是同一个
  final _keysNode = FocusNode(debugLabel: 'develop keys');

  @override
  void initState() {
    super.initState();
    FocusManager.instance.addListener(_keepKeysFocused);
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) => _silentUpdateCheck());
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
    FocusManager.instance.removeListener(_keepKeysFocused);
    _keysNode.dispose();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  Future<void> _silentUpdateCheck() async {
    _silentAppUpdateCheck();
    _silentLensfunUpdateCheck();
  }

  Future<void> _silentAppUpdateCheck() async {
    try {
      final info = await UpdateService.check();
      if (info == null || !info.hasUpdate || !mounted) return;
      final ignored = await UpdateService.ignoredVersion();
      if (ignored == info.latestVersion) return;
      if (!mounted) return;
      showDialog(
        context: context,
        builder: (_) => UpdateDialog(info: info, showIgnore: true),
      );
    } catch (_) {}
  }

  Future<void> _silentLensfunUpdateCheck() async {
    try {
      final latestSha = await LensfunUpdateService.fetchLatestSha();
      if (latestSha == null) {
        debugPrint('[LensfunDB] Startup check: failed to fetch latest SHA');
        return;
      }
      debugPrint('[LensfunDB] Startup check: latest SHA=$latestSha');
      await LensfunDatabase.instance.ensureReleased();
      final localSha = await LensfunUpdateService.localSha();
      if (localSha == latestSha) {
        debugPrint('[LensfunDB] Startup check: already up to date ($localSha)');
        return;
      }
      debugPrint(
        '[LensfunDB] Startup check: updating from ${localSha ?? "none"} to $latestSha',
      );
      final ok = await LensfunUpdateService.downloadAndExtract(latestSha);
      if (ok) {
        debugPrint('[LensfunDB] Startup check: updated to $latestSha');
      } else {
        debugPrint('[LensfunDB] Startup check: download failed');
      }
    } catch (e) {
      debugPrint('[LensfunDB] Startup check error: $e');
    }
  }

  Future<void> _startFolderTether() async {
    String? folder = ref.read(tetherFolderProvider);
    folder ??= await AppSettings.getTetherFolder();

    if (folder != null) {
      final exists = await Directory(folder).exists();
      if (!exists) {
        await ref.read(tetherFolderProvider.notifier).clear();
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
            style: AppTypography.bodyLarge,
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
    final controller = CameraNotifier.createController();
    final pick = await showDialog<CameraPickResult>(
      context: context,
      builder: (_) => CameraPickerDialog(controller: controller),
    );
    if (pick == null) return;
    try {
      await ref
          .read(cameraNotifierProvider.notifier)
          .start(
            controller: controller,
            camera: pick.camera,
            saveFolder: pick.saveFolder,
          );
    } catch (e) {
      _snack(tr('cameraError', args: [e.toString()]));
    }
  }

  Future<void> _stopAllTether() async {
    final camActive = ref.read(cameraNotifierProvider).isActive;
    if (camActive) {
      await ref.read(cameraNotifierProvider.notifier).stop();
    }
    await ref.read(tetherSessionNotifierProvider.notifier).stop();
  }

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
  Future<void> _showAISettings() async {
    await showDialog<bool>(
      context: context,
      builder: (_) => const AISettingsDialog(),
    );
    if (!mounted) return;
    final auto = await AISettings.getAutoAI();
    ref.read(aiAutoNotifierProvider.notifier).setEnabled(auto);
  }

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
    if (ref.read(documentProvider).doc == null) return;

    final result = await showDialog<AIColorSuggestion>(
      context: context,
      barrierDismissible: false,
      builder: (_) => AISuggestionDialog(
        currentParams:
            ref.read(documentProvider).doc?.v1Global ?? AdjustmentParams.neutral,
        renderPreviewToFile: () async {
          return AIInputRenderer.renderToTempFile(
            shaders,
            sourceImage: image.uiImage,
            params: ref.read(documentProvider).doc!,
            maxEdge: await AISettings.getMaxEdge(),
          );
        },
      ),
    );

    if (result != null && mounted) {
      ref.read(documentProvider.notifier).applyV1Global(result.applyTo);
      _snack(
        tr("aiColorSuggestionApplied", args: [result.mood]),
        floating: true,
        seconds: 2,
      );
    }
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

    final result = await showExportDialog(
      context,
      tasks: tasks,
      initialQuality: ref.read(exportQualityProvider),
      initialTemplate: ref.read(exportTemplateProvider),
    );
    if (result == null) return;
    if (!mounted) return;

    // 记住模板
    ref.read(exportTemplateProvider.notifier).set(result.filenameTemplate);
    final folder = await FilePicker.getDirectoryPath(dialogTitle: tr('saveTo'));
    if (folder == null || !mounted) return;

    // 快照当前全局 LUT
    final config = ExportConfig(
      format: result.format,
      jpegQuality: result.jpegQuality,
      filenameTemplate: result.filenameTemplate,
      outputDir: folder,
      writeExif: result.writeExif,
    );

    // 组装 jobs
    final baseId = DateTime.now().microsecondsSinceEpoch;
    final jobs = <ExportJob>[
      for (int i = 0; i < tasks.length; i++)
        ExportJob(
          id: '${baseId}_$i',
          inputPath: tasks[i].path,
          displayName: p.basename(tasks[i].path),
          document: tasks[i].document,
          config: config,
          seq: i + 1,
        ),
    ];

    ref.read(exportQueueProvider.notifier).enqueue(jobs);

    // 退出多选（若批量）
    if (tasks.length > 1) {
      ref.read(exportSelectionNotifierProvider.notifier).toggleMode();
    }

    _snack(
      tr('exportQueued', args: ['${jobs.length}']),
      floating: true,
      seconds: 2,
    );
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
        behavior: floating ? SnackBarBehavior.floating : SnackBarBehavior.fixed,
        duration: Duration(seconds: seconds),
        action: action,
      ),
    );
  }

  // Build
  @override
  Widget build(BuildContext context) {
    final isVertical =
        MediaQuery.of(context).size.width < 600 &&
        MediaQuery.of(context).orientation == Orientation.portrait;
    final landscape =
        MediaQuery.of(context).orientation == Orientation.landscape;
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
      _snack(
        tr(switch (notice.kind) {
          EditNoticeKind.spotHealNoSource => 'spotHealNoSource',
          EditNoticeKind.spotHealFailed => 'spotHealFailed',
        }),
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
        SidecarWriteFailedNotice(:final result) => tr(
          'sidecarWriteFailed',
          args: [name, result.message],
        ),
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
      final active = ref.read(activeShotPathProvider);
      if (next.isEmpty) return;
      if (active == null || !next.any((s) => s.path == active)) {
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
    ref.listen(imageNotifierProvider, (prev, next) {
      final prevPath = prev?.value?.path;
      final nextPath = next.value?.path;
      if (next.value != null && prev?.value == null) {
        LensfunDatabase.instance.ensureLoaded();
      }
      if (prevPath != null && nextPath != null && prevPath != nextPath) {
        exitCurrentTool(ref);
      }
    });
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
        color: AppColors.panelBg,
        borderRadius: borderRadius,
      ),
      clipBehavior: Clip.antiAlias,
      child: child,
    );
  }

  Widget _buildVerticalLayout() {
    final d = _buildLayoutData();
    final hasImage = d.image != null && d.shaders != null;
    final overlay = ref.watch(activeOverlayProvider);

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
                  return Stack(
                    children: [
                      const Positioned.fill(child: PreviewArea()),
                      if (hasImage && overlayWidget != null) overlayWidget,
                      if (hasImage && overlayWidget == null)
                        Positioned(
                          left: _histogramPosition.dx,
                          top: _histogramPosition.dy,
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
                                _histogramPosition = Offset(
                                  (_histogramPosition.dx + _histDragAccum.dx)
                                      .clamp(
                                        0.0,
                                        previewSize.width - _miniHistogramW,
                                      ),
                                  (_histogramPosition.dy + _histDragAccum.dy)
                                      .clamp(
                                        0.0,
                                        previewSize.height - _miniHistogramH,
                                      ),
                                );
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
                      duration: const Duration(milliseconds: 120),
                      curve: Curves.easeOut,
                      height: _bottomPanelHeight,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          // 拖拽手柄 — 点击折叠 / 恢复图片滑块
                          GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: () {
                              setState(() {
                                _bottomPanelCollapsed = !_bottomPanelCollapsed;
                              });
                            },
                            onVerticalDragUpdate: (details) {
                              _panelDragAccum += details.delta.dy;
                              if (_panelDragAccum.abs() < _panelDragThreshold) {
                                return;
                              }
                              setState(() {
                                _bottomPanelHeight =
                                    (_bottomPanelHeight - _panelDragAccum).clamp(
                                      _bottomPanelMinHeight,
                                      _bottomPanelMaxHeight,
                                    );
                              });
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
                          if (!_bottomPanelCollapsed &&
                              d.shotCount > 0 &&
                              !d.cropEditMode)
                            _buildThumbStrip(d.activeShot, d.selection.multiSelectMode),
                          // 信息栏
                          ImageInfoBar(onImport: _importImages),
                          // 调整面板 — 填充剩余空间
                          Expanded(
                            child: VerticalAdjustmentPanel(
                              onChanged: _onParamsChanged,
                            ),
                          ),
                        ],
                      ),
                    ); // AnimatedContainer end
                  }, // Builder end
                ),
              ),
            ),
          ] else
            ImageInfoBar(onImport: _importImages),
        ],
      ),
    );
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
                              onImport: _importImages,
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
    CameraState cameraState,
  ) {
    return TetherStatusBar(
      watchPath: cameraState.modelName != null
          ? '${cameraState.modelName} → ${session.watchPath}'
          : session.watchPath,
      shotCount: shotCount,
      lastShotAt: session.lastShotAt,
      onStop: _stopAllTether,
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
                  style: AppTypography.bodyLarge.copyWith(
                    color: AppColors.mediumText,
                  ),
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
                      style: AppTypography.bodyLarge,
                    ),
                    subtitle: item == SyncItem.locals
                        ? Text(
                            [
                              tr('syncLocalsWarn'),
                              if (src.locals.any((l) => l.effect is HistoryRestoreEffect)) tr('syncSkipsHistoryRestore'),
                            ].join('\n'),
                            style: AppTypography.labelMedium.copyWith(
                              color: AppColors.semanticWarning.withValues(
                                alpha: 0.8,
                              ),
                            ),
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
    final aspectDiffers = await ref
        .read(shotsNotifierProvider.notifier)
        .syncToPaths(selection.selectedPaths, src, items);
    if (!mounted) return;

    _snack(
      aspectDiffers > 0
          ? tr('syncAspectWarn', args: ['$aspectDiffers'])
          : tr('syncDone', args: ['${selection.selectedPaths.length}']),
      floating: true,
    );
  }

  Future<void> _hdrMergeSelected() async {
    final selection = ref.read(exportSelectionNotifierProvider);
    final paths = selection.selectedPaths.toList();
    if (paths.length < 2) return;

    // 进度状态
    double progress = 0;
    String phaseText = tr('hdrMergeProgress');

    void updateProgress(double p, String phase) {
      progress = p;
      phaseText = phase;
      _hdrDialogSetState?.call(() {});
    }

    bool isStarted = false;
    try {
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => StatefulBuilder(
          builder: (context, setDialogState) {
            _hdrDialogSetState = setDialogState;

            if (!isStarted) {
              isStarted = true;
              Future.microtask(() => _hdrMergeExecute(paths, updateProgress));
            }
            return AlertDialog(
              backgroundColor: AppColors.elevatedBg,
              content: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  LinearProgressIndicator(
                    value: progress,
                    minHeight: 4,
                    borderRadius: BorderRadius.circular(2),
                  ),
                  const SizedBox(height: 16),
                  Text(phaseText, style: AppTypography.bodyLarge),
                ],
              ),
            );
          },
        ),
      );
    } catch (e, st) {
      debugPrint('[HDR] Unexpected: $e');
      debugPrint('[HDR] Stack: $st');
    } finally {
      _hdrDialogSetState = null;
    }
  }

  Future<void> _hdrMergeExecute(
    List<String> paths,
    void Function(double, String) updateProgress,
  ) async {
    // 正在解码的那一张：解码失败时提示里要带文件名
    String? decoding;
    try {
      // 阶段 1：解码图片（0%~kProgressDecodeEnd）
      debugPrint('[HDR] Merging ${paths.length} images');
      final images = <Uint8List>[];
      late int w, h;
      for (int i = 0; i < paths.length; i++) {
        decoding = paths[i];
        updateProgress(
          kProgressDecodeEnd * i / paths.length,
          tr('hdrMergeDecoding', args: ['${i + 1}', '${paths.length}']),
        );
        debugPrint('[HDR] Decoding ${i + 1}/${paths.length}: ${paths[i]}');
        final ui.Image img;
        if (RawFormats.isStandard(paths[i])) {
          img = (await ImageLoader.decodeFull(paths[i])).$1;
        } else {
          final raw = await RawBridge.decodeFull(paths[i]);
          img = await rawToUiImage(raw, maxEdge: -1);
        }
        final imgW = img.width;
        final imgH = img.height;
        debugPrint('[HDR] Decoded ${imgW}x$imgH');
        final byteData = await img.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        );
        // 复制像素数据后释放图像（byteData 底层缓冲区随 dispose 失效）
        final pixels = byteData?.buffer.asUint8List();
        img.dispose();
        if (pixels == null) throw Exception('Decode failed for ${paths[i]}');
        if (i == 0) {
          w = imgW;
          h = imgH;
        } else if (imgW != w || imgH != h) {
          throw Exception('Size mismatch: ${imgW}x$imgH vs ${w}x$h');
        }
        images.add(Uint8List.fromList(pixels));
        debugPrint('[HDR] Image ${i + 1} ready, ${pixels.length} bytes');
      }
      decoding = null;
      updateProgress(kProgressDecodeEnd, tr('hdrMergeFusing'));

      // 阶段 2：Isolate 对齐 + 融合（kProgressDecodeEnd~kProgressFusionEnd）
      debugPrint('[HDR] Launching Isolate for ${w}x$h alignment + fusion...');
      final receivePort = ReceivePort();
      final progressPort = ReceivePort();
      try {
        await Isolate.spawn(
          hdrFuseIsolate,
          HdrIsolateParams(
            sendPort: receivePort.sendPort,
            images: images,
            width: w,
            height: h,
            align: true,
            progressPort: progressPort.sendPort,
            logFilePath: DebugLogService.instance.logFilePath,
          ),
        );
      } catch (spawnError) {
        debugPrint('[HDR] Isolate spawn failed: $spawnError');
        receivePort.close();
        progressPort.close();
        throw Exception('Isolate spawn failed: $spawnError');
      }
      debugPrint('[HDR] Isolate spawned, waiting for result...');

      // 监听对齐/融合进度
      bool alignSkipped = false;
      progressPort.listen((Object? msg) {
        if (msg is double) {
          if (msg < 0) {
            alignSkipped = true;
            return;
          }
          final phase = (!alignSkipped && msg < kProgressAlignEnd)
              ? tr('hdrAlignConverting')
              : tr('hdrMergeFusing');
          updateProgress(msg, phase);
        }
      });

      final Object? rawResult = await receivePort.first.timeout(
        const Duration(minutes: 10),
        onTimeout: () {
          debugPrint('[HDR] Isolate timed out');
          receivePort.close();
          progressPort.close();
          return 'HDR fusion timed out';
        },
      );
      receivePort.close();
      progressPort.close();

      if (rawResult is String) {
        debugPrint('[HDR] Isolate error: $rawResult');
        throw Exception(rawResult);
      }

      final result = rawResult as Uint8List;
      debugPrint('[HDR] Isolate returned: ${result.length} bytes');

      // 阶段 3：保存（kProgressSaveStart~100%）
      updateProgress(kProgressSaveStart, tr('hdrMergeSaving'));
      final srcDir = p.dirname(paths.first);
      final srcName = p.basenameWithoutExtension(paths.first);
      final usePng = RawFormats.isLossless(paths.first);
      final outPath = p.join(
        srcDir,
        '${srcName}_HDR${usePng ? '.png' : '.jpg'}',
      );

      final completer = Completer<ui.Image>();
      ui.decodeImageFromPixels(
        result,
        w,
        h,
        ui.PixelFormat.rgba8888,
        completer.complete,
      );
      final mergedImage = await completer.future;

      if (usePng) {
        final pngData = await mergedImage.toByteData(
          format: ui.ImageByteFormat.png,
        );
        if (pngData != null) {
          await File(outPath).writeAsBytes(pngData.buffer.asUint8List());
        }
      } else {
        final rawBytes = await mergedImage.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        );
        if (rawBytes != null) {
          final img = img_pkg.Image.fromBytes(
            width: w,
            height: h,
            bytes: rawBytes.buffer,
            format: img_pkg.Format.uint8,
            numChannels: 4,
          );
          final jpgBytes = img_pkg.encodeJpg(img, quality: 95);
          await File(outPath).writeAsBytes(jpgBytes);
        }
      }
      mergedImage.dispose();
      debugPrint('[HDR] Saved: $outPath');

      updateProgress(1.0, tr('hdrMergeComplete'));

      // 关闭 dialog
      if (mounted) Navigator.of(context).pop();

      // 添加到 shot list
      ref.read(shotsNotifierProvider.notifier).addFiles([outPath]);
      _snack(tr('hdrMergeComplete'), floating: true);
    } catch (e, st) {
      debugPrint('[HDR] Execute failed: $e');
      debugPrint('[HDR] Stack: $st');
      if (mounted) Navigator.of(context).pop();
      // 某一张用的是不支持的压缩格式：说明是哪一张、什么原因；其余的失败照旧
      final failed = decoding;
      _snack(
        e is RawUnsupportedCompressionException && failed != null
            ? userErrorText(e, path: failed)
            : tr('hdrMergeFailed'),
      );
    }
  }

  Future<void> _importImages() async {
    if (Platform.isAndroid) {
      final navigator = Navigator.of(context);
      final notifier = ref.read(shotsNotifierProvider.notifier);
      final paths = await openFolderImport(navigator);
      if (paths != null && paths.isNotEmpty) {
        notifier.addFiles(paths);
      }
    } else {
      final notifier = ref.read(shotsNotifierProvider.notifier);
      final result = await FilePicker.pickFiles();
      if (result == null || result.files.isEmpty) return;
      final paths = result.files
          .map((f) => f.path)
          .whereType<String>()
          .toList();
      if (paths.isNotEmpty) {
        notifier.addFiles(paths);
      }
    }
  }
}
