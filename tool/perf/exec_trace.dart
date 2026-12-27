// 执行器的跟踪钩子（`DocRenderExecutor.debugStepTrace`、`debugSubRunsTrace`）和自动蒙版的开关、计数只在这个文件里引用：
// 执行器还没有它们的版本上，用一个同名文件代替它（`installExecTrace`、`setAutoMask` 只返回 false，`gateCounters` 返回空的），
// 别的性能脚本照常编译。
// ignore_for_file: invalid_use_of_visible_for_testing_member
import 'package:e4pix/render/graph/v2/doc_executor.dart' show DocRenderExecutor;
import 'package:e4pix/render/graph/v2/doc_graph.dart' show DocGraphBuilder;

/// 装上（或者传 null 取下）执行器的跟踪钩子。这个版本的执行器没有它们时返回 false
bool installExecTrace({
  void Function(int us, String what, String? snapshot)? step,
  void Function(int syncUs, int totalUs, int subs, bool used)? subRuns,
}) {
  DocRenderExecutor.debugStepTrace = step;
  DocRenderExecutor.debugSubRunsTrace = subRuns;
  return true;
}

/// 自动蒙版的参数生不生效。这个版本没有自动蒙版时返回 false
bool setAutoMask(bool on) {
  DocGraphBuilder.debugAutoMask = on;
  return true;
}

/// 到现在读回过几次参照色取的那一层、取过几个点的参照色
Map<String, int> gateCounters(DocRenderExecutor? ex) => {
  'refLevelReads': ex?.debugRefLevelReads ?? 0,
  'refPoints': ex?.debugRefPoints ?? 0,
};
