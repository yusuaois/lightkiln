import 'package:easy_localization/easy_localization.dart';
import 'package:xml/xml.dart';

import '../../core/models/adjustment_params.dart';
import '../../core/models/hsl_bands.dart';
import '../../core/models/rgb_curves.dart';
import '../../core/models/tone_curve.dart';

/// Corrections that belong to one photo rather than to a look. Setting one field sets the whole
/// group.
enum PhotoCorrection {
  exposure,

  /// Temperature and tint.
  whiteBalance,

  /// Amount and radius.
  sharpen,

  /// Luma and color.
  denoise,
}

/// Imports XMP of Camera Raw and Lightroom: maps crs: fields to [AdjustmentParams].
///
/// Only values are transferred. The pipelines differ, so the same values look different and usually
/// need adjusting.
class XmpImport {
  XmpImport._();

  /// Parses XMP text and applies the fields found to [base].
  ///
  /// Returns the parameters, the names of the fields and whether a white balance was left out.
  /// Throws [FormatException] when parsing fails. Applying a preset replaces only the fields mapped
  /// here (Preset.applyTo): update both together.
  static (AdjustmentParams, List<String>, bool) parse(
    String xmpContent,
    AdjustmentParams base,
  ) {
    final (params, hit, _, whiteBalanceSkipped) = _parse(xmpContent, base);
    return (params, hit, whiteBalanceSkipped);
  }

  /// Parses XMP as a preset: missing fields are neutral. Also returns which corrections are set.
  ///
  /// Files saved by Lightkiln count as setting all four, because it does not write zero values.
  static (AdjustmentParams, Set<PhotoCorrection>) parsePreset(String xmpContent) {
    final (params, _, written, _) = _parse(xmpContent, AdjustmentParams.neutral);
    return (params, written);
  }

  static (AdjustmentParams, List<String>, Set<PhotoCorrection>, bool) _parse(
    String xmpContent,
    AdjustmentParams base,
  ) {
    final cleaned = _sanitizeXmp(xmpContent);
    final XmlDocument doc;
    try {
      doc = XmlDocument.parse(cleaned);
    } on XmlException catch (e) {
      throw FormatException(tr('xmpImportFailed', args: [e.message]));
    }
    final values = _extractCrsValues(doc);
    final curveHit = _parseCurves(doc, base);
    if (values.isEmpty && curveHit == null) {
      throw FormatException(tr('xmpNoFields'));
    }

    // Lightroom writes temperature and tint as absolute values in camera color, together with
    // WhiteBalance. They do not fit the relative values here, so they are not read.
    final whiteBalance = values['WhiteBalance'];
    if (whiteBalance != null) {
      values
        ..remove('Temperature')
        ..remove('Tint');
    }

    final hit = <String>[];
    final written = {if (_isOwnExport(xmpContent, doc)) ...PhotoCorrection.values};
    var p = base;

    // EV, −5 to +5.
    final exposure = _d(values, 'Exposure2012');
    if (exposure != null) {
      p = p.copyWith(exposure: exposure.clamp(-5.0, 5.0));
      hit.add(tr('exposure'));
      written.add(PhotoCorrection.exposure);
    }

    // −100 to 100.
    final contrast = _d(values, 'Contrast2012');
    if (contrast != null) {
      p = p.copyWith(contrast: contrast.clamp(-100.0, 100.0));
      hit.add(tr('contrast'));
    }

    final highlights = _d(values, 'Highlights2012');
    if (highlights != null) {
      p = p.copyWith(highlights: highlights.clamp(-100.0, 100.0));
      hit.add(tr('highlight'));
    }

    final shadows = _d(values, 'Shadows2012');
    if (shadows != null) {
      p = p.copyWith(shadows: shadows.clamp(-100.0, 100.0));
      hit.add(tr('shadow'));
    }

    final whites = _d(values, 'Whites2012');
    if (whites != null) {
      p = p.copyWith(whites: whites.clamp(-100.0, 100.0));
      hit.add(tr('white'));
    }

    var blacks = _d(values, 'Blacks2012');
    if (blacks != null) {
      if (blacks != 0 && _isLegacyExport(xmpContent, doc)) blacks = -blacks;
      p = p.copyWith(blacks: blacks.clamp(-100.0, 100.0));
      hit.add(tr('black'));
    }

    // Kelvin.
    final temp = _d(values, 'Temperature');
    if (temp != null && temp >= 1000 && temp <= 50000) {
      p = p.copyWith(temperature: temp.round().clamp(2000, 12000));
      hit.add(tr('whiteBalance'));
      written.add(PhotoCorrection.whiteBalance);
    }

    final tint = _d(values, 'Tint');
    if (tint != null) {
      p = p.copyWith(tint: tint.clamp(-100.0, 100.0));
      hit.add(tr('tint'));
      written.add(PhotoCorrection.whiteBalance);
    }

    final saturation = _d(values, 'Saturation');
    if (saturation != null) {
      p = p.copyWith(saturation: saturation.clamp(-100.0, 100.0));
      hit.add(tr('saturation'));
    }

    final vibrance = _d(values, 'Vibrance');
    if (vibrance != null) {
      p = p.copyWith(vibrance: vibrance.clamp(-100.0, 100.0));
      hit.add(tr('vibrance'));
    }

    // Adobe 0–150 → 0–100.
    final sharpness = _d(values, 'Sharpness');
    if (sharpness != null) {
      p = p.copyWith(
        sharpenAmount: (sharpness / 150.0 * 100.0).clamp(0.0, 100.0),
      );
      hit.add(tr('sharpenAmount'));
      written.add(PhotoCorrection.sharpen);
    }

    // 0.5–3.0 in both.
    final sharpenRadius = _d(values, 'SharpenRadius');
    if (sharpenRadius != null) {
      p = p.copyWith(sharpenRadius: sharpenRadius.clamp(0.5, 3.0));
      hit.add(tr('sharpenRadius'));
      written.add(PhotoCorrection.sharpen);
    }

    // 0–100.
    final lumaNr = _d(values, 'LuminanceSmoothing');
    if (lumaNr != null) {
      p = p.copyWith(denoiseLuma: lumaNr.clamp(0.0, 100.0));
      hit.add(tr('denoiseLuma'));
      written.add(PhotoCorrection.denoise);
    }

    // 0–100.
    final colorNr = _d(values, 'ColorNoiseReduction');
    if (colorNr != null) {
      p = p.copyWith(denoiseColor: colorNr.clamp(0.0, 100.0));
      hit.add(tr('denoiseColor'));
      written.add(PhotoCorrection.denoise);
    }

    final hues = List<double>.from(base.hsl.hues);
    final sats = List<double>.from(base.hsl.sats);
    final lums = List<double>.from(base.hsl.lums);
    bool hslHit = false;
    for (int i = 0; i < HslBand.values.length; i++) {
      final band = HslBand.values[i];
      final adobeColor = band.adobeName;

      final h = _d(values, 'HueAdjustment$adobeColor');
      final s = _d(values, 'SaturationAdjustment$adobeColor');
      final l = _d(values, 'LuminanceAdjustment$adobeColor');
      if (h != null) {
        hues[i] = h.clamp(-100.0, 100.0);
        hslHit = true;
      }
      if (s != null) {
        sats[i] = s.clamp(-100.0, 100.0);
        hslHit = true;
      }
      if (l != null) {
        lums[i] = l.clamp(-100.0, 100.0);
        hslHit = true;
      }
    }
    if (hslHit) {
      p = p.copyWith(
        hsl: HslBands(hues: hues, sats: sats, lums: lums),
      );
      hit.add('HSL');
    }

    if (curveHit != null) {
      p = p.copyWith(curves: curveHit);
      hit.add(tr('curve'));
    }

    final grain = _d(values, 'GrainAmount');
    if (grain != null) {
      p = p.copyWith(
        grain: base.grain.copyWith(amount: grain.clamp(0.0, 100.0)),
      );
      hit.add(tr('grain'));
    }

    return (p, hit, written, whiteBalance != null && whiteBalance != 'As Shot');
  }

  /// Collects all fields of the crs: namespace, name without prefix → text.
  ///
  /// Accepts both forms:
  /// 1. attributes of rdf:Description: `crs:Exposure2012="+1.00"`
  /// 2. child elements: `<crs:Exposure2012>+1.00</crs:Exposure2012>`
  static Map<String, String> _extractCrsValues(XmlDocument doc) {
    final out = <String, String>{};

    for (final el in doc.descendants.whereType<XmlElement>()) {
      // Attributes.
      for (final attr in el.attributes) {
        final name = attr.name;
        if (name.prefix == 'crs') {
          out[name.local] = attr.value.trim();
        }
      }
      // Elements with plain text and without children.
      if (el.name.prefix == 'crs') {
        final childElements = el.children.whereType<XmlElement>();
        if (childElements.isEmpty) {
          final text = el.innerText.trim();
          if (text.isNotEmpty) {
            out.putIfAbsent(el.name.local, () => text);
          }
        }
      }
    }
    return out;
  }

  /// Reads a number. Adobe often writes a plus sign, as in "+1.00".
  static double? _d(Map<String, String> values, String key) {
    final raw = values[key];
    if (raw == null) return null;
    return double.tryParse(raw.replaceAll('+', '').trim());
  }

  /// Whether this app saved the file: now with its tool name, formerly see [_isLegacyExport].
  static bool _isOwnExport(String content, XmlDocument doc) =>
      doc.descendantElements.any(
        (node) => node.name.qualified == 'x:xmpmeta' && _ownTool.hasMatch(node.getAttribute('x:xmptk') ?? ''),
      ) ||
      _isLegacyExport(content, doc);

  /// Matches the tool name that `XmpExport` writes, also with the former name of the app.
  static final _ownTool = RegExp(r'^(Lightkiln|e4pix) ');

  /// Whether e4pix 2.10.1 or older wrote the file, with blacks in the opposite direction to
  /// Lightroom.
  ///
  /// Such files always have this xpacket line, and no tool name, `rdf:about` or curves.
  static bool _isLegacyExport(String content, XmlDocument doc) {
    final text = content.startsWith('\uFEFF') ? content.substring(1) : content;
    if (!text.trim().startsWith('<?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?>')) return false;
    for (final node in doc.descendantElements) {
      final name = node.name;
      if (name.qualified == 'x:xmpmeta' && node.getAttribute('x:xmptk') != null) return false;
      if (name.qualified == 'rdf:Description' && node.getAttribute('rdf:about') != null) return false;
      if (name.local.startsWith('ToneCurvePV2012')) return false;
      if (node.attributes.any((a) => a.name.local.startsWith('ToneCurvePV2012'))) return false;
    }
    return true;
  }

  /// Cleans XMP text for XmlDocument.parse.
  ///
  /// Removes the BOM and surrounding whitespace, and keeps only the x:xmpmeta element of an
  /// <?xpacket?>, whose padding can cause trouble.
  static String _sanitizeXmp(String s) {
    var out = s;
    if (out.isNotEmpty && out.codeUnitAt(0) == 0xFEFF) {
      out = out.substring(1);
    }
    out = out.trim();

    final start = out.indexOf('<x:xmpmeta');
    final endTag = '</x:xmpmeta>';
    final endIdx = out.lastIndexOf(endTag);
    if (start >= 0 && endIdx > start) {
      out = out.substring(start, endIdx + endTag.length);
    } else {
      // Without xmpmeta, use rdf:RDF, the root of some sidecars.
      final rdfStart = out.indexOf('<rdf:RDF');
      final rdfEnd = out.lastIndexOf('</rdf:RDF>');
      if (rdfStart >= 0 && rdfEnd > rdfStart) {
        out = out.substring(rdfStart, rdfEnd + '</rdf:RDF>'.length);
      }
    }
    return out;
  }

  /// Parses the ToneCurvePV2012 curves. Null when there are none.
  static RgbCurves? _parseCurves(XmlDocument doc, AdjustmentParams base) {
    final master = _parseOneCurve(doc, 'ToneCurvePV2012');
    final red = _parseOneCurve(doc, 'ToneCurvePV2012Red');
    final green = _parseOneCurve(doc, 'ToneCurvePV2012Green');
    final blue = _parseOneCurve(doc, 'ToneCurvePV2012Blue');
    if (master == null && red == null && green == null && blue == null) {
      return null;
    }
    return base.curves.copyWith(
      master: master,
      red: red,
      green: green,
      blue: blue,
    );
  }

  /// Parses one curve to normalized points. Null when it is missing or linear.
  static ToneCurve? _parseOneCurve(XmlDocument doc, String tagLocal) {
    XmlElement? curveEl;
    for (final el in doc.descendants.whereType<XmlElement>()) {
      if (el.name.prefix == 'crs' && el.name.local == tagLocal) {
        curveEl = el;
        break;
      }
    }
    if (curveEl == null) return null;

    final points = <Offset2>[];
    for (final li in curveEl.descendants.whereType<XmlElement>()) {
      if (li.name.local == 'li') {
        final text = li.innerText.trim(); // "128, 140"
        final parts = text.split(',');
        if (parts.length == 2) {
          final inV = double.tryParse(parts[0].trim());
          final outV = double.tryParse(parts[1].trim());
          if (inV != null && outV != null) {
            points.add(
              Offset2(
                (inV / 255.0).clamp(0.0, 1.0),
                (outV / 255.0).clamp(0.0, 1.0),
              ),
            );
          }
        }
      }
    }
    if (points.length < 2) return null;
    // Make sure x increases.
    points.sort((a, b) => a.x.compareTo(b.x));
    // Two points on the diagonal are linear: no adjustment.
    if (points.length == 2 &&
        (points[0].x - 0).abs() < 0.01 &&
        (points[0].y - 0).abs() < 0.01 &&
        (points[1].x - 1).abs() < 0.01 &&
        (points[1].y - 1).abs() < 0.01) {
      return null;
    }
    return ToneCurve(points);
  }
}
