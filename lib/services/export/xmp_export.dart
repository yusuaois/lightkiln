import '../../core/models/adjustment_params.dart';
import '../../core/models/tone_curve.dart';

/// Writes [AdjustmentParams] as an XMP preset for Lightroom.
class XmpExport {
  XmpExport._();

  /// Tool name written to `x:xmptk`. Older versions wrote blacks with the opposite sign and no such
  /// name, which the import corrects.
  static const toolkit = 'Lightkiln 2';

  static String serialize(AdjustmentParams p) {
    final buf = StringBuffer();
    buf.writeln('<?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?>');
    buf.writeln('<x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="$toolkit">');
    buf.writeln(
      '  <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">',
    );
    buf.write(
      '    <rdf:Description xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"',
    );

    _attr(buf, 'Exposure2012', p.exposure);
    _attr(buf, 'Contrast2012', p.contrast);
    _attr(buf, 'Highlights2012', p.highlights);
    _attr(buf, 'Shadows2012', p.shadows);
    _attr(buf, 'Whites2012', p.whites);
    _attr(buf, 'Blacks2012', p.blacks);
    _attr(buf, 'Temperature', p.temperature.toDouble());
    _attr(buf, 'Tint', p.tint);
    _attr(buf, 'Saturation', p.saturation);
    _attr(buf, 'Vibrance', p.vibrance);
    _attr(buf, 'Sharpness', p.sharpenAmount / 100.0 * 150.0);
    _attr(buf, 'SharpenRadius', p.sharpenRadius);
    _attr(buf, 'LuminanceSmoothing', p.denoiseLuma);
    _attr(buf, 'ColorNoiseReduction', p.denoiseColor);
    if (p.grain.amount > 0.001) {
      _attr(buf, 'GrainAmount', p.grain.amount);
    }

    // HSL
    const adobeColors = [
      'Red',
      'Orange',
      'Yellow',
      'Green',
      'Aqua',
      'Blue',
      'Purple',
      'Magenta',
    ];
    final hsl = p.hsl;
    for (int i = 0; i < 8; i++) {
      if (hsl.hues[i].abs() > 0.01) {
        _attr(buf, 'HueAdjustment${adobeColors[i]}', hsl.hues[i]);
      }
      if (hsl.sats[i].abs() > 0.01) {
        _attr(buf, 'SaturationAdjustment${adobeColors[i]}', hsl.sats[i]);
      }
      if (hsl.lums[i].abs() > 0.01) {
        _attr(buf, 'LuminanceAdjustment${adobeColors[i]}', hsl.lums[i]);
      }
    }

    // Master and RGB curves. Linear ones are left out, since the import assumes linear.
    final curves = {
      'ToneCurvePV2012': p.curves.master,
      'ToneCurvePV2012Red': p.curves.red,
      'ToneCurvePV2012Green': p.curves.green,
      'ToneCurvePV2012Blue': p.curves.blue,
    }..removeWhere((_, c) => c.isIdentity);
    if (curves.isEmpty) {
      buf.writeln('    />');
    } else {
      buf.writeln('>');
      curves.forEach((tag, c) => _curve(buf, tag, c));
      buf.writeln('    </rdf:Description>');
    }
    buf.writeln('  </rdf:RDF>');
    buf.writeln('</x:xmpmeta>');
    buf.writeln('<?xpacket end="w"?>');
    return buf.toString();
  }

  /// Writes an Adobe curve as `<rdf:li>input, output</rdf:li>` with integers 0–255.
  ///
  /// Points are sorted by x. Of points that round to the same x only the first is written.
  static void _curve(StringBuffer buf, String tag, ToneCurve c) {
    buf.writeln('      <crs:$tag>');
    buf.writeln('        <rdf:Seq>');
    int? lastX;
    for (final pt in c.points) {
      final x = (pt.x * 255).round().clamp(0, 255);
      if (x == lastX) continue;
      lastX = x;
      final y = (pt.y * 255).round().clamp(0, 255);
      buf.writeln('          <rdf:li>$x, $y</rdf:li>');
    }
    buf.writeln('        </rdf:Seq>');
    buf.writeln('      </crs:$tag>');
  }

  static void _attr(StringBuffer buf, String key, double value) {
    if (value.abs() < 0.005) return;
    final sign = value >= 0 ? '+' : '';
    buf.write('\n      crs:$key="$sign${value.toStringAsFixed(2)}"');
  }
}
