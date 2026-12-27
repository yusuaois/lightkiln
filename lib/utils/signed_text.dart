/// 界面上的读数，[digits] 位小数。负的带「-」，[plus] 时正的带「+」，舍入之后是 0 的都不带
String signedText(double v, int digits, {bool plus = false}) {
  final text = v.abs().toStringAsFixed(digits);
  if (double.parse(text) == 0) return text;
  return '${v < 0 ? '-' : (plus ? '+' : '')}$text';
}
