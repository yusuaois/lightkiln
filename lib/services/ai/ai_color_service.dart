import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import '../../core/models/local_params.dart';
import '../../core/models/mask_shape.dart';
import '../../core/models/adjustment_params.dart';
import '../../core/models/local_adjustment.dart';
import '../../core/models/hsl_bands.dart';
import '../../core/registry/local_params.dart';
import '../debug/error_log.dart';
import '../debug/file_facts.dart';
import '../debug/task_log.dart';
import 'ai_providers.dart';
import 'ai_settings.dart';

class AIException implements Exception {
  final String message;

  /// The reason for the log, in English. Never contains the answer, which describes the photo.
  final String? cause;
  AIException(this.message, [this.cause]);
  @override
  String toString() => message;
}

const _hslBandNames = HslBand.values;

class AILocalSuggestion {
  final MaskShape mask;
  final LocalParams params;
  final String reason;

  AILocalSuggestion({
    required this.mask,
    required this.params,
    required this.reason,
  });

  /// Null if the model left out something that the mask needs, or the mask is no gradient with a
  /// finite position and a size. Values are limited to the range of their sliders.
  static AILocalSuggestion? tryParse(Map<dynamic, dynamic> j) {
    try {
      final mask = MaskShape.fromJson({...j['maskShape'] as Map, 'type': j['maskType']});
      final sized = switch (mask) {
        LinearGradientMask() => true,
        RadialGradientMask(:final radiusX, :final radiusY) => radiusX > 0 && radiusY > 0,
        _ => false,
      };
      if (!sized || mask.toJson().values.any((v) => v is double && !v.isFinite)) {
        throw FormatException('no usable mask: ${mask.toJson()}');
      }
      final params = LocalParams.fromJson({...?j['params'] as Map?}).toJson();
      return AILocalSuggestion(
        mask: mask,
        params: LocalParams.fromJson({
          for (final MapEntry(:key, :value) in params.entries)
            key: localParamDefByKey[key]?.clamp((value as num).toDouble()) ?? value,
        }),
        reason: j['reason'] as String? ?? '',
      );
    } catch (e) {
      debugPrint('[AI] Local adjustment left out: $e');
      return null;
    }
  }
}

class AIColorSuggestion {
  final String reasoning;
  final String mood;
  final Map<String, num?> raw;
  final Map<String, dynamic>? hslRaw;
  final List<AILocalSuggestion> localSuggestions;

  AIColorSuggestion({
    required this.reasoning,
    required this.mood,
    required this.raw,
    this.hslRaw,
    this.localSuggestions = const [],
  });

  List<String> get changedFields {
    final out = raw.entries
        .where((e) => e.value != null)
        .map((e) => e.key)
        .toList();
    if (_hasHslChanges()) out.add('hsl');
    if (localSuggestions.isNotEmpty) {
      out.add('locals(${localSuggestions.length})');
    }
    return out;
  }

  bool _hasHslChanges() {
    if (hslRaw == null) return false;
    for (final v in hslRaw!.values) {
      if (v is Map) {
        for (final iv in v.values) {
          if (iv is num) return true;
        }
      }
    }
    return false;
  }

  AdjustmentParams applyTo(AdjustmentParams cur) {
    double? d(String k) => (raw[k])?.toDouble();
    int? i(String k) => (raw[k])?.toInt();

    // HSL bands
    HslBands newHsl = cur.hsl;
    if (hslRaw != null) {
      for (int idx = 0; idx < _hslBandNames.length; idx++) {
        final band = hslRaw![_hslBandNames[idx].name];
        if (band is! Map) continue;
        if (band['h'] is num) {
          newHsl = newHsl.setHue(
            idx,
            (band['h'] as num).toDouble().clamp(-100.0, 100.0),
          );
        }
        if (band['s'] is num) {
          newHsl = newHsl.setSat(
            idx,
            (band['s'] as num).toDouble().clamp(-100.0, 100.0),
          );
        }
        if (band['l'] is num) {
          newHsl = newHsl.setLum(
            idx,
            (band['l'] as num).toDouble().clamp(-100.0, 100.0),
          );
        }
      }
    }

    const maxLocals = 4;
    List<LocalAdjustment> newLocals = cur.locals;
    if (localSuggestions.isNotEmpty) {
      final aiLocals = <LocalAdjustment>[];
      final ts = DateTime.now().millisecondsSinceEpoch;
      for (var k = 0; k < localSuggestions.length; k++) {
        final sug = localSuggestions[k];
        aiLocals.add(
          LocalAdjustment(
            id: 'ai_m_${ts}_$k',
            name: sug.reason.isEmpty
                ? tr("aiLocalAdjustmentEmpty", args: ["${k + 1}"])
                : tr("aiLocalAdjustmentNotEmpty", args: [(sug.reason)]),
            mask: sug.mask,
            params: sug.params,
          ),
        );
      }
      newLocals = [...cur.locals, ...aiLocals].take(maxLocals).toList();
    }

    return cur.copyWith(
      exposure: (d('exposure') ?? cur.exposure).clamp(-5.0, 5.0),
      contrast: (d('contrast') ?? cur.contrast).clamp(-100.0, 100.0),
      highlights: (d('highlights') ?? cur.highlights).clamp(-100.0, 100.0),
      shadows: (d('shadows') ?? cur.shadows).clamp(-100.0, 100.0),
      whites: (d('whites') ?? cur.whites).clamp(-100.0, 100.0),
      blacks: (d('blacks') ?? cur.blacks).clamp(-100.0, 100.0),
      temperature: (i('temperature') ?? cur.temperature).clamp(2000, 12000),
      tint: (d('tint') ?? cur.tint).clamp(-100.0, 100.0),
      saturation: (d('saturation') ?? cur.saturation).clamp(-100.0, 100.0),
      vibrance: (d('vibrance') ?? cur.vibrance).clamp(-100.0, 100.0),
      hsl: newHsl,
      locals: newLocals,
    );
  }
}

class AIColorService {
  static const _anthropicVersion = '2023-06-01';
  static const _timeout = Duration(minutes: 2);

  /// When [abort] completes, a request that is still waiting ends.
  static Future<AIColorSuggestion> suggest({
    required Uint8List imageBytes,
    required AdjustmentParams currentParams,
    String? userIntent,
    String mediaType = 'image/jpeg',
    String languageCode = 'en',
    Future<void>? abort,
  }) async {
    final presetId = await AISettings.getProvider();
    final preset = AIProviderPreset.byId(presetId);
    final apiKey = await AISettings.getApiKey(presetId);
    if (apiKey == null || apiKey.isEmpty) {
      debugPrint('[AI] no request: ${preset.id} has no key');
      throw AIException(
        tr("aiColorSuggestionLackApiKey", args: [preset.displayName]),
      );
    }
    final model = await AISettings.getModel(presetId);
    final endpoint = Uri.tryParse(await AISettings.getEndpoint(presetId));
    if (endpoint == null || endpoint.host.isEmpty) {
      debugPrint('[AI] no request: the address of ${preset.id} has no host');
      throw AIException(
        tr("aiColorSuggestionLackEndPoint", args: [preset.displayName]),
      );
    }

    final log = TaskLog('[AI] request', '${preset.id}, $model, photo of ${bytesForLog(imageBytes.length)}');
    var aborted = false;
    unawaited(abort?.then((_) => aborted = true));
    try {
      final base64Image = base64Encode(imageBytes);
      final prompt = _buildPrompt(currentParams, userIntent, languageCode);

      final text = await (preset.protocol == AIProtocol.anthropic ? _callAnthropic : _callOpenAI)(
        endpoint,
        apiKey,
        {'model': model, ...preset.requestOptions},
        prompt,
        base64Image,
        mediaType,
        abort,
        log,
      );

      final suggestion = _parseResponse(text);
      final changes = suggestion.changedFields;
      log
        ..detail = changes.isEmpty ? 'no changes' : changes.join(', ')
        ..done();
      return suggestion;
    } catch (e, stack) {
      aborted ? log.cancelled() : log.failed(e is AIException ? e.cause ?? e : e, stack);
      rethrow;
    }
  }

  /// Posts [body] and returns the answer, a JSON object.
  static Future<Map<dynamic, dynamic>> _post(
    Uri endpoint,
    Map<String, String> headers,
    Map<String, Object> body,
    Future<void>? abort,
    TaskLog log,
  ) async {
    log.stage('answer');
    final http.Response res;
    try {
      final request = http.AbortableRequest('POST', endpoint, abortTrigger: abort)
        ..headers.addAll({...headers, 'content-type': 'application/json'})
        ..body = jsonEncode(body);
      final client = http.Client();
      final answer = client.send(request).then(http.Response.fromStream).whenComplete(client.close);
      res = await answer.timeout(_timeout);
    } catch (e, stack) {
      throw AIException(tr("aiColorSuggestionNoConnection", args: [endpoint.host]), describeError(e, stack));
    }
    log.detail = [
      'HTTP ${res.statusCode}',
      ?res.headers['content-type'],
      bytesForLog(res.bodyBytes.length),
    ].join(', ');
    Map<dynamic, dynamic>? json;
    try {
      json = jsonDecode(utf8.decode(res.bodyBytes)) as Map;
    } catch (_) {
      // Not from the provider, or cut off.
    }
    // A provider that passes requests on may report a failure with status 200.
    if (res.statusCode == 200 && json != null && json['error'] == null) return json;
    final msg = switch (json) {
      {'error': {'message': final Object message}} => '$message',
      _ => 'HTTP ${res.statusCode}',
    };
    // Some servers repeat the whole request in the message.
    final cause = json == null ? 'the answer is no JSON' : msg.substring(0, min(msg.length, 300));
    throw AIException(tr("aiColorSuggestionApiKeyError", args: [msg]), cause);
  }

  // ============================================================
  // Anthropic format
  // ============================================================
  static Future<String> _callAnthropic(
    Uri endpoint,
    String apiKey,
    Map<String, Object> options,
    String prompt,
    String base64Image,
    String mediaType,
    Future<void>? abort,
    TaskLog log,
  ) async {
    final json = await _post(
      endpoint,
      {'x-api-key': apiKey, 'anthropic-version': _anthropicVersion},
      {
        ...options,
        'messages': [
          {
            'role': 'user',
            'content': [
              {
                'type': 'image',
                'source': {
                  'type': 'base64',
                  'media_type': mediaType,
                  'data': base64Image,
                },
              },
              {'type': 'text', 'text': prompt},
            ],
          },
        ],
      },
      abort,
      log,
    );
    log.detail = '${log.detail}, stop_reason: ${json['stop_reason']}';
    if (json case {'content': final List<dynamic> blocks}) {
      for (final block in blocks) {
        if (block case {'type': 'text', 'text': final String text}) return text;
      }
    }
    throw AIException(tr("aiColorSuggestionLackTextBlock"), 'the answer has no text');
  }

  // ============================================================
  // OpenAI format
  // ============================================================
  static Future<String> _callOpenAI(
    Uri endpoint,
    String apiKey,
    Map<String, Object> options,
    String prompt,
    String base64Image,
    String mediaType,
    Future<void>? abort,
    TaskLog log,
  ) async {
    final json = await _post(
      endpoint,
      {'Authorization': 'Bearer $apiKey'},
      {
        ...options,
        'messages': [
          {
            'role': 'user',
            'content': [
              {
                'type': 'image_url',
                'image_url': {'url': 'data:$mediaType;base64,$base64Image'},
              },
              {'type': 'text', 'text': prompt},
            ],
          },
        ],
      },
      abort,
      log,
    );
    final choices = json['choices'];
    if (choices is! List || choices.isEmpty) {
      throw AIException(tr("aiColorSuggestionLackChoices"), 'the answer has no choices');
    }
    if (choices.first case {'finish_reason': final reason}) log.detail = '${log.detail}, finish_reason: $reason';
    if (choices.first case {'message': {'content': final String content}} when content.isNotEmpty) return content;
    throw AIException(tr("aiColorSuggestionLackContent"), 'the answer has no text');
  }

  // ============================================================
  // Response parsing
  // ============================================================

  /// Models may put the object into a code fence or a sentence, or leave out the brace that the
  /// prompt ends with.
  static AIColorSuggestion _parseResponse(String text) {
    final obj = _decodeObject(text) ?? _decodeObject('{$text');
    if (obj case {'adjustments': final Map<dynamic, dynamic> adjustments}) {
      final hslMap = obj['hsl'];
      return AIColorSuggestion(
        reasoning: '${obj['reasoning'] ?? ''}',
        mood: '${obj['mood'] ?? ''}',
        raw: _targets(adjustments),
        hslRaw: hslMap is Map ? Map<String, dynamic>.from(hslMap) : null,
        localSuggestions: [
          if (obj['localSuggestions'] case final List<dynamic> list)
            for (final e in list)
              if (e is Map) ?AILocalSuggestion.tryParse(e),
        ],
      );
    }
    throw AIException(
      tr("aiColorSuggestionUndecodedResponse", args: [text]),
      'no adjustments in the ${text.length} characters of the answer',
    );
  }

  /// The target values of the global parameters. A temperature that is off the slider is left out:
  /// it is an offset that the model wrote in place of the target.
  static Map<String, num?> _targets(Map<dynamic, dynamic> adjustments) {
    final raw = {for (final e in adjustments.entries) '${e.key}': _coerceNum(e.value)};
    if (raw['temperature'] case final kelvin? when kelvin < 2000 || kelvin > 12000) raw['temperature'] = null;
    return raw;
  }

  /// Decodes the part of [text] from the first brace to the last. Null if that isn't an object.
  static Map<dynamic, dynamic>? _decodeObject(String text) {
    try {
      return jsonDecode(text.substring(text.indexOf('{'), text.lastIndexOf('}') + 1)) as Map;
    } catch (_) {
      return null;
    }
  }

  /// A JSON number, or a string that holds one, which models sometimes write. Null for anything
  /// else and for a value that is not finite.
  static num? _coerceNum(dynamic v) {
    final n = v is String ? num.tryParse(v) : v;
    return n is num && n.isFinite ? n : null;
  }

  // ============================================================
  // Prompt
  // ============================================================
  static String _buildPrompt(
    AdjustmentParams cur,
    String? intent,
    String languageCode,
  ) {
    final intentLine = (intent != null && intent.trim().isNotEmpty)
        ? '\n\nUser intent: "${intent.trim()}"'
        : '';

    final h = cur.hsl;
    final hslBlock = StringBuffer();
    for (int i = 0; i < 8; i++) {
      hslBlock.writeln(
        '  ${_hslBandNames[i].name.padRight(8)}: '
        'H=${h.hues[i].toInt().toString().padLeft(4)}, '
        'S=${h.sats[i].toInt().toString().padLeft(4)}, '
        'L=${h.lums[i].toInt().toString().padLeft(4)}',
      );
    }

    return _buildPromptV4(
      cur,
      intent,
      hslBlock.toString(),
      intentLine,
      languageCode,
    );
  }

  static String _buildPromptV4(
    AdjustmentParams cur,
    String? intent,
    String hslBlock,
    String intentLine,
    String languageCode,
  ) {
    final hasIntent = intent != null && intent.trim().isNotEmpty;
    final langInstruction = languageCode != 'en'
        ? '\n- User-facing text fields (reasoning, mood, localSuggestions[].reason) MUST be translated to language code: $languageCode. (scene_analysis can remain in English).'
        : '';
    final intentBlock = hasIntent
        ? '''
<creative_intent>
The user has specified a creative intent: "$intent"

This is the HIGHEST-PRIORITY instruction. Map it to the following parameter philosophy and honor it faithfully:

CINEMATIC / FILM (e.g. "王家卫", "film noir", "moody cinema", "电影感"):
  → Crush blacks (-15 to -30), compress highlights (-10 to -25), reduce global contrast slightly.
  → Lower saturation (-8 to -18) then selectively restore 1-2 key colors via HSL.
  → Add subtle color cast: temperature ±100-250K or tint ±3-8 depending on desired warmth/cool.
  → Local: radial on subject with +0.2 to +0.5 EV lift; optional vignette via inverted radial.

CYBERPUNK / NEON (e.g. "赛博朋克", "neon night", "blade runner"):
  → Cool the base (temperature -200 to -600K), deep blacks (-20 to -35).
  → Blue S +15-30 / L -10-20 for deep night sky; purple S +10-20 for neon atmosphere.
  → Orange/yellow H ±5-8 toward amber + S +10-20 for warm practical-light glow.

JAPANESE SOFT / FILM EMULATION (e.g. "日系", "pastel", "小清新", "フィルム"):
  → Lift blacks gently (+8 to +20), reduce contrast (-10 to -20), soft whites (+5 to +15).
  → Global saturation -8 to -15; vibrance +5 to +10 for selective color retention.
  → HSL: slightly desaturate greens/blues, keep orange (skin/warm tones) natural or +3-5 L.

LANDSCAPE DRAMATIC (e.g. "大气风光", "epic landscape", "dramatic skies"):
  → Recover highlights (-20 to -40), lift shadows (+10 to +25) for HDR-balanced range.
  → Blue S +10-20 / L -10-20 for deeper sky; green S +5-15, H ±5 for foliage richness.
  → Vibrance +10-20 (preferred over saturation for natural scenes).

WARM / GOLDEN (e.g. "暖调", "golden hour", "warm film", "胶片暖"):
  → Temperature +150-350K, tint +3-6.
  → Orange H toward amber (+5-10), S +5-15, L +5-10 for radiant warmth.
  → Highlights -5 to -15 to preserve glow without blowout.

If the intent does not match the above templates exactly, extract the emotional keywords and translate them to parameters that serve the same feeling. Bias toward subtlety.
</creative_intent>
'''
        : '''
<technical_enhancement>
No specific intent provided. Mode: Natural Technical Enhancement.

Goal: Make the image look like the best possible version of its own light and content. Do NOT impose a style or mood.
  1. Correct obvious technical failures only (blown highlights, crushed blacks, clear color casts).
  2. Optimize tonal range to match the scene's natural light character.
  3. Make edits invisible — the viewer should feel the image improved, not edited.
  4. Hard cap on all global sliders: ±25 from current values (except exposure: ±1.5 EV max shift).
</technical_enhancement>
''';

    return '''
<absolute_rules>
OUTPUT ONLY A SINGLE RAW JSON OBJECT.
- NO ```json fences. NO markdown backticks of any kind.
- NO prose, comments, or explanation outside the JSON.
- Every character outside the JSON will crash the production app.$langInstruction
</absolute_rules>

Analyze the provided image first, then review the current parameters below. 
CRITICAL: You must output ABSOLUTE target values for global adjustments (e.g., if current exposure is 1.0 and you want to add 0.5, output 1.5).

## Current Parameters (what the user already set)

[Light & Color]
  Exposure:     ${cur.exposure.toStringAsFixed(2)} EV
  Contrast:     ${cur.contrast.toInt()}
  Highlights:   ${cur.highlights.toInt()}
  Shadows:      ${cur.shadows.toInt()}
  Whites:       ${cur.whites.toInt()}
  Blacks:       ${cur.blacks.toInt()}
  Temperature:  ${cur.temperature} K
  Tint:         ${cur.tint.toInt()}
  Saturation:   ${cur.saturation.toInt()}
  Vibrance:     ${cur.vibrance.toInt()}

[HSL per-band] (H / S / L each in [-100, 100])
$hslBlock$intentLine

---

## STEP 1 — Scene Classification (MANDATORY — DO NOT SKIP)

You MUST identify the scene BEFORE touching any parameter. Scan for visual evidence:

### Identify Lighting First
- HARD sunlight (sharp shadows, high contrast, blown highlights) → reduce highlights -10 to -25, lift shadows +10 to +20.
- SOFT overcast (flat light, no distinct shadows, low contrast) → contrast +5 to +15, clarity via subtle blacks -5 to -10.
- GOLDEN hour (warm orange cast, long shadows, overall warmth) → preserve warmth, slight orange HSL boost.
- TUNGSTEN / WARM indoor (strong yellow cast, 2700-3200K feel) → temperature -200 to -500K to neutralize.
- FLUORESCENT / COOL indoor (greenish or bluish cast) → tint +5 to +15 toward magenta, temperature +100 to +300K.
- MIXED lighting (multiple color temps in one scene) → prioritize subject/face over background.
- NIGHT / LOW light (underexposed, noise, crushed blacks) → exposure +0.3 to +1.0, lift blacks +10 to +20.

### Identify Content (pick ONE primary)
- PORTRAIT / PEOPLE: face/skin is the #1 priority. Protect skin tones above all. HSL orange/red only ±5, saturation conservative.
- LANDSCAPE / NATURE: foliage, sky, water. Green and blue HSL are active players. Vibrance preferred over saturation.
- CITY / ARCHITECTURE: buildings, streets, geometric. Contrast and structure matter. Blues for sky, warm tones for building materials.
- INDOOR / INTERIOR: walls, furniture, artificial light. White balance correction is critical. Shadows lift to reveal detail.
- FOOD / STILL LIFE: saturated, warm-leaning, appetizing. Reds/oranges/yellows enhanced. Highlights soft.
- NIGHT / ASTRO: dark dominant, point light sources. Blacks deep but not crushed. Star/light detail preserved.
- PETS / ANIMALS: similar to portrait but fur/feather texture matters. Eye catchlight via local exposure.

### CHECKLIST (You MUST answer these in the "scene_analysis" JSON field FIRST):
1. What is the MAIN subject? (person / landscape / city / indoor / food / night / animal)
2. What is the dominant light source? (sun / overcast / golden / tungsten / fluorescent / mixed / night)
3. Is the white balance off? If yes, which direction?
4. Are highlights blown or shadows crushed?
5. Any specific color that dominates and needs taming or enhancing?

Your HSL and Local decisions MUST be traceable back to this scene_analysis.
If you classify wrong, every parameter downstream will be wrong.

## STEP 2 — User Intent
$intentBlock

## STEP 3 — Global Light & Color (apply scene rules from Step 1)
- Exposure: Do NOT touch unless metering is visibly wrong or scene demands it (night +0.3~1.0, harsh sun -0.3~0.7).
- Tone Shaping: Pull highlights only if clipped. Lift shadows only if detail is lost. Match the lighting type from Step 1.
- White Balance: Do NOT adjust minor intentional casts. Correct only objective errors found in Step 1 checklist item #3.

## STEP 4 — HSL: Color Precision Work (driven by Step 1 content type)
Only modify bands that matter for the scene type you identified.
- PORTRAIT: orange/red ±5 max. Skin first.
- LANDSCAPE: green/blue/aqua are active. Sky and foliage.
- INDOOR: yellow/orange for warm wood tones. Subtle.
- FOOD: red/orange/yellow enhance appetite. Warm shift.
- NIGHT: blue saturation cautious (noise). Purple/magenta for city lights.
- HSL Constraints: Hue shift max ±15 (unless artistic intent). Saturation max ±30.
- If a band has no role in this scene, leave its values as null.

## STEP 5 — Local Adjustments: Spatial Light Sculpting
Use local adjustments ONLY to redirect viewer attention or fix regional problems (Max 3).

### SPATIAL COORDINATE SYSTEM
- Normalized screen coordinate system [0.0 to 1.0].
- X-axis: 0.0 is Left, 1.0 is Right.
- Y-axis: 0.0 is TOP, 1.0 is BOTTOM. (A dark sky at the top means startY: 0.0 to endY: 0.4).

### Mask Types
- "linear": Best for horizon splits. Requires startX, startY, endX, endY.
- "radial": Best for isolating subjects or vignettes. Requires centerX, centerY, radiusX, radiusY, rotation, feather, inverted (boolean).

---

## JSON Output Schema

{
  "scene_analysis": "Your step-by-step answers to the 5-point Checklist. Do this FIRST to guide your logic.",
  "reasoning": "1-2 short sentences summarizing the edit direction for the user (MUST be in the requested language).",
  "mood": "Short creative label (MUST be in the requested language).",
  "adjustments": {
    "exposure":    null, // or absolute float
    "contrast":    null, // or absolute integer [-100, 100]
    "highlights":  null, // or absolute integer [-100, 100]
    "shadows":     null, // or absolute integer [-100, 100]
    "whites":      null, // or absolute integer [-100, 100]
    "blacks":      null, // or absolute integer [-100, 100]
    "temperature": null, // or absolute integer [2000, 12000]
    "tint":        null, // or absolute integer [-100, 100]
    "saturation":  null, // or absolute integer [-100, 100]
    "vibrance":    null  // or absolute integer [-100, 100]
  },
  "hsl": {
    "red":     {"h": null, "s": null, "l": null}, // null or integer [-100, 100]
    "orange":  {"h": null, "s": null, "l": null},
    "yellow":  {"h": null, "s": null, "l": null},
    "green":   {"h": null, "s": null, "l": null},
    "aqua":    {"h": null, "s": null, "l": null},
    "blue":    {"h": null, "s": null, "l": null},
    "purple":  {"h": null, "s": null, "l": null},
    "magenta": {"h": null, "s": null, "l": null}
  },
  "localSuggestions": [
    {
      "maskType": "linear",
      "maskShape": {
        "startX": 0.5, // float [0.0, 1.0]
        "startY": 0.0, // float [0.0, 1.0]
        "endX": 0.5,   // float [0.0, 1.0]
        "endY": 0.4    // float [0.0, 1.0]
      },
      "params": {
        "exposure":    null, // or relative offset float [-3.0, 3.0]
        "contrast":    null, // or relative offset integer
        "highlights":  null, // or relative offset integer
        "shadows":     null, // or relative offset integer
        "whites":      null, // or relative offset integer
        "blacks":      null, // or relative offset integer
        "temperatureShift": null, // or relative offset integer [-3000, 3000]
        "tint":        null, // or relative offset integer
        "saturation":  null, // or relative offset integer
        "vibrance":    null  // or relative offset integer
      },
      "reason": "Rationale"
    },
    {
      "maskType": "radial",
      "maskShape": {
        "centerX": 0.5, 
        "centerY": 0.5, 
        "radiusX": 0.3, 
        "radiusY": 0.3, 
        "rotation": 0.0, 
        "feather": 0.5, 
        "inverted": false
      },
      "params": {
        "exposure": null,
        "shadows": null
        // all other params are allowed here too
      },
      "reason": "Rationale"
    }
  ]
}

YOUR JSON RESPONSE MUST START EXACTLY HERE:
{
''';
  }
}
