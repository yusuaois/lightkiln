/// Image formats: RAW and standard ones.
class RawFormats {
  RawFormats._();

  /// Supported RAW extensions, lowercase and with the dot.
  static const Set<String> extensions = {
    '.arw',
    '.cr2',
    '.cr3',
    '.nef',
    '.nrw',
    '.raf',
    '.dng',
    '.orf',
    '.rw2',
    '.pef',
    '.srw',
    '.rwl',
  };

  /// Extensions of standard images.
  static const Set<String> standardExtensions = {
    '.jpg',
    '.jpeg',
    '.png',
    '.webp',
    '.bmp',
    '.tiff',
    '.tif',
  };

  /// Extensions of lossless formats: RAW, PNG, TIFF, BMP.
  static const Set<String> losslessExtensions = {
    ...extensions,
    '.png',
    '.tiff',
    '.tif',
    '.bmp',
  };

  /// Whether [path] has a lossless format. Used where quality must be kept, such as HDR.
  static bool isLossless(String path) =>
      losslessExtensions.contains(_ext(path));

  static String _ext(String path) {
    final dot = path.lastIndexOf('.');
    return dot < 0 ? '' : path.substring(dot).toLowerCase();
  }

  /// Format name shown to the user. All RAW formats are called RAW.
  static String nameOf(String path) => isRaw(path)
      ? 'RAW'
      : switch (_ext(path)) {
          '.jpg' || '.jpeg' => 'JPG',
          '.tif' || '.tiff' => 'TIFF',
          '.webp' => 'WebP',
          final ext => ext.replaceFirst('.', '').toUpperCase(),
        };

  /// Whether [path] is a supported RAW file.
  static bool isRaw(String path) => extensions.contains(_ext(path));

  /// Whether [path] is a standard image such as JPG or PNG.
  static bool isStandard(String path) =>
      standardExtensions.contains(_ext(path));

  /// Whether [path] is any supported image.
  static bool isSupported(String path) => isRaw(path) || isStandard(path);

  /// File path without its extension, used to pair RAW and JPG files.
  static String baseKey(String path) {
    final slash = path.lastIndexOf(RegExp(r'[/\\]'));
    final name = slash < 0 ? path : path.substring(slash + 1);
    final dot = name.lastIndexOf('.');
    return (dot < 0 ? name : name.substring(0, dot)).toLowerCase();
  }

  /// Importable formats, for the start page. A line breaks only after a dot.
  ///
  /// RAW formats are listed by extension, the others by [nameOf].
  static String get displayList => {
    for (final ext in extensions) ext.substring(1).toUpperCase(),
    for (final ext in standardExtensions) nameOf(ext),
  }.join('\u00A0· ');
}
