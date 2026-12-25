/// 导出时：照片存过的编辑读不出来。照着导出的话，得到的是一张没有编辑的图
class ExportEditsUnreadableException implements Exception {
  const ExportEditsUnreadableException();

  @override
  String toString() => 'ExportEditsUnreadableException';
}

/// 导出时：用到的 LUT 不在库里，或者读不出
class LutMissingException implements Exception {
  final String name;
  const LutMissingException(this.name);

  @override
  String toString() => 'LutMissingException: $name';
}
