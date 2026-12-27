// Trace hooks of the executor (`DocRenderExecutor.debugStepTrace`, `debugSubRunsTrace`) and the
// Auto Mask counters. Only this file refers to them. For a version whose executor lacks them, a
// file of the same name replaces it, in which `installExecTrace` returns false, `hasAutoMask` is
// false and `gateCounters` is empty, so the other perf scripts still compile.
//
// ignore_for_file: invalid_use_of_visible_for_testing_member
import 'package:lightkiln/render/graph/v2/doc_executor.dart' show DocRenderExecutor;

/// Installs the trace hooks of the executor, or removes them with null.
///
/// Returns false when the executor of this version does not have them.
bool installExecTrace({
  void Function(int us, String what, String? snapshot)? step,
  void Function(int syncUs, int totalUs, int subs, bool used)? subRuns,
}) {
  DocRenderExecutor.debugStepTrace = step;
  DocRenderExecutor.debugSubRunsTrace = subRuns;
  return true;
}

/// Whether this version has Auto Mask, which takes effect when a brush component has its
/// parameters.
const bool hasAutoMask = true;

/// How often the level for reference colors was read back so far, and for how many points a
/// reference color was taken.
Map<String, int> gateCounters(DocRenderExecutor? ex) => {
  'refLevelReads': ex?.debugRefLevelReads ?? 0,
  'refPoints': ex?.debugRefPoints ?? 0,
};
