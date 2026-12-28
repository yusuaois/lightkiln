import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'stored_setting.dart';

const int kDefaultSeed = 0xFF4CAF50;

/// Whether the system has a color that apps can follow.
bool get dynamicColorSupported => defaultTargetPlatform != TargetPlatform.iOS;

final dynamicColorEnabledProvider = NotifierProvider<StoredSetting<bool>, bool>(
  () => StoredSetting('theme_dynamic_color', true),
);

final seedColorProvider = NotifierProvider<StoredSetting<int>, int>(
  () => StoredSetting('theme_seed_color', kDefaultSeed),
);
