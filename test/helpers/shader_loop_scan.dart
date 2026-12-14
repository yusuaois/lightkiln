// 扫描 .frag 的循环体里「拿循环偏移的对称函数当条件」的分支（architecture test 用）。
//
// 2304FPN6DC（Adreno 740）的 GPU 编译器会把内层循环里「`abs(d)` / `max(d, -d)` / `d * d` 与 uniform 比较来决定这次迭代
// 做不做」的分支算错，`continue` 和 `if { }` 都一样，不报错（docs/plan/spikes/S13.md）。这里从源码上拦：`for` 的循环体里，
// `if` 的条件同时含 `abs(` / `max(` / 自乘，和循环变量或者由它算出来的局部变量。
//
// 不是 GLSL 的编译器：按记号看，不跟进函数调用（把这样的条件包进一个函数里查不出来），与常量比的也一并报。
import 'dart:io';

/// 一处违例
class LoopBranch {
  final String asset;
  final int line;
  final String code;
  const LoopBranch(this.asset, this.line, this.code);

  @override
  String toString() => '$asset:$line: $code';
}

List<LoopBranch> scanLoopBranchesIn(String asset) => scanLoopBranches(asset, File(asset).readAsStringSync());

String _stripComments(String src) {
  // 保留换行（行号不变）
  final block = RegExp(r'/\*[\s\S]*?\*/');
  var s = src.replaceAllMapped(block, (m) => m.group(0)!.replaceAll(RegExp(r'[^\n]'), ' '));
  s = s.replaceAllMapped(RegExp(r'//[^\n]*'), (m) => ' ' * m.group(0)!.length);
  return s;
}

/// [open] 处的括号（`(` 或 `{`）对应的另一半的位置；没有时为 -1
int _matching(String s, int open) {
  final a = s[open], b = a == '(' ? ')' : '}';
  var depth = 0;
  for (var i = open; i < s.length; i++) {
    if (s[i] == a) depth++;
    if (s[i] == b && --depth == 0) return i;
  }
  return -1;
}

final _symmetric = RegExp(r'\b(?:abs|max)\s*\(');
final _square = RegExp(r'\b([A-Za-z_]\w*(?:\.\w+)?)\s*\*\s*\1\b');
final _assign = RegExp(r'\b([A-Za-z_]\w*)(?:\.\w+)?\s*(?:[-+*/]?=)(?!=)\s*([^;]*);');
final _ident = RegExp(r'[A-Za-z_]\w*');

List<LoopBranch> scanLoopBranches(String asset, String source) {
  final s = _stripComments(source);
  final out = <LoopBranch>[];
  final seen = <int>{};
  int lineOf(int offset) => '\n'.allMatches(s.substring(0, offset)).length + 1;
  for (final m in RegExp(r'\bfor\s*\(').allMatches(s)) {
    final headOpen = m.end - 1;
    final headClose = _matching(s, headOpen);
    if (headClose < 0) continue;
    final head = s.substring(headOpen + 1, headClose);
    final v = RegExp(r'\b(?:int|float)\s+([A-Za-z_]\w*)\s*=').firstMatch(head)?.group(1);
    if (v == null) continue;
    var bodyOpen = headClose + 1;
    while (bodyOpen < s.length && s[bodyOpen].trim().isEmpty) {
      bodyOpen++;
    }
    final int bodyClose;
    if (bodyOpen < s.length && s[bodyOpen] == '{') {
      bodyClose = _matching(s, bodyOpen);
    } else {
      bodyClose = s.indexOf(';', bodyOpen);
    }
    if (bodyClose < 0) continue;
    final body = s.substring(bodyOpen, bodyClose + 1);

    // 由循环变量算出来的局部变量（不分先后，到不动点）
    final derived = <String>{v};
    for (var grew = true; grew;) {
      grew = false;
      for (final a in _assign.allMatches(body)) {
        final lhs = a.group(1)!;
        if (derived.contains(lhs)) continue;
        if (_ident.allMatches(a.group(2)!).any((t) => derived.contains(t.group(0)))) {
          derived.add(lhs);
          grew = true;
        }
      }
    }

    for (final c in RegExp(r'\bif\s*\(').allMatches(body)) {
      final open = c.end - 1;
      final close = _matching(body, open);
      if (close < 0) continue;
      final cond = body.substring(open + 1, close);
      if (!_symmetric.hasMatch(cond) && !_square.hasMatch(cond)) continue;
      if (!_ident.allMatches(cond).any((t) => derived.contains(t.group(0)))) continue;
      final at = bodyOpen + c.start;
      if (!seen.add(at)) continue;
      out.add(LoopBranch(asset, lineOf(at), 'if (${cond.replaceAll(RegExp(r'\s+'), ' ').trim()})'));
    }
  }
  out.sort((a, b) => a.line.compareTo(b.line));
  return out;
}
