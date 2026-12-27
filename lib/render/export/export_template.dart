import '../../native/raw_bridge.dart';

/// Export file name templates.
///
/// Placeholders, case-sensitive:
///   {name}    original name without extension
///   {seq}     number in a batch export, from 1
///   {seq2}    padded to 2 digits
///   {seq3}    padded to 3 digits
///   {date}    capture date, YYYY-MM-DD, empty without EXIF
///   {time}    capture time, HHmmss
///   {camera}  camera model
///   {iso}     ISO
///   {W}       output width in pixels
///   {H}       output height in pixels
///
/// For example, `{date}_{seq3}` gives `2026-06-02_001`.
class ExportTemplate {
  ExportTemplate._();

  /// Default template: the original name plus `_edited`.
  static const String defaultTemplate = '{name}_edited';

  /// Placeholders that tell photos of a batch apart. Without any of them the names would collide.
  static final RegExp _distinctTokens = RegExp(
    r'\{(name|seq|seq2|seq3|time)\}',
  );

  /// Whether [template] has a placeholder that tells photos apart.
  static bool hasDistinctToken(String template) =>
      _distinctTokens.hasMatch(template);

  /// Returns the file name for [template], sanitized and without extension.
  ///
  /// [seq] counts from 1. Without [metadata], the date, camera and ISO placeholders are empty.
  static String apply({
    required String template,
    required String originalName,
    required int seq,
    RawMetadata? metadata,
    int? outWidth,
    int? outHeight,
  }) {
    final ts = metadata?.timestamp;
    String dateStr = '';
    String timeStr = '';
    if (ts != null) {
      final local = ts.toLocal();
      dateStr =
          '${local.year.toString().padLeft(4, '0')}-'
          '${local.month.toString().padLeft(2, '0')}-'
          '${local.day.toString().padLeft(2, '0')}';
      timeStr =
          '${local.hour.toString().padLeft(2, '0')}'
          '${local.minute.toString().padLeft(2, '0')}'
          '${local.second.toString().padLeft(2, '0')}';
    }

    var result = template
        .replaceAll('{name}', originalName)
        .replaceAll('{seq3}', seq.toString().padLeft(3, '0'))
        .replaceAll('{seq2}', seq.toString().padLeft(2, '0'))
        .replaceAll('{seq}', seq.toString())
        .replaceAll('{date}', dateStr)
        .replaceAll('{time}', timeStr)
        .replaceAll('{camera}', metadata?.cameraModel.trim() ?? '')
        .replaceAll('{iso}', metadata?.iso.toString() ?? '')
        .replaceAll('{W}', outWidth?.toString() ?? '')
        .replaceAll('{H}', outHeight?.toString() ?? '');

    result = sanitize(result);
    // Only placeholders without a value: fall back to the original name.
    if (result.isEmpty) result = sanitize(originalName);
    return result;
  }

  /// Replaces characters that are illegal in file names on any platform with `_`, collapses
  /// repeated underscores and trims whitespace and dots.
  static String sanitize(String s) {
    return s
        .replaceAll(RegExp(r'[/\\:*?"<>|\x00-\x1F]'), '_')
        .replaceAll(RegExp(r'_{2,}'), '_')
        .trim()
        .replaceAll(RegExp(r'^[.\s]+|[.\s]+$'), '');
  }

  /// Removes the extension of a file name.
  static String stripExtension(String filename) {
    final dot = filename.lastIndexOf('.');
    return dot <= 0 ? filename : filename.substring(0, dot);
  }

}
