/// 扩展点注册表（§3.1.5、§3.5.2）：局部参数、蒙版组件类型、局部效果类型、画笔预设、
/// 修饰工具插件。这里只有数据侧（类型 id、版本、编解码）；渲染节点和 shader 在 `lib/render/graph/v2/`、
/// `lib/retouch/retouch_runtime.dart`
library;

export 'brush_presets.dart';
export 'display_names.dart';
export 'json_support.dart';
export 'local_effect_types.dart';
export 'local_params.dart';
export 'mask_component_types.dart';
export 'retouch_tools.dart';
export 'snapshot_closure.dart';
export 'spot_heal_edits.dart';
