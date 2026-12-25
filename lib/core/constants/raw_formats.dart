/// 图片格式定义（RAW + 标准图片）
class RawFormats {
  RawFormats._();

  /// 支持的 RAW 扩展名（小写，含点）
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

  /// 标准图片扩展名
  static const Set<String> standardExtensions = {
    '.jpg',
    '.jpeg',
    '.png',
    '.webp',
    '.bmp',
    '.tiff',
    '.tif',
  };

  /// 无损格式扩展名（RAW + PNG + TIFF + BMP）
  static const Set<String> losslessExtensions = {
    ...extensions, // 所有 RAW
    '.png',
    '.tiff',
    '.tif',
    '.bmp',
  };

  /// 是否为无损格式（RAW/PNG/TIFF/BMP），用于 HDR 等需要保留质量的场景
  static bool isLossless(String path) =>
      losslessExtensions.contains(_ext(path));

  static String _ext(String path) {
    final dot = path.lastIndexOf('.');
    return dot < 0 ? '' : path.substring(dot).toLowerCase();
  }

  /// 给人看的格式名：RAW 不分厂商，一律叫 RAW
  static String nameOf(String path) => isRaw(path)
      ? 'RAW'
      : switch (_ext(path)) {
          '.jpg' || '.jpeg' => 'JPG',
          '.tif' || '.tiff' => 'TIFF',
          '.webp' => 'WebP',
          final ext => ext.replaceFirst('.', '').toUpperCase(),
        };

  /// 是否为支持的 RAW
  static bool isRaw(String path) => extensions.contains(_ext(path));

  /// 是否为标准图片（JPG/PNG…）
  static bool isStandard(String path) =>
      standardExtensions.contains(_ext(path));

  /// 是否为任何受支持的图片（RAW 或标准）
  static bool isSupported(String path) => isRaw(path) || isStandard(path);

  /// 去扩展名的基名（用于 RAW+JPG 同名去重）
  static String baseKey(String path) {
    final slash = path.lastIndexOf(RegExp(r'[/\\]'));
    final name = slash < 0 ? path : path.substring(slash + 1);
    final dot = name.lastIndexOf('.');
    return (dot < 0 ? name : name.substring(0, dot)).toLowerCase();
  }

  /// 能导入的格式，开始页上滚动的那一行：RAW 按厂商的扩展名列，别的按 [nameOf]
  static String get displayList => {
    for (final ext in extensions) ext.substring(1).toUpperCase(),
    for (final ext in standardExtensions) nameOf(ext),
  }.join(' · ');
}
