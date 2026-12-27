import 'package:flutter/foundation.dart';

/// How the grid of canonical space came about.
///
/// - RAW ([SourceOrientation.libraw]): the LibRaw output, already turned by `sizes.flip`. [flip] is
///   a LibRaw bit field (bit 0 mirrors horizontally, bit 1 vertically, bit 2 transposes), not an
///   EXIF value.
/// - Standard images ([SourceOrientation.flutterCodec]): the pixel grid as decoded by
///   `ui.instantiateImageCodec`, or package:image for TIFF on Android. EXIF orientation is applied
///   for JPEG and WebP, but not for PNG (eXIf) and TIFF. [exif] only records the value in the file.
@immutable
final class SourceOrientation {
  /// `libraw-default-flip`, `flutter-codec` or a later convention. Unknown values are kept
  /// verbatim.
  final String convention;

  /// LibRaw flip bit field, only for [libraw].
  final int? flip;

  /// EXIF orientation 1–8 in the file, only for [flutterCodec]. Null without EXIF.
  final int? exif;

  const SourceOrientation._(this.convention, {this.flip, this.exif});

  const SourceOrientation.raw(String convention, {int? flip, int? exif})
    : this._(convention, flip: flip, exif: exif);

  static const librawConvention = 'libraw-default-flip';
  static const flutterCodecConvention = 'flutter-codec';

  /// RAW in the default orientation of LibRaw, turned by [flip].
  const SourceOrientation.libraw(int flip)
    : this._(librawConvention, flip: flip);

  /// Standard image on the grid given by the Flutter decoder. [exif] does not mean that it was
  /// applied.
  const SourceOrientation.flutterCodec({int? exif})
    : this._(flutterCodecConvention, exif: exif);

  /// Unknown convention: old data and tests.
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

/// Demosaic quality (`user_qual` of LibRaw), part of the source identity: PPG and AHD results of
/// one RAW are different source images. The grid is the same, so geometry is not affected.
abstract final class Demosaic {
  /// `user_qual = 2`, for previews (`lightkiln_decode_preview`).
  static const ppg = 'ppg';

  /// `user_qual = 3`, for full-size decoding (`lightkiln_decode_full`).
  static const ahd = 'ahd';
}

/// Decoder that produced the pixels of the canonical grid.
@immutable
final class SourceDecoder {
  /// `libraw`, `flutter`, `package:image` or a later decoder.
  final String name;

  /// Version of the decoder (`LibRaw::version()`). Null when unknown, as for the Flutter SDK.
  final String? version;

  /// Demosaic quality, a constant of [Demosaic]. Null for standard images.
  final String? demosaic;

  const SourceDecoder(this.name, {this.version, this.demosaic});

  static const unknown = SourceDecoder('unknown');

  const SourceDecoder.libraw(String version, String demosaic)
    : this('libraw', version: version, demosaic: demosaic);

  /// Linear DNG with a wide range.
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

/// Describes the source image: the size of the canonical grid (full decode, oriented) and its
/// origin.
///
/// Geometry uses only [width] and [height], so sources that differ only in convention or decoder
/// have equal geometry.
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

  /// Whether this is a wide-range photo.
  ///
  /// Each pixel takes two texels side by side (high and low 8 bits) and can be brighter than white
  /// (`core/wide.frag`).
  bool get wide => decoder.name == SourceDecoder._wide;

  /// Whether the grids are equal. When the size in a sidecar differs from the decoded one, the
  /// geometry does not match.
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
