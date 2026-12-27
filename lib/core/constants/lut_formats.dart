/// LUT file formats.
class LutFormats {
  LutFormats._();

  /// Supported LUT extensions, lowercase and with the dot.
  static const Set<String> extensions = {'.cube', '.vlt'};

  /// Whether [path] is a supported LUT, ignoring case.
  static bool isLut(String path) {
    final dot = path.lastIndexOf('.');
    if (dot < 0) return false;
    return extensions.contains(path.substring(dot).toLowerCase());
  }

  /// Whether [path] is a Panasonic .vlt.
  static bool isVlt(String path) => path.toLowerCase().endsWith('.vlt');
}