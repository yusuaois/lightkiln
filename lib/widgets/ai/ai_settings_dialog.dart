import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_typography.dart';
import '../../services/ai/ai_providers.dart';
import '../../services/ai/ai_settings.dart';
import '../../state/providers.dart';
import '../app/text_dialog.dart';

class AISettingsDialog extends ConsumerStatefulWidget {
  const AISettingsDialog({super.key});
  @override
  ConsumerState<AISettingsDialog> createState() => _AISettingsDialogState();
}

class _AISettingsDialogState extends ConsumerState<AISettingsDialog> {
  final _keyController = TextEditingController();
  final _endpointController = TextEditingController();
  final _customModelController = TextEditingController();
  bool _obscure = true;
  String _presetId = AIProviderPreset.all.first.id;
  String _modelId = '';
  bool _useCustomModel = false;
  bool _autoAI = false;
  bool _loaded = false;

  /// What the fields held for each provider that was shown. Only "Save" writes it.
  final _typed = <String, ({String key, String endpoint, String model})>{};

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    _autoAI = await AISettings.getAutoAI();
    await _loadPreset(await AISettings.getProvider());
  }

  /// Fills the fields with what they held for provider [id] before, or else with what is saved.
  Future<void> _loadPreset(String id) async {
    final preset = AIProviderPreset.byId(id);
    final typed = _typed[id];
    final key = typed?.key ?? await AISettings.getApiKey(id);
    final model = typed?.model ?? await AISettings.getModel(id);
    final endpoint = typed?.endpoint ?? (preset.requiresEndpoint ? await AISettings.getEndpoint(id) : '');
    if (!mounted) return;
    setState(() {
      _presetId = id;
      _modelId = model;
      _useCustomModel = !preset.preconfiguredModels.any((m) => m.id == model);
      _customModelController.text = model;
      _endpointController.text = endpoint;
      _keyController.text = key ?? '';
      _loaded = true;
    });
  }

  /// Remembers what the fields hold for the provider that is shown.
  void _keepTyped() => _typed[_presetId] = (
    key: _keyController.text.trim(),
    endpoint: _endpointController.text.trim(),
    model: _useCustomModel ? _customModelController.text.trim() : _modelId,
  );

  /// Switch to a different provider preset.
  Future<void> _onProviderChanged(String? newId) async {
    if (newId == null || newId == _presetId) return;
    _keepTyped();
    await _loadPreset(newId);
  }

  Future<void> _save() async {
    final auto = ref.read(aiAutoNotifierProvider.notifier);
    _keepTyped();
    await AISettings.setProvider(_presetId);
    for (final MapEntry(key: id, value: typed) in _typed.entries) {
      await AISettings.setApiKey(id, typed.key);
      if (AIProviderPreset.byId(id).requiresEndpoint) await AISettings.setEndpoint(id, typed.endpoint);
      if (typed.model.isNotEmpty) await AISettings.setModel(id, typed.model);
    }
    await auto.setEnabled(_autoAI);
    if (mounted) Navigator.pop(context, true);
  }

  @override
  void dispose() {
    _keyController.dispose();
    _endpointController.dispose();
    _customModelController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_loaded) {
      return const AlertDialog(
        content: SizedBox(
          height: 60,
          child: Center(child: CircularProgressIndicator()),
        ),
      );
    }

    final preset = AIProviderPreset.byId(_presetId);
    return TextDialog(
      title: Text(tr("aiColorSettings")),
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _buildProviderDropdown(),
            if (preset.requiresEndpoint) _buildEndpointField(preset),
            _buildModelSection(preset),
            if (preset.requiresApiKey) ...[
              const SizedBox(height: 14),
              _buildApiKeyField(preset),
            ],
            const Divider(height: 28),
            _buildAutoAiToggle(),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: Text(tr("cancel")),
        ),
        FilledButton(onPressed: _save, child: Text(tr("save"))),
      ],
    );
  }

  Widget _buildProviderDropdown() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          tr("aiProvider"),
          style: AppTypography.label.copyWith(fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 6),
        DropdownButtonFormField<String>(
          isExpanded: true,
          initialValue: _presetId,
          isDense: true,
          decoration: const InputDecoration(
            border: OutlineInputBorder(),
            contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 10),
          ),
          items: AIProviderPreset.all
              .map(
                (p) => DropdownMenuItem(
                  value: p.id,
                  child: Text(p.displayName, style: AppTypography.label, overflow: TextOverflow.ellipsis),
                ),
              )
              .toList(),
          onChanged: _onProviderChanged,
        ),
        const SizedBox(height: 14),
      ],
    );
  }

  Widget _buildEndpointField(AIProviderPreset preset) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          tr("aiCustomEndpoint"),
          style: AppTypography.label.copyWith(fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 6),
        TextField(
          controller: _endpointController,
          keyboardType: TextInputType.url,
          textInputAction: TextInputAction.next,
          decoration: InputDecoration(
            hintText: 'https://api.example.com/v1/${preset.protocol == AIProtocol.anthropic ? 'messages' : 'chat/completions'}',
            isDense: true,
            border: const OutlineInputBorder(),
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 10,
              vertical: 10,
            ),
          ),
          style: AppTypography.label.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
        ),
        const SizedBox(height: 14),
      ],
    );
  }

  Widget _buildApiKeyField(AIProviderPreset preset) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          tr("apiKey"),
          style: AppTypography.label.copyWith(fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 6),
        TextField(
          controller: _keyController,
          obscureText: _obscure,
          textInputAction: TextInputAction.done,
          decoration: InputDecoration(
            hintText: preset.apiKeyHint ?? 'sk-...',
            isDense: true,
            border: const OutlineInputBorder(),
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 10,
              vertical: 10,
            ),
            suffixIcon: IconButton(
              icon: Icon(
                _obscure ? Icons.visibility : Icons.visibility_off,
                size: 16,
              ),
              onPressed: () => setState(() => _obscure = !_obscure),
            ),
          ),
          style: AppTypography.label.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
        ),
        const SizedBox(height: 4),
        if (preset.apiKeyOriginTrKey != null)
          Text(
            tr(preset.apiKeyOriginTrKey!),
            style: AppTypography.caption.copyWith(
              color: AppColors.text3,
            ),
          ),
      ],
    );
  }

  Widget _buildAutoAiToggle() {
    return InkWell(
      onTap: () => setState(() => _autoAI = !_autoAI),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          children: [
            Checkbox(
              value: _autoAI,
              onChanged: (v) => setState(() => _autoAI = v ?? false),
              visualDensity: VisualDensity.compact,
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    tr("aiColorSuggestionTetherAuto"),
                    style: AppTypography.label.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    tr("aiColorSuggestionTetherAutoDescription"),
                    style: AppTypography.caption.copyWith(
                      color: AppColors.text2,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ── Model section (extracted from build for readability) ──

  Widget _buildModelSection(AIProviderPreset preset) {
    final models = preset.preconfiguredModels;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (models.isNotEmpty) ...[
          Text(
            tr("model"),
            style: AppTypography.label.copyWith(fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 6),
          DropdownButtonFormField<String>(
            isExpanded: true,
            initialValue: _useCustomModel ? '__custom__' : _modelId,
            isDense: true,
            decoration: const InputDecoration(
              border: OutlineInputBorder(),
              contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 10),
            ),
            items: [
              for (final (id, label) in [
                for (final m in models) (m.id, m.label),
                ('__custom__', tr("aiCustomModelOption")),
              ])
                DropdownMenuItem(
                  value: id,
                  child: Text(label, style: AppTypography.label, overflow: TextOverflow.ellipsis),
                ),
            ],
            onChanged: (v) => setState(() {
              _useCustomModel = v == '__custom__';
              if (_useCustomModel) {
                _customModelController.text = _modelId;
              } else {
                _modelId = v!;
              }
            }),
          ),
        ],
        if (_useCustomModel) ...[
          if (models.isNotEmpty) const SizedBox(height: 10),
          Text(
            tr("aiCustomModel"),
            style: AppTypography.label.copyWith(fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 6),
          TextField(
            controller: _customModelController,
            textInputAction: TextInputAction.next,
            decoration: InputDecoration(
              hintText: tr("aiCustomModelHint"),
              isDense: true,
              border: const OutlineInputBorder(),
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 10,
                vertical: 10,
              ),
            ),
            style: AppTypography.label.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
          ),
        ],
      ],
    );
  }
}
