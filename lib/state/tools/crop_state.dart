import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/crop_params.dart';
import '../../core/models/v1_document_interop.dart';
import '../providers.dart';

/// 是否处于"裁剪编辑"模式。草稿只属于开始裁剪的那张照片：换了照片就关掉，等于取消
class CropEditModeNotifier extends Notifier<bool> {
  @override
  bool build() {
    ref.listen<String?>(activeShotPathProvider, (prev, next) {
      if (prev != next) state = false;
    });
    return false;
  }

  void set(bool v) => state = v;
}

final cropEditModeProvider = NotifierProvider<CropEditModeNotifier, bool>(
  CropEditModeNotifier.new,
);

/// 编辑期间的草稿，进入模式时用文档当前的方向 + 裁剪框初始化；
/// 提交时写回文档（一次可撤销的编辑）；取消时直接丢弃
class CropDraftNotifier extends Notifier<CropParams> {
  @override
  CropParams build() => CropParams.identity;

  void reset(CropParams initial) => state = initial;
  void update(CropParams next) => state = next;
}

final cropDraftProvider = NotifierProvider<CropDraftNotifier, CropParams>(
  CropDraftNotifier.new,
);

/// 进入裁剪模式：把文档的方向 + 裁剪框拷贝到 draft，flag 翻成 true
void enterCropMode(WidgetRef ref) {
  final doc = ref.read(documentProvider).doc;
  if (doc == null || !ref.read(documentProvider.notifier).canEdit) return;
  ref.read(cropDraftProvider.notifier).reset(doc.geometry.cropParams);
  ref.read(cropEditModeProvider.notifier).set(true);
}

/// 提交：把 draft 写回文档（一次可撤销的编辑），关闭模式。已经关掉时什么都不做：换了照片，面板还在屏幕上的
/// 那一帧里，草稿是前一张的
void commitCrop(WidgetRef ref) {
  if (!ref.read(cropEditModeProvider)) return;
  final draft = ref.read(cropDraftProvider);
  final doc = ref.read(documentProvider).doc;
  if (doc != null && doc.geometry.cropParams != draft) {
    ref.read(documentProvider.notifier).apply(
      (d) => d.copyWith(geometry: d.geometry.withCropParams(draft)),
      labelKeys: const ['crop'],
    );
  }
  ref.read(cropEditModeProvider.notifier).set(false);
}

/// 取消：直接关闭模式
void cancelCrop(WidgetRef ref) {
  ref.read(cropEditModeProvider.notifier).set(false);
}
