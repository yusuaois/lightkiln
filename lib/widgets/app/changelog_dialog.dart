import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_typography.dart';

/// 一个版本的更新内容。[notes] 是发布页上的说明；不给就用自带的这一版的
class ChangelogDialog extends StatelessWidget {
  const ChangelogDialog({super.key, required this.version, this.notes});
  final String version;
  final String? notes;

  static final _style = MarkdownStyleSheet(
    p: AppTypography.label.copyWith(height: 1.5),
    h2: AppTypography.headline.copyWith(fontWeight: FontWeight.bold, height: 1.8),
    listBullet: AppTypography.label,
    code: AppTypography.label.copyWith(
      fontFamily: 'monospace',
      color: AppColors.text,
      backgroundColor: AppColors.hairline,
    ),
    blockquote: AppTypography.label.copyWith(color: AppColors.text3),
    blockquoteDecoration: BoxDecoration(color: AppColors.hairline, borderRadius: BorderRadius.circular(4)),
  );

  /// 去掉没有内容的小节，和 `---` 后面的下载说明
  static Future<String> _bundled() async {
    final raw = (await rootBundle.loadString('assets/changelog/CHANGELOG.md')).trim();
    final text = raw.replaceAll(RegExp(r'^##[^\n]*\s+(?=##|\Z)', multiLine: true, dotAll: true), '');
    final end = text.indexOf('\n---');
    return end >= 0 ? text.substring(0, end) : text;
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: AppColors.raised,
      title: Text(tr('changelogTitle', args: [version]), style: AppTypography.headline),
      content: SizedBox(
        width: 360,
        child: FutureBuilder<String>(
          initialData: notes,
          future: notes == null ? _bundled() : null,
          builder: (context, snap) {
            final text = snap.data?.trim();
            if (text == null) {
              return const Padding(
                padding: EdgeInsets.symmetric(vertical: 24),
                child: Center(child: SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2))),
              );
            }
            if (text.isEmpty) {
              return Text(tr('changelogUnavailable'), style: AppTypography.label.copyWith(color: AppColors.text3));
            }
            return SingleChildScrollView(
              child: MarkdownBody(
                data: text,
                styleSheet: _style,
                onTapLink: (_, href, _) {
                  if (href != null) launchUrl(Uri.parse(href), mode: LaunchMode.externalApplication);
                },
              ),
            );
          },
        ),
      ),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('close')))],
    );
  }
}
