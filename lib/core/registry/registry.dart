/// Registries of local parameters, mask components, local effects, brush presets and retouch tools.
///
/// Data side only (type id, version, codec). Render nodes and shaders are in `lib/render/graph/v2/`
/// and `lib/retouch/retouch_runtime.dart`.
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
