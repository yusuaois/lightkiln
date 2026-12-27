import 'dart:async';
import 'dart:io';

import 'package:lightkiln/core/models/hsl_bands.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import '../../core/theme/app_colors.dart';

import '../../core/models/adjustment_params.dart';
import '../../core/theme/app_typography.dart';
import '../../services/ai/ai_color_service.dart';
import '../../services/debug/error_log.dart';
import '../app/text_dialog.dart';
import '../develop/sections/shared.dart';

class AISuggestionDialog extends StatefulWidget {
  final AdjustmentParams currentParams;
  final Future<String> Function() renderPreviewToFile;
  final AIColorSuggestion? initialSuggestion;

  const AISuggestionDialog({
    super.key,
    required this.currentParams,
    required this.renderPreviewToFile,
    this.initialSuggestion,
  });

  @override
  State<AISuggestionDialog> createState() => _AISuggestionDialogState();
}

class _AISuggestionDialogState extends State<AISuggestionDialog> {
  final _intentController = TextEditingController();
  bool _loading = false;
  AIColorSuggestion? _suggestion;
  String? _error;
  String? _tempPath;

  /// Completes when the dialog closes, which ends a request that is still waiting.
  final _closed = Completer<void>();

  @override
  void initState() {
    super.initState();
    if (widget.initialSuggestion != null) {
      _suggestion = widget.initialSuggestion;
    }
  }

  @override
  void dispose() {
    _intentController.dispose();
    _closed.complete();
    _cleanup();
    super.dispose();
  }

  void _cleanup() {
    final p = _tempPath;
    _tempPath = null;
    if (p != null) {
      File(p).delete().catchError((_) => File(p));
    }
  }

  Future<void> _runSuggestion() async {
    setState(() {
      _loading = true;
      _error = null;
      _suggestion = null;
    });

    try {
      final languageCode =
          EasyLocalization.of(context)?.locale.languageCode ?? 'en';
      _tempPath = await widget.renderPreviewToFile();
      final bytes = await File(_tempPath!).readAsBytes();
      if (!mounted) return;

      final result = await AIColorService.suggest(
        imageBytes: bytes,
        currentParams: widget.currentParams,
        userIntent: _intentController.text,
        languageCode: languageCode,
        abort: _closed.future,
      );

      if (mounted) setState(() => _suggestion = result);
    } catch (e, stack) {
      if (e is! AIException) debugPrint('[AI] cannot prepare the photo: ${describeError(e, stack)}');
      if (mounted) setState(() => _error = e.toString());
    } finally {
      _cleanup();
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return TextDialog(
      title: Row(
        children: [
          Icon(
            Icons.auto_awesome,
            size: 18,
            color: Theme.of(context).colorScheme.primary,
          ),
          const SizedBox(width: 8),
          Flexible(child: Text(tr("aiColorSuggestion"))),
        ],
      ),
      content: SizedBox(width: 480, child: _buildContent()),
      actions: _buildActions(),
    );
  }

  Widget _buildContent() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _buildIntentField(),
        const SizedBox(height: 14),
        if (_loading)
          _buildLoadingIndicator()
        else if (_error != null)
          _buildErrorBox()
        else if (_suggestion != null)
          _SuggestionView(suggestion: _suggestion!)
        else
          _buildDescriptionHint(),
      ],
    );
  }

  Widget _buildIntentField() {
    return TextField(
      controller: _intentController,
      enabled: !_loading,
      textInputAction: TextInputAction.done,
      decoration: InputDecoration(
        hintText: tr("aiColorSuggestionPrompt"),
        hintStyle: AppTypography.label,
        isDense: true,
        border: const OutlineInputBorder(),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 10,
          vertical: 10,
        ),
      ),
      style: AppTypography.label,
      maxLines: 2,
    );
  }

  Widget _buildLoadingIndicator() {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 24),
      child: Center(
        child: Column(
          children: [
            const SizedBox(
              width: 22,
              height: 22,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(height: 10),
            Text(tr("aiColorInProgress"), style: AppTypography.label),
          ],
        ),
      ),
    );
  }

  Widget _buildErrorBox() {
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: AppColors.error.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(4),
        border: Border.all(
          color: AppColors.error.withValues(alpha: 0.3),
        ),
      ),
      child: Text(
        _error!,
        style: AppTypography.label.copyWith(color: AppColors.error),
      ),
    );
  }

  Widget _buildDescriptionHint() {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 16),
      child: Text(
        tr("aiColorSuggestionDescription"),
        style: AppTypography.label.copyWith(color: AppColors.text2),
      ),
    );
  }

  List<Widget> _buildActions() {
    return [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: Text(tr("cancel")),
      ),
      if (_suggestion == null)
        FilledButton.icon(
          onPressed: _loading ? null : _runSuggestion,
          icon: const Icon(Icons.auto_awesome, size: 14),
          label: Text(tr("aiColorSuggestionRequest")),
        )
      else ...[
        IconButton(
          onPressed: () => setState(() {
            _suggestion = null;
            _error = null;
          }),
          icon: const Icon(Icons.refresh, size: 18),
          tooltip: tr("aiColorSuggestionRegenerate"),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, _suggestion),
          child: Text(tr("aiColorSuggestionApply")),
        ),
      ],
    ];
  }
}

class _SuggestionView extends StatelessWidget {
  final AIColorSuggestion suggestion;
  const _SuggestionView({required this.suggestion});

  /// Name of a parameter as in the editing panel.
  static String _label(String key) => tr(switch (key) {
    'highlights' => 'highlight',
    'shadows' => 'shadow',
    'whites' => 'white',
    'blacks' => 'black',
    'temperature' => 'whiteBalance',
    _ => key,
  });

  String _fmt(String key, num v) {
    switch (key) {
      case 'exposure':
        return '${v > 0 ? '+' : ''}${v.toStringAsFixed(2)} EV';
      case 'temperature':
        return '${v.toInt()} K';
      default:
        return v > 0 ? '+${v.toInt()}' : v.toInt().toString();
    }
  }

  @override
  Widget build(BuildContext context) {
    final basic = suggestion.raw.entries.where((e) => e.value != null).toList();
    final hslRows = _buildHslRows();
    final localRows = [
      for (final (i, s) in suggestion.localSuggestions.indexed)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 1.5),
          child: Text(
            s.reason.isEmpty ? tr("aiLocalAdjustmentEmpty", args: ["${i + 1}"]) : s.reason,
            style: AppTypography.label.copyWith(color: AppColors.text2),
          ),
        ),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (suggestion.mood.isNotEmpty) _buildMoodBadge(context),
        const SizedBox(height: 8),
        if (suggestion.reasoning.isNotEmpty)
          Text(
            suggestion.reasoning,
            style: AppTypography.label.copyWith(height: 1.4),
          ),
        const SizedBox(height: 12),
        if (basic.isNotEmpty) _buildBasicTable(basic),
        if (hslRows.isNotEmpty) _buildGroup(SectionTags.hsl, hslRows),
        if (localRows.isNotEmpty) _buildGroup(SectionTags.local, localRows),
        if (basic.isEmpty && hslRows.isEmpty && localRows.isEmpty)
          Text(
            tr("aiColorSuggestionNone"),
            style: AppTypography.label.copyWith(
              fontStyle: FontStyle.italic,
            ),
          ),
      ],
    );
  }

  Widget _buildMoodBadge(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.primary.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(3),
      ),
      child: Text(
        suggestion.mood,
        style: AppTypography.caption.copyWith(
          color: Theme.of(context).colorScheme.primary,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.5,
        ),
      ),
    );
  }

  Widget _buildBasicTable(List<MapEntry<String, num?>> basic) {
    return Container(
      decoration: BoxDecoration(
        color: AppColors.inset,
        borderRadius: BorderRadius.circular(4),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      child: Column(
        children: basic
            .map(
              (e) => Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(_label(e.key), style: AppTypography.label.copyWith(color: AppColors.text2)),
                    ),
                    Text(
                      _fmt(e.key, e.value!),
                      style: AppTypography.label.copyWith(
                        fontFeatures: const [FontFeature.tabularFigures()],
                        color: AppColors.text,
                      ),
                    ),
                  ],
                ),
              ),
            )
            .toList(),
      ),
    );
  }

  Widget _buildGroup(String tag, List<Widget> rows) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 8),
        Container(
          width: double.infinity,
          decoration: BoxDecoration(
            color: AppColors.inset,
            borderRadius: BorderRadius.circular(4),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                tag,
                style: AppTypography.caption.copyWith(
                  letterSpacing: 1.2,
                  color: AppColors.text3,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 4),
              ...rows,
            ],
          ),
        ),
      ],
    );
  }

  List<Widget> _buildHslRows() {
    final rows = <Widget>[];
    final hslRaw = suggestion.hslRaw;
    if (hslRaw == null) return rows;

    for (final band in _hslBandNames) {
      final m = hslRaw[band.name];
      if (m is! Map) continue;
      final parts = <String>[];
      for (final field in ['h', 's', 'l']) {
        final v = m[field];
        if (v is num) {
          parts.add('${field.toUpperCase()} ${v > 0 ? '+' : ''}${v.toInt()}');
        }
      }
      if (parts.isEmpty) continue;
      rows.add(
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 1.5),
          child: Row(
            children: [
              Expanded(child: Text(tr(band.name), style: AppTypography.label.copyWith(color: AppColors.text2))),
              Text(
                parts.join('  '),
                style: AppTypography.caption.copyWith(
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: AppColors.text,
                ),
              ),
            ],
          ),
        ),
      );
    }
    return rows;
  }
}

final _hslBandNames = HslBand.values;
