import 'dart:async';
import '../core/models/v1_document_interop.dart';
import 'dart:io';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/constants/raw_formats.dart';
import '../core/document/document.dart';
import '../services/ai/ai_color_service.dart';
import '../services/ai/ai_input_renderer.dart';
import '../services/ai/ai_settings.dart';
import '../services/debug/error_log.dart';
import '../services/debug/file_facts.dart';
import '../utils/debouncer.dart';
import 'providers.dart';

@immutable
class AIAutoState {
  final bool enabled;
  final bool inProgress;
  final AIColorSuggestion? pendingSuggestion;
  final String? pendingShotPath;

  const AIAutoState({
    this.enabled = false,
    this.inProgress = false,
    this.pendingSuggestion,
    this.pendingShotPath,
  });

  AIAutoState copyWith({
    bool? enabled,
    bool? inProgress,
    AIColorSuggestion? pendingSuggestion,
    String? pendingShotPath,
    bool clearPending = false,
  }) => AIAutoState(
    enabled: enabled ?? this.enabled,
    inProgress: inProgress ?? this.inProgress,
    pendingSuggestion: clearPending
        ? null
        : (pendingSuggestion ?? this.pendingSuggestion),
    pendingShotPath: clearPending
        ? null
        : (pendingShotPath ?? this.pendingShotPath),
  );
}

class AIAutoNotifier extends Notifier<AIAutoState> {
  final _debounce = Debouncer();
  int _retryCount = 0;
  static const _maxRetries = 20;

  /// Completes to end the request that is waiting, once its answer would not be used.
  Completer<void>? _abort;

  @override
  AIAutoState build() {
    AISettings.getAutoAI().then((v) {
      if (ref.mounted) state = state.copyWith(enabled: v);
    });
    ref.onDispose(() => _debounce.dispose());
    return const AIAutoState();
  }

  Future<void> setEnabled(bool v) async {
    if (!v) _endRequest();
    state = state.copyWith(enabled: v);
    await AISettings.setAutoAI(v);
  }

  void _endRequest() {
    _abort?.complete();
    _abort = null;
  }

  Future<void> onNewShotArrived(String shotPath) async {
    if (!state.enabled) return;

    final isRaw = RawFormats.isRaw(shotPath);
    final mode = ref.read(importModeProvider);

    if (mode == ImportMode.rawPriority && !isRaw) {
      debugPrint('[AI] skip ${logName(shotPath)}: only its RAW file gets a suggestion');
      return;
    }

    _retryCount = 0;
    _debounce.run(const Duration(milliseconds: 300), () {
      _runSuggestionForActive(shotPath);
    });
  }

  Future<void> _runSuggestionForActive(String triggerPath) async {
    if (!state.enabled || state.inProgress) return;

    if (ref.read(activeFilePathProvider) != triggerPath) {
      debugPrint('[AI] skip ${logName(triggerPath)}: another photo is open');
      _retryCount = 0;
      return;
    }

    final imageState = ref.read(imageNotifierProvider).value;
    if (imageState == null ||
        imageState.isPreliminary ||
        imageState.path != triggerPath) {
      if (_retryCount >= _maxRetries) {
        debugPrint('[AI] give up ${logName(triggerPath)}: not decoded after 8 s');
        _retryCount = 0;
        return;
      }
      _retryCount++;
      _debounce.run(
        const Duration(milliseconds: 400),
        () => _runSuggestionForActive(triggerPath),
      );
      return;
    }

    _retryCount = 0;
    await _runSuggestion();
  }

  /// Renders the current photo with the edits [doc] for a request, into a file that the caller deletes. Throws when
  /// the photo is no longer [path].
  ///
  /// Reads the picture anew each time, because a sharper one replaces it a few seconds after the photo was opened.
  Future<String> renderInput(String path, EditDocument doc) async {
    final maxEdge = await AISettings.getMaxEdge();
    final shaders = ref.read(shaderRegistryProvider).value, image = ref.read(imageNotifierProvider).value;
    if (shaders == null || image == null || image.path != path) throw AIException(tr('photoChangedNotApplied'));
    debugPrint('[AI] rendering ${logName(path)} for a request');
    return AIInputRenderer.renderToTempFile(shaders, sourceImage: image.uiImage, params: doc, maxEdge: maxEdge);
  }

  Future<void> requestNow() => _runSuggestion();

  Future<void> _runSuggestion() async {
    if (state.inProgress) return;

    final shaders = ref.read(shaderRegistryProvider).value;
    final imageState = ref.read(imageNotifierProvider).value;
    if (shaders == null || imageState == null) return;

    final shotPath = ref.read(activeFilePathProvider);
    if (imageState.path != shotPath) return;
    if (imageState.isPreliminary) return;

    final DocumentState(path: docPath, :doc, :readOnly) = ref.read(documentProvider);
    // When switching photos the document changes first and the image follows. No request for photos
    // whose edits cannot be saved.
    if (doc == null || readOnly || docPath != shotPath) return;
    final params = doc.v1Global;

    state = state.copyWith(inProgress: true);
    // The answer is for this photo only, so the request ends when another one becomes the current.
    final abort = _abort = Completer<void>();
    final current = ref.listen(activeFilePathProvider, (_, _) => _endRequest());

    String? tempPath;
    try {
      tempPath = await renderInput(shotPath!, doc);
      final bytes = await File(tempPath).readAsBytes();

      final languageCode = Platform.localeName.split('_').first;
      final result = await AIColorService.suggest(
        imageBytes: bytes,
        currentParams: params,
        languageCode: languageCode,
        abort: abort.future,
      );

      if (!ref.mounted) return;
      if (ref.read(activeFilePathProvider) != shotPath) return;

      state = state.copyWith(
        pendingSuggestion: result,
        pendingShotPath: shotPath,
      );
    } catch (e, stack) {
      if (e is! AIException) debugPrint('[AI] cannot prepare the photo: ${describeError(e, stack)}');
    } finally {
      current.close();
      _abort = null;
      if (ref.mounted) {
        state = state.copyWith(inProgress: false);
      }
      if (tempPath != null) {
        File(tempPath).delete().catchError((_) => File(tempPath!));
      }
    }
  }

  void dismissPending() {
    state = state.copyWith(clearPending: true);
  }

  /// Applies the pending suggestion. One for another photo is kept until the user returns to that
  /// photo.
  void applyPending() {
    final AIAutoState(:pendingSuggestion, :pendingShotPath) = state;
    if (pendingSuggestion == null || pendingShotPath == null) return;
    if (applyTo(pendingShotPath, pendingSuggestion)) state = state.copyWith(clearPending: true);
  }

  /// Writes a suggestion made for [path]. Returns false without writing when that is no longer the
  /// current photo.
  bool applyTo(String path, AIColorSuggestion suggestion) {
    if (ref.read(documentProvider).path != path) return false;
    ref.read(documentProvider.notifier).applyV1Global(suggestion.applyTo);
    return true;
  }
}

final aiAutoNotifierProvider = NotifierProvider<AIAutoNotifier, AIAutoState>(
  AIAutoNotifier.new,
);
