/// Formats a reading with [digits] decimals: "-" for negative values, "+" for positive ones with
/// [plus], no sign for a value rounded to 0.
String signedText(double v, int digits, {bool plus = false}) {
  final text = v.abs().toStringAsFixed(digits);
  if (double.parse(text) == 0) return text;
  return '${v < 0 ? '-' : (plus ? '+' : '')}$text';
}
