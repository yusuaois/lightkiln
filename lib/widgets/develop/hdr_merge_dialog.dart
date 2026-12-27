import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_spacing.dart';
import '../../services/hdr/hdr_merge_job.dart';
import '../app/blocking_dialog.dart';

/// Runs a merge with a progress dialog, which also asks whether to continue, for example with
/// photos that could not be aligned.
///
/// Returns the result of [MergeJob.run], null when cancelled. On failure the dialog closes and the
/// error is rethrown.
Future<T?> runHdrMerge<T>(BuildContext context, MergeJob<T> job) async {
  final close = showBlockingDialog(context, (_) => _HdrMergeDialog(job));
  try {
    return await job.run();
  } finally {
    close();
  }
}

class _HdrMergeDialog extends StatelessWidget {
  const _HdrMergeDialog(this.job);
  final MergeJob<Object?> job;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: job.progress,
    builder: (context, progress, _) => AlertDialog(
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (!progress.asks) ...[
            LinearProgressIndicator(
              value: progress.value,
              minHeight: 4,
              color: AppColors.instrumentFill,
              backgroundColor: AppColors.hairline,
              borderRadius: BorderRadius.circular(AppRadii.small),
            ),
            const SizedBox(height: AppSpacing.lg),
          ],
          Text(progress.text),
        ],
      ),
      actions: [
        TextButton(
          // Do not wait for the job to stop: decoding a standard image cannot be interrupted.
          onPressed: progress.cancellable
              ? () {
                  if (job.cancel()) Navigator.pop(context);
                }
              : null,
          child: Text(tr('cancel')),
        ),
        if (progress.asks) FilledButton(onPressed: job.goOn, child: Text(tr('hdrMergeAnyway'))),
      ],
    ),
  );
}
