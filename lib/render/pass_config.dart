import '../core/constants/math_constants.dart';
import '../core/models/adjustment_params.dart';
import '../core/models/local_adjustment.dart';

/// 纯函数：从 [AdjustmentParams] 判断"是否需要某趟"
///
/// 只给 [GraphBuilder] 用：节点是否出现只由文档决定

/// 是否需要降噪趟
bool needsDenoisePass(AdjustmentParams p) =>
    p.denoiseLuma > kParamEpsilon || p.denoiseColor > kParamEpsilon;

/// 是否需要锐化趟
bool needsSharpenPass(AdjustmentParams p) => p.sharpenAmount > kParamEpsilon;

/// 是否需要透视 / 梯形校正趟
bool needsPerspectivePass(AdjustmentParams p) => !p.perspective.isIdentity;

/// 是否需要镜头校正趟（畸变、色差或暗角）
bool needsLensCorrectionPass(AdjustmentParams p) =>
    p.lensCorrection.isDistortionActive ||
    p.lensCorrection.isCaActive ||
    p.lensCorrection.isVignettingActive;

/// 参数非中性且已启用的局部调整
List<LocalAdjustment> activeLocals(AdjustmentParams p) =>
    p.locals.where((l) => l.enabled && !l.params.isNeutral).toList();

/// 是否至少有一个已启用的局部调整拥有非中性蒙版
bool hasActiveLocals(AdjustmentParams p) => activeLocals(p).isNotEmpty;
