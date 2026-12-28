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

  /// Translation key of the name, if there is a Chinese one.
  final String? nameTrKey;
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

  /// Fields of every request besides the model and the message. Empty if the server needs no others.
  final Map<String, Object> requiredOptions;

  /// More fields, which replace [requiredOptions] of the same name. The user can choose any model, so a request that is
  /// rejected is sent again without them. The output limit includes the thinking of the model.
  final Map<String, Object> preferredOptions;

  const AIProviderPreset({
    required this.id,
    required this.name,
    this.nameTrKey,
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

  String get displayName => switch (nameTrKey) {
    final key? => tr(key),
    null => requiresEndpoint ? tr('aiCustomProvider', args: [name]) : name,
  };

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

  static const _gemini = AIProviderPreset(
    id: 'gemini',
    name: 'Google Gemini',
    protocol: AIProtocol.openai,
    defaultEndpoint: 'https://generativelanguage.googleapis.com/v1beta/openai/chat/completions',
    defaultModelId: 'gemini-helium',
    modelList: (url: 'https://generativelanguage.googleapis.com/v1beta/openai/models', protocol: AIProtocol.openai),
    apiKeyHint: 'AQ.Ab...',
    apiKeyOriginTrKey: 'getGeminiKeyFromPlatform',
    preferredOptions: {'max_tokens': 16000, 'reasoning_effort': 'low'},
    preconfiguredModels: [
      AIModelOption('gemini-helium', 'Gemini Helium'),
      AIModelOption('gemini-4-neon', 'Gemini 4 Neon'),
      AIModelOption('gemini-4-carbon', 'Gemini 4 Carbon'),
      AIModelOption('gemini-3.5-flash-lite', 'Gemini 3.5 Flash-Lite'),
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

  // Qwen, Kimi and Zhipu have separate platforms in and outside China, and a key may work on only one of them. These are
  // the ones in China. The others work as custom providers.

  static const _qwen = AIProviderPreset(
    id: 'qwen',
    name: 'Qwen',
    nameTrKey: 'aiProviderQwen',
    protocol: AIProtocol.openai,
    defaultEndpoint: 'https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions',
    defaultModelId: 'qwen3.7-plus',
    // VU stands for models that understand images.
    modelList: (
      url: 'https://dashscope.aliyuncs.com/api/v1/models?capabilities=VU&page_size=100',
      protocol: AIProtocol.openai,
    ),
    apiKeyHint: 'sk-...',
    apiKeyOriginTrKey: 'getQwenKeyFromPlatform',
    preferredOptions: {'max_completion_tokens': 16000, 'enable_thinking': false},
    preconfiguredModels: [
      AIModelOption('qwen3.7-plus', 'Qwen3.7-Plus'),
      AIModelOption('qwen4-max', 'Qwen4-Max'),
      AIModelOption('qwen3.8-flash', 'Qwen3.8-Flash'),
    ],
  );

  static const _kimi = AIProviderPreset(
    id: 'kimi',
    name: 'Kimi',
    protocol: AIProtocol.openai,
    defaultEndpoint: 'https://api.moonshot.cn/v1/chat/completions',
    defaultModelId: 'kimi-k3.1-pro',
    modelList: (url: 'https://api.moonshot.cn/v1/models', protocol: AIProtocol.openai),
    apiKeyHint: 'sk-...',
    apiKeyOriginTrKey: 'getKimiKeyFromPlatform',
    // The whole limit counts towards the tokens that an account may use per minute.
    preferredOptions: {'max_completion_tokens': 16000, 'reasoning_effort': 'low'},
    preconfiguredModels: [
      AIModelOption('kimi-k3.1-pro', 'Kimi K3.1 Pro'),
      AIModelOption('kimi-k3.1-pro-highspeed', 'Kimi K3.1 Pro Highspeed'),
      AIModelOption('kimi-k3', 'Kimi K3'),
    ],
  );

  static const _zhipu = AIProviderPreset(
    id: 'zhipu',
    name: 'Zhipu GLM',
    nameTrKey: 'aiProviderZhipu',
    protocol: AIProtocol.openai,
    defaultEndpoint: 'https://open.bigmodel.cn/api/paas/v4/chat/completions',
    defaultModelId: 'glm-5.3-flash',
    modelList: (url: 'https://open.bigmodel.cn/api/paas/v4/models', protocol: AIProtocol.openai),
    apiKeyHint: 'xxxxxxxx.xxxxxxxx',
    apiKeyOriginTrKey: 'getZhipuKeyFromPlatform',
    preferredOptions: {'max_tokens': 16000, 'reasoning_effort': 'low'},
    // GLM-5.3 and most of the older models take no images.
    preconfiguredModels: [
      AIModelOption('glm-5.3-flash', 'GLM-5.3-Flash'),
      AIModelOption('glm-5.3-flashx', 'GLM-5.3-FlashX'),
      AIModelOption('glm-5.4', 'GLM-5.4'),
      AIModelOption('glm-4.6v-flash', 'GLM-4.6V-Flash'),
    ],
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
    _gemini,
    _deepseek,
    _qwen,
    _kimi,
    _zhipu,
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
