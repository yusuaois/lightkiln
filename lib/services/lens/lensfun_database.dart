// Lens database: lens correction from the camera, lens, focal length and aperture of a photo.

import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/models/lens_correction_params.dart';
import '../app/assets_init.dart';
import 'lens_fit.dart';
import 'lens_match.dart';
import 'lensfun_update_service.dart';
import 'lensfun_xml.dart';

/// The correction found by "Auto".
@immutable
final class LensAutoCorrection {
  /// Name of the lens in the database.
  final String lens;
  final LensCorrectionParams params;

  const LensAutoCorrection(this.lens, this.params);
}

/// The lens database. Loaded on first use and then kept.
class LensfunDatabase {
  final Future<String> Function() _dir;
  final Future<LensfunData> Function(String dir) _read;

  LensfunDatabase._(this._dir, this._read);

  static final LensfunDatabase _app = LensfunDatabase._(() async {
    await _app.ensureReleased();
    return _lensfunDir();
  }, readLensfunDir);

  static LensfunDatabase get instance => debugOverride ?? _app;

  /// Test hook: replaced by a [LensfunDatabase.forTest].
  @visibleForTesting
  static LensfunDatabase? debugOverride;

  /// For tests: reads [dir] directly, without releasing the bundled database.
  @visibleForTesting
  LensfunDatabase.forTest(String dir, {Future<LensfunData> Function(String dir) read = readLensfunDir})
    : this._(() async => dir, read);

  Future<LensfunData>? _loading;

  /// The loaded database. Concurrent calls share one load. A failed load, or one without lenses, is
  /// not kept, so the next call tries again.
  Future<LensfunData> load() {
    final known = _loading;
    if (known != null) return known;
    final started = _start();
    _loading = started;
    void forget() {
      // After an invalidation another load may have started: do not clear that one.
      if (identical(_loading, started)) _loading = null;
    }

    started.then((d) {
      if (d.lenses.isEmpty) forget();
    }, onError: (Object _) => forget());
    return started;
  }

  Future<LensfunData> _start() async {
    final data = await _read(await _dir());
    for (final s in data.skipped) {
      debugPrint('[LensfunDB] Skipped $s');
    }
    return data;
  }

  /// The files have changed: read them again on next use.
  void invalidate() => _loading = null;

  /// See [autoLensCorrection]. Throws when the database cannot be read.
  Future<LensAutoCorrection?> auto({
    required String cameraMake,
    required String cameraModel,
    required List<String> lensNames,
    required double focalLength,
    required double aperture,
    required int width,
    required int height,
  }) async {
    final data = await load();
    final found = autoLensCorrection(
      data,
      cameraMake: cameraMake,
      cameraModel: cameraModel,
      lensNames: lensNames,
      focalLength: focalLength,
      aperture: aperture,
      width: width,
      height: height,
    );
    final result = switch (found) {
      LensAutoCorrection(:final lens, :final params) => [
        'found "$lens"',
        if (params.distortionEnabled) 'distortion',
        if (params.enabled) 'lateral CA',
        if (params.vignettingEnabled) 'vignetting',
      ].join(', '),
      null when findLensfunCamera(data, cameraMake, cameraModel) == null => 'the camera is not in the database',
      null => 'no profile of the lens for this camera',
    };
    final names = lensNames.where((name) => name.trim().isNotEmpty).join(' / ');
    debugPrint(
      '[LensfunDB] ${names.isEmpty ? 'no lens name' : names} at $focalLength mm, f/$aperture on '
      '$cameraMake $cameraModel: $result',
    );
    return found;
  }

  Future<void>? _released;

  /// Copies the bundled database to a writable folder on first start and after an upgrade.
  ///
  /// Runs once per process. Loading and the update check wait for it, so they never write the same
  /// files at the same time.
  Future<void> ensureReleased() => _released ??= () async {
    try {
      await releaseBundled(await _lensfunDir());
    } catch (_) {
      _released = null;
      rethrow;
    }
  }();

  /// Puts the bundled database into [dir].
  ///
  /// The folder then no longer holds the downloaded one, so its version record is cleared and the
  /// next update check downloads it again.
  @visibleForTesting
  static Future<ReleaseResult> releaseBundled(String dir) => AssetsInit.releaseIfNeeded(
    namespace: 'lensfun',
    assetPrefix: 'assets/lensfun/data/db/',
    fileExtension: '.xml',
    targetDirPath: dir,
    owner: AssetsOwner.app,
    onReleased: LensfunUpdateService.clearLocalSha,
  );

  static Future<String> _lensfunDir() async {
    final base = await getApplicationSupportDirectory();
    return p.join(base.path, 'lensfun');
  }
}

/// Correction for the lens of a photo. Null without this camera, this lens or any usable
/// calibration in the database.
///
/// [lensNames] are tried in order. Focal length and aperture are 0 when unknown. Of [width] and
/// [height] only the ratio matters. A quantity without calibration stays off and neutral.
LensAutoCorrection? autoLensCorrection(
  LensfunData data, {
  required String cameraMake,
  required String cameraModel,
  required List<String> lensNames,
  required double focalLength,
  required double aperture,
  required int width,
  required int height,
}) {
  final camera = findLensfunCamera(data, cameraMake, cameraModel);
  if (camera == null) return null;
  final lens = findLensfunLens(data, camera, lensNames, focalLength);
  if (lens == null) return null;
  final focal = focalLength > 0 ? focalLength : lens.minFocal;
  LensfunLens? closest(bool Function(LensfunLens) has) => closestCalibrated(data, camera, lens, focal, has);
  // Half the diagonal of the photo in calibration units (half the short side = 1).
  double corner(LensfunLens l) => math.sqrt(l.aspect * l.aspect + 1) * l.crop / camera.crop;

  DistortionFit? distortion;
  final withDistortion = closest((l) => l.distortion.isNotEmpty);
  if (withDistortion != null) {
    distortion = fitDistortion(
      interpolateFocal(withDistortion.distortion, focal)!,
      corner: corner(withDistortion),
      aspect: math.max(width, height) / math.min(width, height),
    );
  }
  (double, double)? ca;
  final withTca = closest((l) => l.tca.isNotEmpty);
  if (withTca != null) {
    final (red, blue) = averageTca(interpolateFocal(withTca.tca, focal, plain: 2)!, corner(withTca));
    // Real values are within 0.998–1.002; far from that they are typos.
    if ((red - 1).abs() < 0.2 && (blue - 1).abs() < 0.2) ca = (red, blue);
  }
  List<double>? vignetting;
  final withVignetting = closest((l) => l.vignetting.isNotEmpty);
  if (withVignetting != null) {
    final k = interpolateVignetting(
      withVignetting.vignetting,
      focal,
      aperture,
      focalSpan: withVignetting.maxFocal - withVignetting.minFocal,
    );
    if (k != null) {
      final fitted = fitVignetting(
        k,
        corner: withVignetting.crop / camera.crop,
        lensK: distortion?.k ?? const [0, 0, 0, 0, 0],
      );
      if (fitted.every((v) => v.isFinite)) vignetting = fitted;
    }
  }
  if (distortion == null && ca == null && vignetting == null) return null;

  final k = distortion?.k, v = vignetting;
  return LensAutoCorrection(
    lens.models.first,
    LensCorrectionParams(
      enabled: ca != null,
      caRed: ca?.$1 ?? 1,
      caBlue: ca?.$2 ?? 1,
      distortionEnabled: k != null,
      distortionK1: k?[0] ?? 0,
      distortionK2: k?[1] ?? 0,
      distortionK3: k?[2] ?? 0,
      distortionK4: k?[3] ?? 0,
      distortionK5: k?[4] ?? 0,
      distortionScale: distortion?.scale ?? 1,
      vignettingEnabled: v != null,
      vignettingK1: v?[0] ?? 0,
      vignettingK2: v?[1] ?? 0,
      vignettingK3: v?[2] ?? 0,
    ),
  );
}
