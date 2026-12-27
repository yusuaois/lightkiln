// Reads the Lensfun database (XML).

import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';

import 'lens_fit.dart';
import 'lens_match.dart';

/// Reads every .xml file in [dir] in an isolate. Skips damaged ones, and throws when there are
/// files but none can be read.
Future<LensfunData> readLensfunDir(String dir) => Isolate.run(() => _readDir(dir));

LensfunData _readDir(String dir) {
  final folder = Directory(dir);
  final files = [
    if (folder.existsSync())
      for (final f in folder.listSync())
        if (f is File && f.path.endsWith('.xml')) f,
  ]..sort((a, b) => p.basename(a.path).compareTo(p.basename(b.path)));

  final cameras = <LensfunCamera>[];
  final lenses = <LensfunLens>[];
  final compatible = <String, List<String>>{};
  final skipped = <String>[];
  for (final f in files) {
    try {
      final root = XmlDocument.parse(f.readAsStringSync()).rootElement;
      for (final m in root.findElements('mount')) {
        final name = _texts(m, 'name').firstOrNull;
        if (name == null) continue;
        (compatible[name.toLowerCase()] ??= []).addAll([for (final c in _texts(m, 'compat')) c.toLowerCase()]);
      }
      cameras.addAll(root.findElements('camera').map(_camera).nonNulls);
      lenses.addAll(root.findElements('lens').map(_lens).nonNulls);
    } catch (e) {
      skipped.add('${p.basename(f.path)}: $e');
    }
  }
  if (files.isNotEmpty && skipped.length == files.length) {
    throw FileSystemException('no lens database file is readable, the first is ${skipped.first}', dir);
  }
  return LensfunData(cameras: cameras, lenses: lenses, compatibleMounts: compatible, skipped: skipped);
}

LensfunCamera? _camera(XmlElement e) {
  final models = _texts(e, 'model');
  if (models.isEmpty) return null;
  return LensfunCamera(
    makers: _texts(e, 'maker'),
    models: models,
    mount: _texts(e, 'mount').firstOrNull ?? '',
    crop: _crop(e),
  );
}

LensfunLens? _lens(XmlElement e) {
  final models = _texts(e, 'model');
  if (models.isEmpty) return null;
  final focal = e.findElements('focal').firstOrNull, aperture = e.findElements('aperture').firstOrNull;
  double written(XmlElement? x, String limit) {
    final value = _attr(x, 'value');
    return value > 0 ? value : _attr(x, limit);
  }

  final calibrations = e.findElements('calibration').toList();
  Iterable<XmlElement> all(String tag) => calibrations.expand((c) => c.findElements(tag));
  return LensfunLens(
    makers: _texts(e, 'maker'),
    models: models,
    mounts: _texts(e, 'mount'),
    crop: _crop(e),
    aspect: _aspect(_texts(e, 'aspect-ratio').firstOrNull),
    written: (
      minFocal: written(focal, 'min'),
      maxFocal: written(focal, 'max'),
      aperture: written(aperture, 'min'),
    ),
    distortion: [...all('distortion').map(_distortion).nonNulls],
    tca: [...all('tca').map(_tca).nonNulls],
    vignetting: [...all('vignetting').map(_vignetting).nonNulls],
  );
}

/// Null for unknown models, which are skipped.
FocalCalibration? _distortion(XmlElement e) {
  double k(String name) => _attr(e, name);
  return switch (e.getAttribute('model')) {
    'ptlens' => FocalCalibration(FocalModel.ptlens, k('focal'), [k('a'), k('b'), k('c')]),
    'poly3' => FocalCalibration(FocalModel.poly3, k('focal'), [k('k1')]),
    'poly5' => FocalCalibration(FocalModel.poly5, k('focal'), [k('k1'), k('k2')]),
    _ => null,
  };
}

FocalCalibration? _tca(XmlElement e) {
  double k(String name) => _attr(e, name);
  return switch (e.getAttribute('model')) {
    'linear' => FocalCalibration(FocalModel.tcaLinear, k('focal'), [_attr(e, 'kr', 1), _attr(e, 'kb', 1), 0, 0, 0, 0]),
    'poly3' => FocalCalibration(FocalModel.tcaPoly3, k('focal'), [
      _attr(e, 'vr', 1),
      _attr(e, 'vb', 1),
      k('cr'),
      k('cb'),
      k('br'),
      k('bb'),
    ]),
    _ => null,
  };
}

VignettingCalibration? _vignetting(XmlElement e) {
  if (e.getAttribute('model') != 'pa') return null;
  double k(String name) => _attr(e, name);
  return VignettingCalibration(k('focal'), k('aperture'), _attr(e, 'distance', 1000), [k('k1'), k('k2'), k('k3')]);
}

List<String> _texts(XmlElement e, String tag) => [
  for (final x in e.findElements(tag))
    if (x.innerText.trim() case final s when s.isNotEmpty) s,
];

double _attr(XmlElement? e, String name, [double fallback = 0]) =>
    double.tryParse(e?.getAttribute(name)?.trim() ?? '') ?? fallback;

double _crop(XmlElement e) {
  final v = double.tryParse(_texts(e, 'cropfactor').firstOrNull ?? '') ?? 1;
  return v > 0 ? v : 1;
}

/// "4:3" or a number. 3:2 when missing.
double _aspect(String? s) {
  final parts = [for (final x in (s ?? '').split(':')) double.tryParse(x.trim()) ?? 0];
  final v = parts.length == 2 && parts[1] > 0 ? parts[0] / parts[1] : parts.first;
  return v > 0 ? v : 1.5;
}
