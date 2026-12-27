import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_typography.dart';
import '../../screens/debug_log_screen.dart';
import '../../services/debug/debug_log_service.dart';
import '../../services/debug/run_log.dart';

class DebugModeTile extends StatefulWidget {
  final BorderRadius? tileBorderRadius;
  const DebugModeTile({super.key, this.tileBorderRadius});

  @override
  State<DebugModeTile> createState() => _DebugModeTileState();
}

class _DebugModeTileState extends State<DebugModeTile> {
  final _service = DebugLogService.instance;

  @override
  Widget build(BuildContext context) {
    // The feedback page can switch it on and the log page can clear the log: rebuilds when they close.
    ModalRoute.isCurrentOf(context);
    return Column(
      children: [
        SwitchListTile(
          shape: !_service.enabled && widget.tileBorderRadius != null
              ? RoundedRectangleBorder(borderRadius: widget.tileBorderRadius!)
              : null,
          secondary: const Icon(Icons.bug_report_outlined, size: 20),
          title: Text(tr('debugMode'), style: AppTypography.title),
          subtitle: Text(
            tr('debugModeHint'),
            style: AppTypography.label.copyWith(color: AppColors.text3),
          ),
          value: _service.enabled,
          onChanged: (v) => setState(() => RunLog.enable(v)),
        ),
        if (_service.enabled)
          ListTile(
            shape: widget.tileBorderRadius != null
                ? RoundedRectangleBorder(borderRadius: widget.tileBorderRadius!)
                : null,
            leading: const Icon(Icons.article_outlined, size: 20),
            title: Text(tr('debugViewLogs'), style: AppTypography.title),
            subtitle: Text(
              tr('debugLogCount', args: ['${_service.length}']),
              style: AppTypography.label.copyWith(
                color: AppColors.text3,
              ),
            ),
            trailing: const Icon(Icons.arrow_forward_ios, size: 14),
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute<void>(builder: (_) => const DebugLogScreen()),
            ),
          ),
      ],
    );
  }
}
