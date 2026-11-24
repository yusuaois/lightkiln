import 'package:flutter/foundation.dart';

final Stopwatch _clock = Stopwatch()..start();

/// 测试用：代替真的时钟
@visibleForTesting
Duration Function()? debugMonotonicNow;

/// 单调时钟：从进程里第一次用到它起过了多久。
///
/// 量「过了多久」「到没到点」用它，不用 `DateTime.now()`：系统时间会被改（用户调时间、时区、NTP 往回校），
/// 按墙上时钟记下的「到某一刻之前都等着」「上一次是什么时候」在时间往回调之后会一直成立——调度器让位的宽限期
/// 从 40 ms 变成调回去的那么久，低优先级的渲染全被挡住（阶段 6 审查的收尾，第 14 项 b）
Duration monotonicNow() => debugMonotonicNow?.call() ?? _clock.elapsed;
