import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/hdr/raw_merge_job.dart';
import 'stored_setting.dart';

/// Whether the last HDR merge saved an editable DNG instead of a PNG.
final rawMergeDngProvider = NotifierProvider<StoredSetting<bool>, bool>(() => StoredSetting('raw_merge_dng', true));

/// Deghosting strength of the last HDR merge.
final rawMergeDeghostProvider = NotifierProvider<StoredSetting<RawMergeDeghost>, RawMergeDeghost>(
  () => StoredSetting.ofEnum('raw_merge_deghost', RawMergeDeghost.values, RawMergeDeghost.medium),
);

/// Whether the last HDR merge used "Auto settings".
final rawMergeAutoProvider = NotifierProvider<StoredSetting<bool>, bool>(() => StoredSetting('raw_merge_auto', false));

/// Creates a RAW merge.
final rawMergeJobProvider = Provider<RawMergeJob Function(List<String> paths, {required RawMergeDeghost deghost})>(
  (_) => RawMergeJob.new,
);
