import 'package:flutter/foundation.dart';

/// 规范空间 C 的网格怎么来的：方向约定（§3.1.2、spike S4）
///
/// - RAW（[SourceOrientation.libraw]）：LibRaw 默认 `user_flip = -1` 时按 `sizes.flip` 摆正后的
///   输出。[flip] 是 LibRaw 的 flip **位域**（bit0 水平镜像、bit1 垂直镜像、bit2 转置），实际见到
///   0 / 3 / 5 / 6，**不是** EXIF 1–8。解码输出已经是精确旋转后的网格
/// - 标准图（[SourceOrientation.flutterCodec]）：C 就是 `ui.instantiateImageCodec`（Android 上的
///   TIFF 是 package:image）解出的像素网格，**不能**理解成「按 EXIF 摆正」：JPEG / WebP 应用了
///   EXIF 方向，PNG（eXIf）和 TIFF 不应用（S4 ①）。[exif] 只记下文件里的 EXIF Orientation 原值，
///   供诊断（例如带 eXIf 方向的 PNG 在这里是横的、系统相册里是竖的）
@immutable
final class SourceOrientation {
  /// `libraw-default-flip` | `flutter-codec` | 以后的约定（读到不认识的值原样保留）
  final String convention;

  /// LibRaw flip 位域（只有 [libraw] 约定有）
  final int? flip;

  /// 文件里的 EXIF Orientation 原值 1–8（只有 [flutterCodec] 约定有；没有 EXIF 时为 null）
  final int? exif;

  const SourceOrientation._(this.convention, {this.flip, this.exif});

  const SourceOrientation.raw(String convention, {int? flip, int? exif})
    : this._(convention, flip: flip, exif: exif);

  static const librawConvention = 'libraw-default-flip';
  static const flutterCodecConvention = 'flutter-codec';

  /// RAW：LibRaw 默认方向（按 [flip] 摆正）
  const SourceOrientation.libraw(int flip)
    : this._(librawConvention, flip: flip);

  /// 标准图：Flutter 解码器给出的网格（[exif] 是文件里的原值，不代表网格被它摆正过）
  const SourceOrientation.flutterCodec({int? exif})
    : this._(flutterCodecConvention, exif: exif);

  /// 方向约定未知（旧数据、测试）
  static const unknown = SourceOrientation._('unknown');

  bool get isLibraw => convention == librawConvention;
  bool get isFlutterCodec => convention == flutterCodecConvention;

  @override
  bool operator ==(Object other) =>
      other is SourceOrientation &&
      other.convention == convention &&
      other.flip == flip &&
      other.exif == exif;

  @override
  int get hashCode => Object.hash(convention, flip, exif);

  @override
  String toString() =>
      'SourceOrientation($convention${flip != null ? ', flip $flip' : ''}'
      '${exif != null ? ', exif $exif' : ''})';
}

/// 去马赛克质量（LibRaw `user_qual`）。算作源图身份的一部分（§3.5.10）：同一张 RAW 的 PPG 结果
/// 和 AHD 结果是两份不同的源图。网格尺寸相同（S4），所以几何不受影响
abstract final class Demosaic {
  /// `user_qual = 2`，预览解码（`e4pix_decode_preview`）
  static const ppg = 'ppg';

  /// `user_qual = 3`，全尺寸解码（`e4pix_decode_full`）
  static const ahd = 'ahd';
}

/// 产生 C 网格像素的解码器
@immutable
final class SourceDecoder {
  /// `libraw` | `flutter` | `package:image` | 以后的解码器
  final String name;

  /// 解码器版本（LibRaw 的 `LibRaw::version()`；Flutter 拿不到 SDK 版本时为 null）
  final String? version;

  /// 去马赛克质量（[Demosaic] 的常量；标准图为 null）
  final String? demosaic;

  const SourceDecoder(this.name, {this.version, this.demosaic});

  static const unknown = SourceDecoder('unknown');

  const SourceDecoder.libraw(String version, String demosaic)
    : this('libraw', version: version, demosaic: demosaic);

  /// 宽范围的线性 DNG
  const SourceDecoder.wide(String version) : this(_wide, version: version);

  static const _wide = 'wide-dng';

  SourceDecoder withDemosaic(String? demosaic) =>
      SourceDecoder(name, version: version, demosaic: demosaic);

  @override
  bool operator ==(Object other) =>
      other is SourceDecoder &&
      other.name == name &&
      other.version == version &&
      other.demosaic == demosaic;

  @override
  int get hashCode => Object.hash(name, version, demosaic);

  @override
  String toString() =>
      'SourceDecoder($name${version != null ? ' $version' : ''}'
      '${demosaic != null ? '/$demosaic' : ''})';
}

/// 源图描述：规范空间 C 的网格尺寸（S0：非 half-size 解码、按方向约定摆正之后的宽高），
/// 以及它是怎么来的（方向约定、解码器、去马赛克质量）
///
/// 几何只用 [width] / [height]：[GeometryChain] 的相等和指纹只看网格尺寸，方向约定和解码器
/// 不同的两份源图（例如 PPG 与 AHD）几何相同
@immutable
final class SourceInfo {
  final int width;
  final int height;
  final SourceOrientation orientation;
  final SourceDecoder decoder;

  const SourceInfo(
    this.width,
    this.height, {
    this.orientation = SourceOrientation.unknown,
    this.decoder = SourceDecoder.unknown,
  });

  /// 像素是「宽图」：一个像素占左右两个纹素（高 8 位、低 8 位），装得下比白更亮的内容（`core/wide.frag`）
  bool get wide => decoder.name == SourceDecoder._wide;

  /// 网格相同（Q8：sidecar 记录的尺寸与解码结果不符时进入「几何不匹配」）
  bool sameGrid(SourceInfo other) =>
      other.width == width && other.height == height;

  SourceInfo copyWith({
    int? width,
    int? height,
    SourceOrientation? orientation,
    SourceDecoder? decoder,
  }) => SourceInfo(
    width ?? this.width,
    height ?? this.height,
    orientation: orientation ?? this.orientation,
    decoder: decoder ?? this.decoder,
  );

  @override
  bool operator ==(Object other) =>
      other is SourceInfo &&
      other.width == width &&
      other.height == height &&
      other.orientation == orientation &&
      other.decoder == decoder;

  @override
  int get hashCode => Object.hash(width, height, orientation, decoder);

  @override
  String toString() => 'SourceInfo($width×$height, $orientation, $decoder)';
}
