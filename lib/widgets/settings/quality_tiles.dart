import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_typography.dart';
import '../../services/app/app_settings.dart';
import '../../state/providers.dart';

class QualityTiles extends ConsumerWidget {
  final BorderRadius? tileBorderRadius;
  const QualityTiles({super.key, this.tileBorderRadius});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Column(
      children: [
        _buildPreviewQualitySection(context, ref),
        _buildExportQualitySection(ref),
        _buildImageCacheSection(ref),
        _ExportConcurrencyTile(tileBorderRadius: tileBorderRadius),
      ],
    );
  }

  Widget _buildPreviewQualitySection(BuildContext context, WidgetRef ref) {
    final pq = ref.watch(previewQualityProvider);
    return Column(
      children: [
        ListTile(
          leading: const Icon(Icons.speed, size: 20),
          title: Text(tr("settingsPreviewQuality"), style: AppTypography.title),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: SegmentedButton<PreviewQuality>(
            segments: [
              ButtonSegment(
                value: PreviewQuality.low,
                label: Text(tr("qualityLow"), style: AppTypography.label),
              ),
              ButtonSegment(
                value: PreviewQuality.medium,
                label: Text(
                  tr("qualityMedium"),
                  style: AppTypography.label,
                ),
              ),
              ButtonSegment(
                value: PreviewQuality.high,
                label: Text(tr("qualityHigh"), style: AppTypography.label),
              ),
            ],
            showSelectedIcon: false,
            selected: {pq},
            onSelectionChanged: (s) =>
                ref.read(previewQualityProvider.notifier).set(s.first),
          ),
        ),
      ],
    );
  }

  Widget _buildExportQualitySection(WidgetRef ref) {
    final eq = ref.watch(exportQualityProvider);
    return Column(
      children: [
        ListTile(
          leading: const Icon(Icons.high_quality_outlined, size: 20),
          title: Text(
            tr("settingsExportQuality"),
            style: AppTypography.title,
          ),
          subtitle: Text(
            tr("settingsExportQualityHint"),
            style: AppTypography.label.copyWith(color: AppColors.text3),
          ),
          trailing: _Value(eq),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Slider(
            value: eq.toDouble(),
            min: 50,
            max: 100,
            divisions: 50,
            onChanged: (v) =>
                ref.read(exportQualityProvider.notifier).set(v.round()),
          ),
        ),
      ],
    );
  }

  Widget _buildImageCacheSection(WidgetRef ref) {
    return Column(
      children: [
        ListTile(
          leading: const Icon(Icons.cached, size: 20),
          title: Text(
            tr('imageCacheCapacity'),
            style: AppTypography.title,
          ),
          subtitle: Text(
            tr('imageCacheCapacityHint'),
            style: AppTypography.label.copyWith(color: AppColors.text3),
          ),
          trailing: _Value(ref.watch(imageCacheCapacityProvider)),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Slider(
            value: ref.watch(imageCacheCapacityProvider).toDouble(),
            min: 0,
            max: 20,
            divisions: 20,
            onChanged: (v) =>
                ref.read(imageCacheCapacityProvider.notifier).set(v.round()),
          ),
        ),
      ],
    );
  }
}

/// Number on the right of a slider row.
class _Value extends StatelessWidget {
  const _Value(this.value);
  final int value;

  @override
  Widget build(BuildContext context) => Text('$value', style: AppTypography.value.copyWith(color: AppColors.text2));
}

class _ExportConcurrencyTile extends StatefulWidget {
  final BorderRadius? tileBorderRadius;
  const _ExportConcurrencyTile({this.tileBorderRadius});

  @override
  State<_ExportConcurrencyTile> createState() => _ExportConcurrencyTileState();
}

class _ExportConcurrencyTileState extends State<_ExportConcurrencyTile> {
  int _concurrency = 1;

  @override
  void initState() {
    super.initState();
    AppSettings.getExportConcurrency().then((v) {
      if (mounted) setState(() => _concurrency = v);
    });
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        ListTile(
          shape: widget.tileBorderRadius != null
              ? RoundedRectangleBorder(borderRadius: widget.tileBorderRadius!)
              : null,
          leading: const Icon(Icons.queue_outlined, size: 20),
          title: Text(
            tr('settingsExportConcurrency'),
            style: AppTypography.title,
          ),
          subtitle: Text(
            tr('settingsExportConcurrencyHint'),
            style: AppTypography.label.copyWith(color: AppColors.text3),
          ),
          trailing: _Value(_concurrency),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Slider(
            value: _concurrency.toDouble(),
            min: 1,
            max: 4,
            divisions: 3,
            onChanged: (v) {
              final val = v.round();
              setState(() => _concurrency = val);
              AppSettings.setExportConcurrency(val);
            },
          ),
        ),
      ],
    );
  }
}
