// Loads the real shader registry for tests.
import 'package:e4pix/render/graph/shader_registry.dart';

/// Loads the shaders of all nodes. flutter_tester can load and run a FragmentProgram.
Future<ShaderRegistry> loadShaderRegistry() async {
  final r = await ShaderRegistry.load(ShaderId.all);
  if (r.failures.isNotEmpty) {
    throw StateError('shader 加载失败：${r.failures}');
  }
  return r;
}
