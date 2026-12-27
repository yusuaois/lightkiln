import 'dart:convert';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'app_action.dart';

class KeybindingState {
  final Map<AppAction, LogicalKeyboardKey?> bindings;
  const KeybindingState(this.bindings);

  AppAction? actionFor(LogicalKeyboardKey key) {
    for (final e in bindings.entries) {
      if (e.value == key) return e.key;
    }
    return null;
  }

  LogicalKeyboardKey? keyFor(AppAction a) => bindings[a];
}

class KeybindingNotifier extends Notifier<KeybindingState> {
  static const _prefsKey = 'keybindings_v1';

  @override
  KeybindingState build() {
    _load();
    return const KeybindingState({...kDefaultBindings});
  }

  Future<void> _load() async {
    try {
      final p = await SharedPreferences.getInstance();
      final raw = p.getString(_prefsKey);
      if (raw == null) return;
      final map = jsonDecode(raw) as Map<String, dynamic>;
      final saved = <AppAction, LogicalKeyboardKey?>{
        for (final a in AppAction.values)
          if (map.containsKey(a.name) && map[a.name] is int?)
            a: map[a.name] == null ? null : LogicalKeyboardKey(map[a.name] as int),
      };
      // Actions added since the last save and unreadable entries get their default key, unless
      // another action uses it.
      final used = saved.values.toSet();
      final loaded = <AppAction, LogicalKeyboardKey?>{
        for (final a in AppAction.values)
          a: saved.containsKey(a) || used.contains(kDefaultBindings[a]) ? saved[a] : kDefaultBindings[a],
      };
      state = KeybindingState(loaded);
    } catch (e) {
      debugPrint('[Keybinding] Load failed, using defaults: $e');
    }
  }

  Future<void> _persist(Map<AppAction, LogicalKeyboardKey?> b) async {
    try {
      final p = await SharedPreferences.getInstance();
      final map = {for (final e in b.entries) e.key.name: e.value?.keyId};
      await p.setString(_prefsKey, jsonEncode(map));
    } catch (e) {
      debugPrint('[Keybinding] Persist failed: $e');
    }
  }

  AppAction? actionFor(LogicalKeyboardKey key) => state.actionFor(key);
  LogicalKeyboardKey? keyFor(AppAction a) => state.keyFor(a);

  /// Binds [key] to [action].
  Future<void> setBinding(AppAction action, LogicalKeyboardKey key) async {
    final next = {...state.bindings};
    // Take the key away from any other action.
    for (final e in next.entries.toList()) {
      if (e.key != action && e.value == key) {
        next[e.key] = null;
      }
    }
    next[action] = key;
    state = KeybindingState(next);
    await _persist(next);
  }

  /// Removes the key of [action].
  Future<void> clearBinding(AppAction action) async {
    final next = {...state.bindings};
    next[action] = null;
    state = KeybindingState(next);
    await _persist(next);
  }

  /// Restores all default keys.
  Future<void> resetDefaults() async {
    final next = {...kDefaultBindings};
    state = KeybindingState(
      next.map((k, v) => MapEntry(k, v as LogicalKeyboardKey?)),
    );
    await _persist(state.bindings);
  }

  /// The action other than [exclude] that uses [key].
  AppAction? conflictFor(LogicalKeyboardKey key, AppAction exclude) {
    for (final e in state.bindings.entries) {
      if (e.key != exclude && e.value == key) return e.key;
    }
    return null;
  }
}

final keybindingServiceProvider =
    NotifierProvider<KeybindingNotifier, KeybindingState>(
      KeybindingNotifier.new,
    );

/// [name] followed by [shortcut], as in a tooltip. Only [name] without one, and on phones and
/// tablets.
String withShortcut(String name, String? shortcut) => switch (defaultTargetPlatform) {
  TargetPlatform.android || TargetPlatform.iOS || TargetPlatform.fuchsia => name,
  _ => shortcut == null ? name : tr('withShortcut', args: [name, shortcut]),
};

/// [name] followed by the key of [action], see [withShortcut].
String withKeyOf(WidgetRef ref, AppAction action, String name) {
  final key = ref.watch(keybindingServiceProvider.select((keys) => keys.keyFor(action)));
  return withShortcut(name, key == null ? null : keyDisplayName(key));
}
