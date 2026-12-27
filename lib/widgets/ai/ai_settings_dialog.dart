import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_typography.dart';
import '../../services/ai/ai_providers.dart';
import '../../services/ai/ai_settings.dart';
import '../../state/providers.dart';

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

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    _autoAI = await AISettings.getAutoAI();
    await _loadPreset(await AISettings.getProvider());
  }

  /// Fills the fields with what is saved for provider [id].
  Future<void> _loadPreset(String id) async {
    final preset = AIProviderPreset.byId(id);
    final key = await AISettings.getApiKey(id);
    final model = await AISettings.getModel(id);
    final endpoint = preset.requiresEndpoint ? await AISettings.getEndpoint(id) : '';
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

  /// Save data for the currently selected preset (without changing provider).
  Future<void> _saveCurrentPreset() async {
    final preset = AIProviderPreset.byId(_presetId);
    await AISettings.setApiKey(_presetId, _keyController.text.trim());
    if (preset.requiresEndpoint) {
      await AISettings.setEndpoint(_presetId, _endpointController.text.trim());
    }
    final effectiveModel = _useCustomModel ? _customModelController.text.trim() : _modelId;
    if (effectiveModel.isNotEmpty) {
      await AISettings.setModel(_presetId, effectiveModel);
    }
  }

  /// Switch to a different provider preset.
  Future<void> _onProviderChanged(String? newId) async {
    if (newId == null || newId == _presetId) return;
    await _saveCurrentPreset();
    await _loadPreset(newId);
  }

  Future<void> _save() async {
    final auto = ref.read(aiAutoNotifierProvider.notifier);
    await AISettings.setProvider(_presetId);
    await _saveCurrentPreset();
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
    return AlertDialog(
      title: Text(tr("aiColorSettings")),
      scrollable: true,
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
