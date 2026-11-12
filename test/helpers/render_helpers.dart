// 测试共用：加载真实的 shader 注册表
import 'package:e4pix/render/graph/shader_registry.dart';

/// 全部节点的 shader（flutter_tester 能加载并执行 FragmentProgram，见 S1）
Future<ShaderRegistry> loadShaderRegistry() async {
  final r = await ShaderRegistry.load(ShaderId.all);
  if (r.failures.isNotEmpty) {
    throw StateError('shader 加载失败：${r.failures}');
  }
  return r;
}
