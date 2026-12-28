import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import '../../core/theme/app_colors.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/export_job.dart';
import '../../core/theme/app_typography.dart';
import '../../services/files/folder_access.dart';
import '../../state/providers.dart';

/// Opens the export queue.
Future<void> showExportQueue(BuildContext context) => showModalBottomSheet(
  context: context,
  backgroundColor: AppColors.raised,
  showDragHandle: true,
  builder: (_) => const ExportQueuePanel(),
);

/// Export queue in a bottom sheet, with the state and progress of each task and a cancel button.
class ExportQueuePanel extends ConsumerWidget {
  const ExportQueuePanel({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final jobs = ref.watch(exportQueueProvider);
    final notifier = ref.read(exportQueueProvider.notifier);
    final pending = jobs.where((j) => !j.isFinished).length;
    final hasFinished = jobs.any((j) => j.isFinished);

    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.6,
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _buildTitleRow(pending),
              const SizedBox(height: 8),
              _buildBody(jobs, notifier),
              const SizedBox(height: 8),
              SizedBox(width: double.infinity, child: _buildBottomActions(notifier, pending, hasFinished)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTitleRow(int pending) {
    return Row(
      children: [
        const Icon(Icons.ios_share_rounded, size: 18),
        const SizedBox(width: 8),
        Expanded(child: Text(tr('exportQueueTitle'), style: AppTypography.headline)),
        if (pending > 0)
          Text(
            tr('exportQueueRemaining', args: ['$pending']),
            style: AppTypography.label.copyWith(
              color: AppColors.text2,
            ),
          ),
      ],
    );
  }

  Widget _buildBody(List<ExportJob> jobs, dynamic notifier) {
    if (jobs.isEmpty) {
      return Expanded(
        child: Center(
          child: Text(
            tr('exportQueueEmpty'),
            style: AppTypography.label.copyWith(
              color: AppColors.text3,
            ),
          ),
        ),
      );
    }
    return Expanded(
      child: ListView.separated(
        itemCount: jobs.length,
        separatorBuilder: (_, _) =>
            const Divider(height: 1, color: AppColors.hairline),
        itemBuilder: (_, i) =>
            _JobRow(job: jobs[i], onCancel: () => notifier.cancel(jobs[i].id)),
      ),
    );
  }

  Widget _buildBottomActions(dynamic notifier, int pending, bool hasFinished) {
    // On separate lines when they do not fit into one.
    return Wrap(
      alignment: WrapAlignment.spaceBetween,
      children: [
        if (hasFinished)
          TextButton.icon(
            onPressed: notifier.clearFinished,
            icon: const Icon(Icons.clear_all, size: 16),
            label: Text(
              tr('exportQueueClearFinished'),
              style: AppTypography.label,
            ),
          )
        else
          const SizedBox.shrink(),
        if (pending > 0)
          TextButton.icon(
            onPressed: notifier.cancelAll,
            icon: const Icon(Icons.cancel_outlined, size: 16),
            label: Text(
              tr('exportQueueCancelAll'),
              style: AppTypography.label,
            ),
            style: TextButton.styleFrom(
              foregroundColor: AppColors.error,
            ),
          ),
      ],
    );
  }
}

class _JobRow extends StatelessWidget {
  final ExportJob job;
  final VoidCallback onCancel;
  const _JobRow({required this.job, required this.onCancel});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          _statusIcon(),
          const SizedBox(width: 10),
          Expanded(child: _buildJobInfo()),
          if (!job.isFinished && job.status != ExportJobStatus.cancelling)
            IconButton(
              icon: const Icon(Icons.close, size: 16),
              tooltip: tr('cancel'),
              visualDensity: VisualDensity.compact,
              onPressed: onCancel,
            ),
        ],
      ),
    );
  }

  Widget _buildJobInfo() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          job.displayName,
          style: AppTypography.label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        if (job.status == ExportJobStatus.running ||
            job.status == ExportJobStatus.cancelling)
          _buildProgressRow()
        else if (job.status == ExportJobStatus.failed && job.error != null)
          _buildErrorText()
        else if (job.status == ExportJobStatus.done)
          _buildOutputPath(),
      ],
    );
  }

  Widget _buildProgressRow() {
    final cancelling = job.status == ExportJobStatus.cancelling;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 4),
        ClipRRect(
          borderRadius: BorderRadius.circular(2),
          child: LinearProgressIndicator(
            value: cancelling ? null : job.progress,
            minHeight: 3,
            backgroundColor: AppColors.hairline,
            color: cancelling
                ? AppColors.text2
                : null,
          ),
        ),
        const SizedBox(height: 3),
        Text(
          cancelling ? tr('exportCancelling') : (job.stage ?? ''),
          style: AppTypography.caption.copyWith(
            color: cancelling
                ? AppColors.text2
                : AppColors.text3,
          ),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ],
    );
  }

  Widget _buildErrorText() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 2),
        Text(
          job.error!,
          style: AppTypography.caption.copyWith(
            color: AppColors.error,
          ),
          // Longer error messages (out of memory, unsupported compression) do not fit into one
          // line.
          maxLines: 4,
          overflow: TextOverflow.ellipsis,
        ),
      ],
    );
  }

  Widget _buildOutputPath() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 2),
        Text(
          switch (job.outputPath) {
            final path? => shownPath(path),
            null => tr('exportedToPhotos'),
          },
          style: AppTypography.caption.copyWith(
            fontFeatures: const [FontFeature.tabularFigures()],
            color: AppColors.text3,
          ),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        // Exported, but part of the picture is missing.
        if (job.selectionMissing)
          Text(tr('localComponentMissingAsset'), style: AppTypography.caption.copyWith(color: AppColors.warning)),
      ],
    );
  }

  Widget _statusIcon() {
    switch (job.status) {
      case ExportJobStatus.queued:
        return const Icon(Icons.schedule, size: 18, color: AppColors.text3);
      case ExportJobStatus.running:
        return const SizedBox(
          width: 18,
          height: 18,
          child: CircularProgressIndicator(strokeWidth: 2),
        );
      case ExportJobStatus.cancelling:
        return const SizedBox(
          width: 18,
          height: 18,
          child: CircularProgressIndicator(
            strokeWidth: 2,
            color: AppColors.text2,
          ),
        );
      case ExportJobStatus.done:
        return const Icon(
          Icons.check_circle,
          size: 18,
          color: AppColors.success,
        );
      case ExportJobStatus.failed:
        return const Icon(
          Icons.error_outline,
          size: 18,
          color: AppColors.error,
        );
      case ExportJobStatus.cancelled:
        return const Icon(Icons.block, size: 18, color: AppColors.text3);
    }
  }
}
