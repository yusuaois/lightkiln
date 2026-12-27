import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../core/document/document.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_typography.dart';
import '../../core/theme/neutral_slider.dart';
import '../../render/export/export_template.dart';
import '../../render/export/exporter.dart';
import '../../services/sr/sr_service.dart';
import '../../state/export/export_state.dart';
import '../../state/tools/sr_state.dart';

/// 导出对话框的返回结果
class ExportDialogResult {
  final ExportFormat format;
  final int jpegQuality;
  final String filenameTemplate;
  final bool writeExif;

  const ExportDialogResult({
    required this.format,
    required this.jpegQuality,
    required this.filenameTemplate,
    required this.writeExif,
  });
}

/// 弹出导出配置对话框，返回 null 表示取消
/// [tasks] 用于判断批量、取首图名做预览
Future<ExportDialogResult?> showExportDialog(
  BuildContext context, {
  required List<ExportTask> tasks,
  required ExportFormat initialFormat,
  required int initialQuality,
  required String initialTemplate,
  bool withWatermark = false,
}) {
  ExportFormat format = initialFormat;
  int quality = initialQuality;
  String template = initialTemplate;
  bool writeExif = true;

  var srPixels = 0;
  for (final EditDocument(:output, :chain) in tasks.map((t) => t.document).nonNulls) {
    if (output.srEnabled) srPixels += SrService.inferredPixels(chain.outputSize.width, chain.outputSize.height);
  }
  final isBatch = tasks.length > 1;
  final firstName = ExportTemplate.stripExtension(p.basename(tasks.first.path));

  return showDialog<ExportDialogResult>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setS) => AlertDialog(
        title: Text(
          isBatch
              ? '${tr('exportBatch')}  ·  ${tasks.length}'
              : tr('exportImage'),
        ),
        scrollable: true,
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(tr('format'), style: AppTypography.label),
            const SizedBox(height: 8),
            SegmentedButton<ExportFormat>(
              segments: const [
                ButtonSegment(value: ExportFormat.png, label: Text('PNG')),
                ButtonSegment(value: ExportFormat.jpeg, label: Text('JPEG')),
              ],
              selected: {format},
              onSelectionChanged: (s) => setS(() => format = s.first),
            ),
            if (format == ExportFormat.jpeg) ...[
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(child: Text(tr('quality'), style: AppTypography.label)),
                  Text('$quality', style: AppTypography.value.copyWith(color: AppColors.text)),
                ],
              ),
              SliderTheme(
                data: SliderTheme.of(ctx).copyWith(trackShape: const NeutralTrackShape(inset: 0)),
                child: Slider(
                  value: quality.toDouble(),
                  min: 50,
                  max: 100,
                  onChanged: (v) => setS(() => quality = v.round()),
                ),
              ),
            ],
            const SizedBox(height: 14),
            Text(tr('exportFilename'), style: AppTypography.label),
            const SizedBox(height: 6),
            TextFormField(
              initialValue: template,
              style: AppTypography.label.copyWith(
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
              decoration: InputDecoration(
                isDense: true,
                border: const OutlineInputBorder(),
                hintText: ExportTemplate.defaultTemplate,
                suffixText: '.${format.extension}',
              ),
              onChanged: (v) => setS(() => template = v),
            ),
            const SizedBox(height: 4),
            Text(
              tr('exportFilenamePreview', args: [
                '${ExportTemplate.apply(template: template.isEmpty ? ExportTemplate.defaultTemplate : template, originalName: firstName, seq: 1)}.${format.extension}',
              ]),
              style: AppTypography.caption.copyWith(
                fontFeatures: const [FontFeature.tabularFigures()],
                color: AppColors.text2,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            if (isBatch &&
                !ExportTemplate.hasDistinctToken(
                  template.isEmpty
                      ? ExportTemplate.defaultTemplate
                      : template,
                )) ...[
              const SizedBox(height: 4),
              Text(
                tr('exportFilenameBatchWarn'),
                style: AppTypography.caption.copyWith(
                  color: AppColors.warning,
                ),
              ),
            ],
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                '{name} {seq} {seq3} {date} {camera} {iso}',
                style: AppTypography.caption.copyWith(
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: AppColors.text3,
                ),
              ),
            ),
            const SizedBox(height: 8),
            if (srPixels > 0) _SrTime(srPixels),
            Text(
              [if (withWatermark) tr('exportWithWatermark'), tr('exportDescription')].join('\n'),
              style: AppTypography.label.copyWith(
                color: AppColors.text2,
              ),
            ),
            if (format == ExportFormat.jpeg) ...[
              const SizedBox(height: 8),
              CheckboxListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                value: writeExif,
                title: Text(
                  tr('exportWriteExif'),
                  style: AppTypography.label,
                ),
                subtitle: Text(
                  tr('exportWriteExifDesc'),
                  style: AppTypography.caption.copyWith(
                    color: AppColors.text3,
                  ),
                ),
                onChanged: (v) => setS(() => writeExif = v ?? true),
              ),
            ],
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(tr('cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(
              ctx,
              ExportDialogResult(
                format: format,
                jpegQuality: quality,
                filenameTemplate: template.isEmpty
                    ? ExportTemplate.defaultTemplate
                    : template,
                writeExif: writeExif,
              ),
            ),
            child: Text(tr('export')),
          ),
        ],
      ),
    ),
  );
}

/// 超分 [pixels] 个像素（[SrService.inferredPixels]）大约要多久。量不出来就不说
class _SrTime extends ConsumerWidget {
  const _SrTime(this.pixels);

  final int pixels;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final text = switch (ref.watch(srMeasuredPaceProvider)) {
      AsyncData(value: final pace?) => _about(Duration(microseconds: (pace * pixels).round())),
      AsyncLoading() => tr('exportSrMeasuring'),
      _ => null,
    };
    return text == null ? const SizedBox.shrink() : Text(text, style: AppTypography.label.copyWith(color: AppColors.text2));
  }

  static String _about(Duration d) => d.inMinutes < 90
      ? tr('exportSrMinutes', args: ['${d.inMinutes + 1}'])
      : tr('exportSrHours', args: [(d.inMinutes / 60).toStringAsFixed(1)]);
}
