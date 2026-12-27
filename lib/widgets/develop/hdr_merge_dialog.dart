import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_spacing.dart';
import '../../services/hdr/hdr_merge_job.dart';
import '../app/blocking_dialog.dart';

/// 跑一次合成，期间开着进度对话框，要问的（有照片没能对齐之类）在里面问要不要继续。回 [MergeJob.run] 的结果，取消了
/// 回 null；失败时对话框也收起，错误照抛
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
          // 不等它停下来：正在解的标准图停不了，要解完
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
