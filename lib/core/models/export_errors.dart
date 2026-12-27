/// Thrown by an export when the saved edits of a photo cannot be read. The result would be an
/// unedited photo.
class ExportEditsUnreadableException implements Exception {
  const ExportEditsUnreadableException();

  @override
  String toString() => 'ExportEditsUnreadableException';
}

/// Thrown by an export when a LUT is missing from the library or cannot be read.
class LutMissingException implements Exception {
  final String name;
  const LutMissingException(this.name);

  @override
  String toString() => 'LutMissingException: $name';
}
