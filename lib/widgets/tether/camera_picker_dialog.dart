import 'dart:async';
import 'dart:io';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/theme/app_colors.dart';

import '../../core/theme/app_typography.dart';
import '../../services/camera/camera_controller.dart';
import '../../services/files/folder_access.dart';
import '../../state/providers.dart';

class CameraPickResult {
  final DetectedCamera camera;
  final String saveFolder;
  CameraPickResult(this.camera, this.saveFolder);
}

class CameraPickerDialog extends ConsumerStatefulWidget {
  final CameraController controller;
  const CameraPickerDialog({super.key, required this.controller});

  @override
  ConsumerState<CameraPickerDialog> createState() => _CameraPickerDialogState();
}

class _CameraPickerDialogState extends ConsumerState<CameraPickerDialog> {
  List<DetectedCamera> _cameras = [];
  DetectedCamera? _selected;
  String? _folder;
  /// [_detecting]: the user tapped Refresh and waits for the result. [_looking]: a detection is
  /// running, including the ones that repeat on their own.
  bool _detecting = false, _looking = false;
  String? _error;
  bool _rememberAsDefault = false;
  bool _loadedDefault = false;
  Timer? _next;

  @override
  void initState() {
    super.initState();
    _detect();
    _useDefaultFolder();
  }

  @override
  void dispose() {
    _next?.cancel();
    super.dispose();
  }

  Future<void> _useDefaultFolder() async {
    final saved = ref.read(tetherFolderProvider);
    final f = saved == null ? null : await reopenFolder(saved);
    if (f == null || !mounted) return;
    setState(() {
      _folder = f;
      _loadedDefault = true;
    });
  }

  Future<void> _detect({bool quiet = false}) async {
    if (!quiet) {
      setState(() {
        _detecting = true;
        _error = null;
      });
    }
    // The running one counts as this one, so there are never two at once.
    if (_looking) return;
    _looking = true;
    List<DetectedCamera>? found;
    String? error;
    try {
      found = await widget.controller.detectCameras();
    } catch (e) {
      error = e is CameraException ? e.message : e.toString();
    }
    _looking = false;
    if (!mounted) return;
    // An error in a detection that repeats on its own leaves the list as it is.
    if (found != null || _detecting) {
      final list = found ?? const <DetectedCamera>[];
      setState(() {
        _cameras = list;
        _selected = list.where((c) => c.port == _selected?.port).firstOrNull ?? list.firstOrNull;
        _error = error;
        _detecting = false;
      });
    }
    // A connected camera shows up by itself. Not on Android, where every check may ask for USB
    // permission.
    if (Platform.isAndroid) return;
    _next?.cancel();
    _next = Timer(const Duration(seconds: 2), () => _detect(quiet: true));
  }

  Future<void> _pickFolder() async {
    final folder = await pickFolder(title: tr("saveFolderChoose"));
    if (folder == null || !mounted) return;
    setState(() {
      _folder = folder;
      _loadedDefault = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(tr("tetherCamera")),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [_buildCameraSection(), _buildFolderSection()],
          ),
        ),
      ),
      actions: _buildDialogActions(),
    );
  }

  Widget _buildCameraSection() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                tr("detectedCameras"),
                style: AppTypography.label.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            IconButton(
              icon: const Icon(Icons.refresh, size: 16),
              visualDensity: VisualDensity.compact,
              tooltip: tr("reDetect"),
              onPressed: _detecting ? null : () => _detect(),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Container(
          width: double.infinity,
          decoration: BoxDecoration(
            color: AppColors.inset,
            borderRadius: BorderRadius.circular(4),
            border: Border.all(color: AppColors.hairline),
          ),
          padding: const EdgeInsets.all(8),
          constraints: const BoxConstraints(minHeight: 70),
          child: _detecting
              ? const Center(
                  child: SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                )
              : _error != null
              ? Text(
                  _error!,
                  style: AppTypography.label.copyWith(
                    color: AppColors.error,
                  ),
                )
              : _cameras.isEmpty
              ? Text(
                  '${tr("cameraNotFound")}\n${tr("cameraUnsupportedHint")}',
                  style: AppTypography.label.copyWith(
                    color: AppColors.text2,
                  ),
                )
              : Column(
                  children: _cameras.map((c) {
                    final isSel = c == _selected;
                    return InkWell(
                      onTap: () => setState(() => _selected = c),
                      // At least 44 high, for fingers.
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(minHeight: 44),
                        child: Row(
                          children: [
                            Icon(
                              isSel
                                  ? Icons.radio_button_checked
                                  : Icons.radio_button_off,
                              size: 14,
                              color: isSel
                                  ? Theme.of(context).colorScheme.primary
                                  : AppColors.text3,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Wrap(
                                alignment: WrapAlignment.spaceBetween,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                spacing: 8,
                                children: [
                                  Text(c.model, style: AppTypography.label),
                                  Text(
                                    c.port,
                                    style: AppTypography.caption.copyWith(
                                      fontFeatures: const [FontFeature.tabularFigures()],
                                      color: AppColors.text3,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  }).toList(),
                ),
        ),
      ],
    );
  }

  Widget _buildFolderSection() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 14),
        Text(
          tr("saveTo"),
          style: AppTypography.label.copyWith(fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 8),
        if (_loadedDefault)
          Row(
            children: [
              Icon(
                Icons.check_circle_outline,
                size: 12,
                color: Theme.of(context).colorScheme.primary,
              ),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  tr("settingsUsingDefaultFolder"),
                  style: AppTypography.caption.copyWith(
                    color: AppColors.text3,
                  ),
                ),
              ),
            ],
          ),
        if (!_loadedDefault && _folder != null)
          Row(
            children: [
              SizedBox(
                height: 24,
                width: 24,
                child: Checkbox(
                  value: _rememberAsDefault,
                  onChanged: (v) =>
                      setState(() => _rememberAsDefault = v ?? false),
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  tr("settingsRememberAsDefault"),
                  style: AppTypography.label,
                ),
              ),
            ],
          ),
        const SizedBox(height: 6),
        Row(
          children: [
            Expanded(
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: AppColors.inset,
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: AppColors.hairline),
                ),
                child: Text(
                  _folder ?? tr("notChosen"),
                  style: AppTypography.label.copyWith(
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: _folder == null ? AppColors.text3 : null,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
            const SizedBox(width: 8),
            OutlinedButton(onPressed: _pickFolder, child: Text(tr("browse"))),
          ],
        ),
      ],
    );
  }

  List<Widget> _buildDialogActions() {
    return [
      TextButton(
        onPressed: () => Navigator.pop(context, null),
        child: Text(tr("cancel")),
      ),
      FilledButton(
        onPressed: (_selected != null && _folder != null)
            ? () async {
                if (_rememberAsDefault && !_loadedDefault) {
                  await ref.read(tetherFolderProvider.notifier).set(_folder);
                }
                if (!mounted) return;
                Navigator.pop(context, CameraPickResult(_selected!, _folder!));
              }
            : null,
        child: Text(tr("startCameraTether")),
      ),
    ];
  }
}
