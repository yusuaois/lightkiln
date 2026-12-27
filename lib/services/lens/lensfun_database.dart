// 镜头库：按照片的机身、镜头、焦距、光圈算出镜头校正的参数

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

/// 「自动」找到的校正
@immutable
final class LensAutoCorrection {
  /// 库里的镜头名
  final String lens;
  final LensCorrectionParams params;

  const LensAutoCorrection(this.lens, this.params);
}

/// 镜头库。第一次用到时读进来，之后留着
class LensfunDatabase {
  final Future<String> Function() _dir;
  final Future<LensfunData> Function(String dir) _read;

  LensfunDatabase._(this._dir, this._read);

  static final LensfunDatabase _app = LensfunDatabase._(() async {
    await _app.ensureReleased();
    return _lensfunDir();
  }, readLensfunDir);

  static LensfunDatabase get instance => debugOverride ?? _app;

  /// 测试钩子：换成 [LensfunDatabase.forTest]
  @visibleForTesting
  static LensfunDatabase? debugOverride;

  /// 测试用：直接读 [dir]，不释放自带的库
  @visibleForTesting
  LensfunDatabase.forTest(String dir, {Future<LensfunData> Function(String dir) read = readLensfunDir})
    : this._(() async => dir, read);

  Future<LensfunData>? _loading;

  /// 读进来的库。同时来几次只读一遍；读不了或者一支镜头都没有时不记住，下次再试
  Future<LensfunData> load() {
    final known = _loading;
    if (known != null) return known;
    final started = _start();
    _loading = started;
    void forget() {
      // 作废之后可能已经另外起了一次，不能清掉它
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

  /// 库的文件换过了：下次用到时重新读
  void invalidate() => _loading = null;

  /// 见 [autoLensCorrection]。读不了库时抛错
  Future<LensAutoCorrection?> auto({
    required String cameraMake,
    required String cameraModel,
    required List<String> lensNames,
    required double focalLength,
    required double aperture,
    required int width,
    required int height,
  }) async => autoLensCorrection(
    await load(),
    cameraMake: cameraMake,
    cameraModel: cameraModel,
    lensNames: lensNames,
    focalLength: focalLength,
    aperture: aperture,
    width: width,
    height: height,
  );

  Future<void>? _released;

  /// 首次启动 / 升级时把自带的数据库释放到可写目录。一个进程只做一次；
  /// 读数据库和检查更新都先等它，不会同时写同一批文件
  Future<void> ensureReleased() => _released ??= () async {
    try {
      await releaseBundled(await _lensfunDir());
    } catch (_) {
      _released = null;
      rethrow;
    }
  }();

  /// 自带的数据库换进 [dir]。换过之后目录里不再是下载来的那一份，它的版本记录一起清掉，
  /// 检查更新时才会重新下载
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

/// 照片用的那支镜头的校正。库里没有这台机身、这支镜头，或者一样能用的标定都没有时是 null。
///
/// [lensNames]：依次试的镜头名；焦距、光圈不知道时是 0；[width]、[height] 只用到长宽比。没有标定的那一样关着、是中性的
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
  // 照片的半对角线在标定坐标（短边的一半 = 1）里是几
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
    // 库里的都在 0.998 – 1.002，差得远的是写坏的数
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
