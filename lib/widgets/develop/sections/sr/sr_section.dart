import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/models/adjustment_params.dart';
import '../../../../core/theme/app_colors.dart';
import '../../../../core/theme/app_typography.dart';
import '../../../../services/sr/sr_service.dart';
import '../../../../state/providers.dart';
import '../shared.dart';

/// Super-resolution section: a switch and, while it is on, the scale factor, the preview and the
/// state of the model.
class SrSection extends ConsumerStatefulWidget {
  final AdjustmentParams params;
  final ValueChanged<ParamsEdit> onChanged;

  /// Defaults to [SrService.instance].
  final SrService? service;

  const SrSection({super.key, required this.params, required this.onChanged, this.service});

  @override
  ConsumerState<SrSection> createState() => _SrSectionState();
}

class _SrSectionState extends ConsumerState<SrSection> {
  SrService get _sr => widget.service ?? SrService.instance;
  bool _loading = false, _failed = false;

  @override
  void initState() {
    super.initState();
    if (widget.params.srEnabled) _loadModel();
  }

  @override
  void didUpdateWidget(SrSection old) {
    super.didUpdateWidget(old);
    if (widget.params.srEnabled && !old.params.srEnabled) _loadModel();
  }

  /// Loads the model when super-resolution is on, whether just switched on or already on for this
  /// photo.
  Future<void> _loadModel() async {
    if (_loading || _sr.available) return;
    _loading = true;
    _failed = false;
    // Loading blocks the UI for a moment: draw "Loading" first.
    await WidgetsBinding.instance.endOfFrame;
    final ok = await _sr.ensureLoaded(retry: true);
    if (!mounted) return;
    setState(() {
      _loading = false;
      _failed = !ok;
    });
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.params;
    final previewEnabled = ref.watch(srPreviewEnabledProvider);
    _syncPreviewOffIfDisabled(p, previewEnabled);

    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SectionLabel(title: SectionTags.superResolution),
          SwitchTile.tile(
            label: tr('superResEnable'),
            value: p.srEnabled,
            onChanged: (v) => widget.onChanged((p) => p.copyWith(srEnabled: v)),
          ),
          _buildHint(),
          if (p.srEnabled) _buildEnabledContent(previewEnabled),
        ],
      ),
    );
  }

  void _syncPreviewOffIfDisabled(AdjustmentParams p, bool previewEnabled) {
    if (!p.srEnabled && previewEnabled) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) ref.read(srPreviewEnabledProvider.notifier).set(false);
      });
    }
  }

  Widget _buildHint() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Text(
        tr('superResExperimentalHint'),
        style: AppTypography.label.copyWith(color: AppColors.text3),
      ),
    );
  }

  Widget _buildEnabledContent(bool previewEnabled) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 4),
        _buildScaleDisplay(),
        SwitchTile.tile(
          label: tr('superResPreview'),
          value: previewEnabled,
          onChanged: (v) {
            ref.read(srPreviewEnabledProvider.notifier).set(v);
          },
        ),
        _buildModelStatusRow(),
      ],
    );
  }

  Widget _buildScaleDisplay() {
    final p = widget.params;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
      child: Row(
        children: [
          Expanded(
            child: Text(tr('superResScale'), style: AppTypography.label.copyWith(color: AppColors.text2)),
          ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(
              color: AppColors.raised,
              borderRadius: BorderRadius.circular(6),
            ),
            child: Text(
              '${p.srScale}x',
              style: AppTypography.label.copyWith(
                color: AppColors.text,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildModelStatusRow() {
    final (icon, color, label) = _failed
        ? (Icons.error_outline, AppColors.warning, tr('superResModelFailed'))
        : _sr.available
        ? (Icons.check_circle_outline, AppColors.success, tr('superResModelLoaded'))
        : (Icons.hourglass_top, AppColors.text2, tr('superResModelLoading'));
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 8, 0),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 32),
        child: Row(
          children: [
            Icon(icon, size: 16, color: color),
            const SizedBox(width: 8),
            Expanded(
              child: Text(label, style: AppTypography.caption.copyWith(color: AppColors.text2)),
            ),
            if (_failed)
              SectionTextAction(
                label: tr('updateRetry'),
                onPressed: () {
                  _loadModel();
                  setState(() {});
                },
              ),
          ],
        ),
      ),
    );
  }
}
