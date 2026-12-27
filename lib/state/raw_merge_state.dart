import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/hdr/raw_merge_job.dart';
import 'stored_setting.dart';

/// 上次合成 HDR 时存成能再调的 DNG，还是 PNG
final rawMergeDngProvider = NotifierProvider<StoredSetting<bool>, bool>(() => StoredSetting('raw_merge_dng', true));

/// 上次合成 HDR 时去重影的强度
final rawMergeDeghostProvider = NotifierProvider<StoredSetting<RawMergeDeghost>, RawMergeDeghost>(
  () => StoredSetting.ofEnum('raw_merge_deghost', RawMergeDeghost.values, RawMergeDeghost.medium),
);

/// 上次合成 HDR 时开没开「自动设置」
final rawMergeAutoProvider = NotifierProvider<StoredSetting<bool>, bool>(() => StoredSetting('raw_merge_auto', false));

/// 新建一次 RAW 合成
final rawMergeJobProvider = Provider<RawMergeJob Function(List<String> paths, {required RawMergeDeghost deghost})>(
  (_) => RawMergeJob.new,
);
