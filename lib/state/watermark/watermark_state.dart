import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/watermark_config.dart';
import '../stored_setting.dart';

final watermarkConfigProvider = NotifierProvider<StoredSetting<WatermarkConfig>, WatermarkConfig>(
  () => StoredSetting(
    'watermark_config',
    const WatermarkConfig(),
    decode: (raw) => WatermarkConfig.fromJson(jsonDecode(raw as String) as Map<String, dynamic>),
    encode: (v) => jsonEncode(v.toJson()),
  ),
);
