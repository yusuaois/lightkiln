import 'package:easy_localization/easy_localization.dart';

enum AIProtocol { anthropic, openai }

class AIModelOption {
  final String id;
  final String label;
  const AIModelOption(this.id, this.label);
}

class AIProviderPreset {
  final String id;

  /// Name of the provider. For a custom one, the name of the format.
  final String name;
  final AIProtocol protocol;
  final String? defaultEndpoint;
  final bool requiresEndpoint;
  final bool requiresApiKey;

  /// Models to choose from. The user can also type the name of any other.
  final List<AIModelOption> preconfiguredModels;
  final String defaultModelId;

  /// Models of earlier versions that are switched off or can't see the photo. A saved one gives
  /// way to the default, and it can't be chosen again.
  final Set<String> replacedModels;

  /// Where the provider lists its models, and the format of that request. A custom one lists them beside the address of
  /// the other requests.
  final ({String url, AIProtocol protocol})? modelList;
  final String? apiKeyHint;
  final String? apiKeyOriginTrKey;

  /// Fields of every request besides the model and the message.
  final Map<String, Object> requiredOptions;

  /// More fields, which replace [requiredOptions] of the same name. The user can choose any model, so a request that is
  /// rejected is sent again without them. The output limit includes the thinking of the model.
  final Map<String, Object> preferredOptions;

  const AIProviderPreset({
    required this.id,
    required this.name,
    required this.protocol,
    this.defaultEndpoint,
    this.requiresEndpoint = false,
    this.requiresApiKey = true,
    this.preconfiguredModels = const [],
    required this.defaultModelId,
    this.replacedModels = const {},
    this.modelList,
    this.apiKeyHint,
    this.apiKeyOriginTrKey,
    this.requiredOptions = const {},
    this.preferredOptions = const {},
  });

  String get displayName => requiresEndpoint ? tr('aiCustomProvider', args: [name]) : name;

  // ---- Presets ----

  static const _anthropic = AIProviderPreset(
    id: 'anthropic',
    name: 'Anthropic Claude',
    protocol: AIProtocol.anthropic,
    defaultEndpoint: 'https://api.anthropic.com/v1/messages',
    defaultModelId: 'claude-sonnet-5-6',
    // Still works, but it was the default in 2.10.1, which saved the default as if it had been chosen.
    replacedModels: {'claude-sonnet-4-6'},
    modelList: (url: 'https://api.anthropic.com/v1/models?limit=1000', protocol: AIProtocol.anthropic),
    apiKeyHint: 'sk-ant-api03-...',
    apiKeyOriginTrKey: 'getAnthropicKeyFromPlatform',
    requiredOptions: {'max_tokens': 16000},
    preferredOptions: {
      'output_config': {'effort': 'low'},
    },
    preconfiguredModels: [
      AIModelOption('claude-sonnet-5-6', 'Claude Sonnet 5.6'),
      AIModelOption('claude-opus-5-6', 'Claude Opus 5.6'),
      AIModelOption('claude-fable-5-2', 'Claude Fable 5.2'),
      AIModelOption('claude-haiku-5-5', 'Claude Haiku 5.5'),
    ],
  );

  static const _openai = AIProviderPreset(
    id: 'openai',
    name: 'OpenAI',
    protocol: AIProtocol.openai,
    defaultEndpoint: 'https://api.openai.com/v1/chat/completions',
    defaultModelId: 'gpt-6.2-sol',
    replacedModels: {'gpt-4o', 'gpt-4o-mini', 'gpt-4-turbo'},
    modelList: (url: 'https://api.openai.com/v1/models', protocol: AIProtocol.openai),
    apiKeyHint: 'sk-proj-... / sk-...',
    apiKeyOriginTrKey: 'getOpenaiKeyFromPlatform',
    // Models that think reject max_tokens.
    requiredOptions: {'max_completion_tokens': 16000},
    preferredOptions: {'reasoning_effort': 'low'},
    preconfiguredModels: [
      AIModelOption('gpt-6.2-sol', 'GPT-6.2 Sol'),
      AIModelOption('gpt-6.3-astra', 'GPT-6.3 Astra'),
      AIModelOption('gpt-6.1-terra', 'GPT-6.1 Terra'),
      AIModelOption('gpt-6-luna', 'GPT-6 Luna'),
    ],
  );

  static const _deepseek = AIProviderPreset(
    id: 'deepseek',
    name: 'DeepSeek',
    protocol: AIProtocol.anthropic,
    defaultEndpoint: 'https://api.deepseek.com/anthropic/v1/messages',
    defaultModelId: 'deepseek-flash',
    replacedModels: {'deepseek-v4-flash', 'deepseek-v4-pro'},
    modelList: (url: 'https://api.deepseek.com/models', protocol: AIProtocol.openai),
    apiKeyHint: 'sk-...',
    apiKeyOriginTrKey: 'getDeepseekKeyFromPlatform',
    requiredOptions: {'max_tokens': 4096},
    preferredOptions: {
      'thinking': {'type': 'disabled'},
    },
    // DeepSeek V4 Pro takes no images.
    preconfiguredModels: [AIModelOption('deepseek-flash', 'DeepSeek Flash')],
  );

  static const _openrouter = AIProviderPreset(
    id: 'openrouter',
    name: 'OpenRouter',
    protocol: AIProtocol.openai,
    defaultEndpoint: 'https://openrouter.ai/api/v1/chat/completions',
    defaultModelId: '~openai/gpt-sol-latest',
    replacedModels: {'openai/gpt-4o'},
    modelList: (
      url: 'https://openrouter.ai/api/v1/models?input_modalities=image&limit=1000',
      protocol: AIProtocol.openai,
    ),
    apiKeyHint: 'sk-or-v1-...',
    apiKeyOriginTrKey: 'getOpenRouterKeyFromPlatform',
    requiredOptions: {'max_tokens': 16000},
    preferredOptions: {
      'reasoning': {'effort': 'low'},
    },
    // Each name stands for the newest model of its family.
    preconfiguredModels: [
      AIModelOption('~openai/gpt-sol-latest', 'GPT Sol'),
      AIModelOption('~anthropic/claude-sonnet-latest', 'Claude Sonnet'),
      AIModelOption('~google/gemini-helium-latest', 'Gemini Helium'),
    ],
  );

  static const _customOpenAI = AIProviderPreset(
    id: 'custom_openai',
    name: 'OpenAI',
    protocol: AIProtocol.openai,
    requiresEndpoint: true,
    defaultModelId: '',
    apiKeyHint: 'sk-...',
    apiKeyOriginTrKey: 'aiCustomGetKeyFrom',
    // Models that think need this much. Without the field, the server decides.
    preferredOptions: {'max_tokens': 16000},
  );

  static const _customAnthropic = AIProviderPreset(
    id: 'custom_anthropic',
    name: 'Anthropic',
    protocol: AIProtocol.anthropic,
    requiresEndpoint: true,
    defaultModelId: '',
    apiKeyHint: 'sk-...',
    apiKeyOriginTrKey: 'aiCustomGetKeyFrom',
    requiredOptions: {'max_tokens': 4096},
    // Models that think need this much.
    preferredOptions: {'max_tokens': 16000},
  );

  // ============================================================
  // Registry
  // ============================================================

  static const all = <AIProviderPreset>[
    _anthropic,
    _openai,
    _deepseek,
    _openrouter,
    _customOpenAI,
    _customAnthropic,
  ];

  static AIProviderPreset byId(String id) => all.firstWhere((p) => p.id == id);

  /// Returns null if [id] is unknown, instead of throwing.
  static AIProviderPreset? safeById(String? id) {
    if (id == null) return null;
    try {
      return byId(id);
    } catch (_) {
      return null;
    }
  }
}
