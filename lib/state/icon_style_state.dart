import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Colors of the app icon, drawn by `tool/app_icons.dart`. The first is the default.
///
/// AndroidManifest.xml has an activity-alias for each name, Runner.rc an icon for each index, and Assets.xcassets of
/// iOS an icon for each name.
enum IconStyle {
  fire,
  terracotta,
  navy,
  celadon,
  purple,
  charcoal,
  mono;

  /// The picture for the app itself, see `AppIcon`.
  String get asset => 'assets/icon/styles/$name.png';

  /// The same with wider gaps, for sizes around 20.
  String get smallAsset => 'assets/icon/styles/small/$name.png';
}

/// Whether the app can change its icon.
bool get iconStyleSupported => _android || _windows || _ios;

bool get _android => defaultTargetPlatform == TargetPlatform.android;
bool get _windows => defaultTargetPlatform == TargetPlatform.windows;
bool get _ios => defaultTargetPlatform == TargetPlatform.iOS;

final iconStyleProvider = NotifierProvider<IconStyleNotifier, IconStyle>(IconStyleNotifier.new);

/// The icon in use.
///
/// Android and iOS keep it (IconStyles.kt, IconStyles.swift), so it isn't stored: on Android it stays when the user
/// clears the data of the app. Windows starts with the default icon, and the installer resets the shortcuts. There the
/// style is stored, and [restore] applies it at each start (icon_style.cpp).
class IconStyleNotifier extends Notifier<IconStyle> {
  static const _channel = MethodChannel('lightkiln/icon');
  static const _key = 'icon_style';

  late Future<void> _loaded;

  /// Completes when the style is read, also after a failure, which leaves the default.
  Future<void> get loaded => _loaded;

  @override
  IconStyle build() {
    _loaded = _load();
    return IconStyle.values.first;
  }

  Future<void> _load() async {
    try {
      final name = _android || _ios
          ? await _channel.invokeMethod<String>('get')
          : (await SharedPreferences.getInstance()).getString(_key);
      if (name != null) state = IconStyle.values.byName(name);
    } catch (e) {
      debugPrint('[Icon] cannot read the style: $e');
    }
  }

  /// Gives the window and the shortcuts the stored style, unless it is the default.
  Future<void> restore() async {
    if (state == IconStyle.values.first) return;
    try {
      await _apply(state);
    } catch (e) {
      debugPrint('[Icon] cannot restore it: $e');
    }
  }

  /// Returns false when it fails. The icon then stays as it is.
  Future<bool> set(IconStyle style) async {
    await _loaded;
    try {
      await _apply(style);
      if (_windows) await (await SharedPreferences.getInstance()).setString(_key, style.name);
    } catch (e) {
      debugPrint('[Icon] cannot change it: $e');
      return false;
    }
    state = style;
    return true;
  }

  Future<void> _apply(IconStyle style) async {
    if (_android) return _channel.invokeMethod('set', style.name);
    // Null is the main icon.
    if (_ios) return _channel.invokeMethod('set', style == IconStyle.values.first ? null : style.name);
    final left = await _channel.invokeListMethod<String>('set', style.index);
    if (left!.isNotEmpty) debugPrint('[Icon] shortcuts not changed: ${left.join(', ')}');
  }
}
