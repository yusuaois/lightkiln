// 执行器的两个跟踪钩子（`DocRenderExecutor.debugStepTrace`、`debugSubRunsTrace`）只在这个文件里引用：执行器还没有
// 这两个钩子的版本上，用一个只返回 false 的同名文件代替它，别的性能脚本照常编译。
import 'package:e4pix/render/graph/v2/doc_executor.dart' show DocRenderExecutor;

/// 装上（或者传 null 取下）执行器的跟踪钩子；[subKeepHigher]：快照子图的放入带 `keepHigher`
/// （`DocRenderExecutor.debugSubKeepHigher`）。这个版本的执行器没有它们时返回 false
bool installExecTrace({
  void Function(int us, String what, String? snapshot)? step,
  void Function(int syncUs, int totalUs, int subs, bool used)? subRuns,
  bool subKeepHigher = false,
}) {
  DocRenderExecutor.debugStepTrace = step;
  DocRenderExecutor.debugSubRunsTrace = subRuns;
  // ignore: invalid_use_of_visible_for_testing_member
  DocRenderExecutor.debugSubKeepHigher = subKeepHigher;
  return true;
}
