// Loads the real shader registry for tests.
import 'package:lightkiln/render/graph/shader_registry.dart';

/// Loads the shaders of all nodes. flutter_tester can load and run a FragmentProgram.
Future<ShaderRegistry> loadShaderRegistry() async {
  final r = await ShaderRegistry.load(ShaderId.all);
  if (r.failures.isNotEmpty) {
    throw StateError('shaders failed to load: ${r.failures}');
  }
  return r;
}
