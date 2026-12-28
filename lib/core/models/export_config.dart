import 'package:flutter/foundation.dart';

import '../../render/export/exporter.dart';
import 'watermark_config.dart';

/// Settings shared by one export batch, as they were when it was queued.
@immutable
class ExportConfig {
  final ExportFormat format;
  final int jpegQuality;
  final String filenameTemplate;

  /// Null adds the photos to the photo library of the system.
  final String? outputDir;
  final bool writeExif;

  /// Watermark border to add, null when off.
  final WatermarkConfig? watermark;

  const ExportConfig({
    required this.format,
    required this.jpegQuality,
    required this.filenameTemplate,
    required this.outputDir,
    required this.writeExif,
    this.watermark,
  });
}
