import 'dart:async';
import 'dart:math';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:url_launcher/url_launcher.dart';

import '../core/theme/app_colors.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/app_typography.dart';
import '../services/app/system_info.dart';
import '../services/debug/debug_log_service.dart';
import '../services/debug/run_log.dart';
import '../services/feedback/feedback_log.dart';
import '../services/feedback/feedback_report.dart';
import '../state/providers.dart';
import '../state/stored_setting.dart';
import '../widgets/app/page_bar.dart';
import '../widgets/app/text_dialog.dart';

/// Reports a problem: write a description, save a log, open a prefilled GitHub page.
///
/// The app uploads nothing itself. The text of both fields together is exactly what will be sent.
class FeedbackScreen extends ConsumerStatefulWidget {
  const FeedbackScreen({super.key});

  @override
  ConsumerState<FeedbackScreen> createState() => _FeedbackScreenState();
}

class _FeedbackScreenState extends ConsumerState<FeedbackScreen> {
  late final StoredSetting<String> _draft;
  late final TextEditingController _what;
  final _whatFocus = FocusNode();
  final _info = TextEditingController();
  late final AppLifecycleListener _lifecycle;
  Timer? _saving;
  String _written = '';

  /// Log at the time this page was opened, so that the shown and the saved one are the same.
  final Future<String> _log = collectFeedbackLog()..ignore();
  final _loggingWasOff = !DebugLogService.instance.enabled;

  bool _attachLog = true;
  bool _whatMissing = false;
  bool _browserFailed = false;
  bool _savingLog = false;
  _Result? _saved;

  @override
  void initState() {
    super.initState();
    _draft = ref.read(feedbackDraftProvider.notifier);
    _what = TextEditingController(text: _written = ref.read(feedbackDraftProvider))..addListener(_onWhatChanged);
    _lifecycle = AppLifecycleListener(onHide: _saveDraft);
    _fillInfo();
  }

  @override
  void dispose() {
    // Providers must not be modified here.
    if (_saving?.isActive ?? false) {
      final (draft, text) = (_draft, _what.text);
      scheduleMicrotask(() => draft.set(text));
    }
    _saving?.cancel();
    _lifecycle.dispose();
    _what.dispose();
    _whatFocus.dispose();
    _info.dispose();
    super.dispose();
  }

  void _onWhatChanged() {
    // Only the cursor moved.
    if (_what.text == _written) return;
    _written = _what.text;
    _saving?.cancel();
    _saving = Timer(const Duration(milliseconds: 500), _saveDraft);
    setState(() => _whatMissing = false);
  }

  void _saveDraft() {
    _saving?.cancel();
    if (_what.text != ref.read(feedbackDraftProvider)) _draft.set(_what.text);
  }

  void _clear() {
    final before = _what.text;
    _what.clear();
    _saveDraft();
    // The message outlives this page. After the page is closed, undo writes to the stored draft.
    _say(tr('feedbackCleared'), undo: () => mounted ? _what.text = before : unawaited(_draft.set(before)));
  }

  Future<void> _fillInfo() async {
    final photo = ref.read(imageNotifierProvider).value;
    final system = await SystemInfo.collect();
    if (!mounted || _info.text.isNotEmpty) return;
    _info.text = [
      'Lightkiln ${system.app}',
      system.os,
      ?system.model,
      ?system.gpu,
      if (system.memory case final memory?) tr('feedbackMemory', args: [memory]),
      if (photo != null) tr('feedbackPhoto', args: [_describe(photo)]),
    ].join('\n');
  }

  /// `ARW · 6000 × 4000 · Sony ILCE-7M4`, without the file name.
  static String _describe(DecodedImageState photo) {
    final make = photo.metadata?.cameraMake.trim() ?? '';
    final model = photo.metadata?.cameraModel.trim() ?? '';
    final (width, height) = photo.shrunkFrom ?? (photo.width, photo.height);
    return [
      p.extension(photo.path).replaceFirst('.', '').toUpperCase(),
      '$width × $height',
      // Some model names already contain the maker.
      [if (!model.toLowerCase().contains(make.split(' ').first.toLowerCase())) make, model].join(' ').trim(),
    ].where((e) => e.isNotEmpty).join(' · ');
  }

  FeedbackReport get _report => FeedbackReport(what: _what.text, info: _info.text);

  Future<void> _viewLog() async {
    String text;
    try {
      text = _report.logFile(await _log);
    } catch (e) {
      text = '$e';
    }
    if (!mounted) return;
    await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => FeedbackLogScreen(text: text)));
  }

  Future<void> _saveLog() async {
    if (_savingLog) return;
    _savingLog = true;
    try {
      final path = await saveFeedbackLog(_report.logFile(await _log));
      if (!mounted || path == null) return;
      // On phones the user picked the place, and the path means nothing.
      setState(() => _saved = _Result(tr('feedbackLogSaved', args: [_touch ? p.basename(path) : path])));
    } catch (e) {
      debugPrint('[Feedback] Failed to save the log: $e');
      if (mounted) setState(() => _saved = _Result(tr('feedbackLogNotSaved', args: ['$e']), failed: true));
    } finally {
      _savingLog = false;
    }
  }

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: _report.text));
    _say(tr('feedbackCopied'));
  }

  Future<void> _openGitHub() async {
    if (_what.text.trim().isEmpty) {
      setState(() => _whatMissing = true);
      _whatFocus.requestFocus();
      return;
    }
    _saveDraft();
    final issue = _report.issue(pasteHint: tr('feedbackPasteHere'), platform: defaultTargetPlatform);
    await Clipboard.setData(ClipboardData(text: _report.text));
    var opened = false;
    try {
      opened = await launchUrl(issue.uri, mode: LaunchMode.externalApplication);
    } catch (e) {
      debugPrint('[Feedback] Cannot open the browser: $e');
    }
    if (!mounted) return;
    setState(() => _browserFailed = !opened);
    if (opened) _say(tr(issue.complete ? 'feedbackOpened' : 'feedbackOpenedTooLong'));
  }

  void _say(String message, {VoidCallback? undo}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          action: undo == null
              ? null
              : SnackBarAction(label: tr('feedbackUndo'), onPressed: undo),
          persist: false,
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.surround,
      appBar: keyboardLeavesLittle(context) ? null : PageBar(title: tr('feedback')),
      // In wide windows at most 720 wide and centered, like the settings.
      body: LayoutBuilder(
        builder: (context, c) {
          final side = c.maxWidth > 744 ? (c.maxWidth - 720) / 2 : 12.0;
          return ListView(
            padding: EdgeInsets.fromLTRB(side, 12, side, 12 + MediaQuery.paddingOf(context).bottom),
            children: [
              _buildWhat(),
              const SizedBox(height: 12),
              _buildInfo(),
              const SizedBox(height: 12),
              _buildLog(),
              const SizedBox(height: 12),
              _buildSteps(),
            ],
          );
        },
      ),
    );
  }

  Widget _buildWhat() {
    return _Card(
      title: tr('feedbackWhat'),
      action: _what.text.isEmpty ? null : TextButton(onPressed: _clear, child: Text(tr('debugClear'))),
      children: [
        _Field(
          key: const ValueKey('feedbackWhat'),
          controller: _what,
          focusNode: _whatFocus,
          hint: tr('feedbackWhatHint'),
          error: _whatMissing ? tr('feedbackWhatMissing') : null,
          minLines: 4,
        ),
      ],
    );
  }

  Widget _buildInfo() {
    return _Card(
      title: tr('feedbackInfo'),
      children: [_Field(key: const ValueKey('feedbackInfo'), controller: _info, minLines: 2)],
    );
  }

  Widget _buildLog() {
    return _Card(
      title: tr('feedbackLog'),
      children: [
        SwitchListTile(
          secondary: const Icon(Icons.attach_file_outlined, size: 20),
          title: Text(tr('feedbackLogAttach'), style: AppTypography.title),
          value: _attachLog,
          onChanged: (v) => setState(() => _attachLog = v),
        ),
        if (_attachLog) ...[
          ListTile(
            leading: const Icon(Icons.article_outlined, size: 20),
            title: Text(tr('feedbackLogView'), style: AppTypography.title),
            trailing: const Icon(Icons.arrow_forward_ios, size: 14),
            onTap: _viewLog,
          ),
          if (_loggingWasOff)
            SwitchListTile(
              secondary: const Icon(Icons.bug_report_outlined, size: 20),
              title: Text(tr('debugMode'), style: AppTypography.title),
              subtitle: Text(tr('feedbackDebugModeHint'), style: AppTypography.label.copyWith(color: AppColors.text3)),
              value: DebugLogService.instance.enabled,
              onChanged: (v) => setState(() => RunLog.enable(v)),
            ),
        ],
      ],
    );
  }

  static bool get _touch => switch (defaultTargetPlatform) {
    TargetPlatform.android || TargetPlatform.iOS || TargetPlatform.fuchsia => true,
    _ => false,
  };

  Widget _buildSteps() {
    final steps = [
      if (_attachLog)
        (int number) => _Step(
          number: number,
          title: tr('feedbackStepLog'),
          button: OutlinedButton(onPressed: _saveLog, child: Text(tr('save'))),
          result: _saved,
        ),
      (int number) => _Step(
        number: number,
        title: tr('feedbackStepOpen'),
        note: tr('feedbackStepOpenNote'),
        button: FilledButton(onPressed: _openGitHub, child: Text(tr('feedbackOpen'))),
        result: _browserFailed
            ? _Result(tr('feedbackNoBrowser', args: [FeedbackReport.issuesDisplay]), failed: true)
            : null,
      ),
      (int number) => _Step(
        number: number,
        title: tr('feedbackStepSend'),
        note: tr(switch ((_touch, _attachLog)) {
          (true, true) => 'feedbackAttachTouchLog',
          (true, false) => 'feedbackAttachTouch',
          (false, true) => 'feedbackAttachLog',
          (false, false) => 'feedbackAttach',
        }),
      ),
    ];
    return _Card(
      title: tr('feedbackSend'),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(AppSpacing.inset, 0, AppSpacing.inset, AppSpacing.xs),
          child: Text(tr('feedbackPublic'), style: AppTypography.label.copyWith(color: AppColors.text3)),
        ),
        for (final (i, step) in steps.indexed) step(i + 1),
        Padding(
          // Lines the button label up with the text above.
          padding: const EdgeInsets.fromLTRB(AppSpacing.xs, 0, AppSpacing.xs, AppSpacing.sm),
          child: TextButton(onPressed: _copy, child: Text(tr('feedbackCopy'))),
        ),
      ],
    );
  }
}

class _Card extends StatelessWidget {
  final String title;
  final Widget? action;
  final List<Widget> children;
  const _Card({required this.title, this.action, required this.children});

  @override
  Widget build(BuildContext context) {
    final scaler = MediaQuery.textScalerOf(context);
    return Material(
      color: AppColors.surface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(AppRadii.card)),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: EdgeInsets.fromLTRB(
                  AppSpacing.inset,
                  AppSpacing.sectionTop,
                  AppSpacing.inset + (action == null ? 0 : scaler.scale(48)),
                  AppSpacing.sectionBottom,
                ),
                child: Text(title, style: AppTypography.title.copyWith(color: AppColors.text)),
              ),
              ...children,
            ],
          ),
          // Aligned with the first line of the title. The button is taller, so it is stacked on
          // top: nothing below moves when it appears.
          if (action != null)
            Positioned(
              top: 0,
              right: AppSpacing.xs,
              height: AppSpacing.sectionTop * 2 + scaler.scale(20),
              child: Center(child: action),
            ),
        ],
      ),
    );
  }
}

class _Field extends StatelessWidget {
  final TextEditingController controller;
  final FocusNode? focusNode;
  final String? hint;
  final String? error;
  final int minLines;
  const _Field({super.key, required this.controller, this.focusNode, this.hint, this.error, required this.minLines});

  @override
  Widget build(BuildContext context) {
    final border = OutlineInputBorder(
      borderRadius: BorderRadius.circular(AppRadii.control),
      borderSide: const BorderSide(color: AppColors.outline),
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(AppSpacing.inset, AppSpacing.xs, AppSpacing.inset, AppSpacing.inset),
      child: TextField(
        controller: controller,
        focusNode: focusNode,
        minLines: minLines,
        maxLines: null,
        keyboardType: TextInputType.multiline,
        style: AppTypography.body,
        decoration: InputDecoration(
          hintText: hint,
          hintStyle: AppTypography.body.copyWith(color: AppColors.text3),
          hintMaxLines: 4,
          errorText: error,
          filled: true,
          fillColor: AppColors.inset,
          border: border,
          enabledBorder: border,
          contentPadding: const EdgeInsets.all(AppSpacing.md),
        ),
      ),
    );
  }
}

/// A numbered step with its button on the right, or below in narrow windows.
class _Step extends StatelessWidget {
  final int number;
  final String title;
  final String? note;
  final Widget? button;
  final Widget? result;
  const _Step({required this.number, required this.title, this.note, this.button, this.result});

  @override
  Widget build(BuildContext context) {
    final scale = MediaQuery.textScalerOf(context).scale(1);
    final indent = 24.0 * max(1.0, scale);
    final text = Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: indent,
          child: Text('$number', style: AppTypography.title.copyWith(color: AppColors.text3)),
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: AppTypography.title),
              if (note != null) ...[
                const SizedBox(height: 2),
                Text(note!, style: AppTypography.label.copyWith(color: AppColors.text3)),
              ],
              if (result != null) ...[const SizedBox(height: AppSpacing.xs), result!],
            ],
          ),
        ),
      ],
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.inset, vertical: AppSpacing.sm),
      child: LayoutBuilder(
        builder: (context, c) => c.maxWidth >= 280.0 * scale
            ? Row(
                children: [
                  Expanded(child: text),
                  if (button != null) ...[const SizedBox(width: AppSpacing.md), button!],
                ],
              )
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  text,
                  if (button != null)
                    Padding(
                      padding: EdgeInsets.only(left: indent, top: AppSpacing.xs),
                      child: button,
                    ),
                ],
              ),
      ),
    );
  }
}

/// Result of a finished step. It stays and can be selected and copied.
class _Result extends StatelessWidget {
  final String text;
  final bool failed;
  const _Result(this.text, {this.failed = false});

  @override
  Widget build(BuildContext context) =>
      SelectableText(text, style: AppTypography.label.copyWith(color: failed ? AppColors.error : AppColors.text2));
}

/// The text of the log file, read-only.
class FeedbackLogScreen extends StatelessWidget {
  final String text;
  const FeedbackLogScreen({super.key, required this.text});

  @override
  Widget build(BuildContext context) {
    final lines = text.split('\n');
    return Scaffold(
      backgroundColor: AppColors.surround,
      appBar: PageBar(title: tr('feedbackLog')),
      body: SelectionArea(
        child: ListView.builder(
          padding: EdgeInsets.fromLTRB(16, 12, 16, 12 + MediaQuery.paddingOf(context).bottom),
          itemCount: lines.length,
          itemBuilder: (_, i) =>
              Text(lines[i], style: AppTypography.label.copyWith(height: 1.5, color: AppColors.text2)),
        ),
      ),
    );
  }
}
