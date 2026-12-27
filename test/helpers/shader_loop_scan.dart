// Finds branches inside the loops of a .frag whose condition is a symmetric function of the loop
// offset.
//
// The GPU compiler of some phones miscompiles an inner loop that decides whether an iteration runs
// by comparing `abs(d)`, `max(d, -d)` or `d * d` with a uniform, silently, both with `continue` and
// with `if { }`. This scan reports every `if` in a `for` body whose condition contains `abs(`,
// `max(` or a self-product together with the loop variable or a local variable derived from it.
//
// It works on tokens and is not a GLSL compiler: it does not follow function calls, so it misses a
// condition wrapped in a function, and it also reports comparisons with constants.
import 'dart:io';

/// One violation.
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
  // Keep line breaks so that line numbers stay valid.
  final block = RegExp(r'/\*[\s\S]*?\*/');
  var s = src.replaceAllMapped(block, (m) => m.group(0)!.replaceAll(RegExp(r'[^\n]'), ' '));
  s = s.replaceAllMapped(RegExp(r'//[^\n]*'), (m) => ' ' * m.group(0)!.length);
  return s;
}

/// Position of the bracket that matches the one at [open] (`(` or `{`), or -1.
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

    // Local variables derived from the loop variable, in any order, up to a fixed point.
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
