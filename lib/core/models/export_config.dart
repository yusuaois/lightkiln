import 'package:flutter/foundation.dart';

import '../../render/export/exporter.dart';
import 'watermark_config.dart';

/// 一次导出（一个批次）共享的配置，都是入队那一刻的：之后再改设置，排着队的不跟着变
@immutable
class ExportConfig {
  final ExportFormat format;
  final int jpegQuality;
  final String filenameTemplate;
  final String outputDir;
  final bool writeExif;

  /// 要加的水印边框；没有开时为 null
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
