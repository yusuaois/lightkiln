import 'dart:io';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_typography.dart';
import '../../services/hdr/hdr_merge_job.dart';
import '../app/blocking_dialog.dart';

/// 跑一次 HDR 合成，期间开着进度对话框，有照片没能对齐时在里面问要不要继续。回存下来的文件，取消了回 null；失败时
/// 对话框也收起，错误照抛
Future<File?> runHdrMerge(BuildContext context, HdrMergeJob job) async {
  final close = showBlockingDialog(context, (_) => _HdrMergeDialog(job));
  try {
    return await job.run();
  } finally {
    close();
  }
}

class _HdrMergeDialog extends StatelessWidget {
  const _HdrMergeDialog(this.job);
  final HdrMergeJob job;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: job.progress,
    builder: (context, progress, _) => AlertDialog(
      backgroundColor: AppColors.elevatedBg,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!progress.asks) ...[
            LinearProgressIndicator(
              value: progress.value,
              minHeight: 4,
              borderRadius: BorderRadius.circular(2),
            ),
            const SizedBox(height: 16),
          ],
          Text(progress.text, style: AppTypography.bodyLarge),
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
