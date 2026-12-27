import 'dart:async';
import 'dart:io';

import 'package:e4pix/services/notifications/tether_notification_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/camera/camera_controller.dart';
import '../../services/camera/gphoto2_camera_controller.dart';
import '../../services/camera/libgphoto2_android_controller.dart';
import '../../utils/debouncer.dart';
import '../providers.dart';

@immutable
class CameraState {
  final CameraController? controller;
  final String? modelName;
  final bool shutterFlash;

  /// 相机断开了，在等它回来
  final bool isWaiting;
  final String? lastError;

  const CameraState({
    this.controller,
    this.modelName,
    this.shutterFlash = false,
    this.isWaiting = false,
    this.lastError,
  });

  bool get isActive => controller != null;

  CameraState copyWith({
    CameraController? controller,
    String? modelName,
    bool? shutterFlash,
    bool? isWaiting,
    String? lastError,
    bool clearController = false,
    bool clearError = false,
  }) => CameraState(
    controller: clearController ? null : (controller ?? this.controller),
    modelName: clearController ? null : (modelName ?? this.modelName),
    shutterFlash: shutterFlash ?? this.shutterFlash,
    isWaiting: !clearController && (isWaiting ?? this.isWaiting),
    lastError: clearError ? null : (lastError ?? this.lastError),
  );
}

class CameraNotifier extends Notifier<CameraState> {
  StreamSubscription<CameraEvent>? _sub;
  final _shutterDebouncer = Debouncer();

  /// 与 state 里的相同；onDispose 里不能读 state，所以另存一份
  CameraController? _controller;

  /// 正在开始：文件夹监听还没有就绪。这时再来的一次不算
  bool _starting = false;

  @override
  CameraState build() {
    ref.onDispose(() async {
      final controller = _controller;
      _controller = null;
      _shutterDebouncer.dispose();
      await _sub?.cancel();
      await controller?.stopTether();
    });
    return const CameraState();
  }

  Future<void> start({
    required CameraController controller,
    required DetectedCamera camera,
    required String saveFolder,
  }) async {
    if (state.isActive || _starting) return;

    _starting = true;
    try {
      await ref
          .read(tetherSessionNotifierProvider.notifier)
          .start(saveFolder, suppressNotification: true);
    } finally {
      _starting = false;
    }

    _controller = controller;
    state = state.copyWith(
      controller: controller,
      modelName: camera.model,
      clearError: true,
    );

    // 通知
    TetherNotificationService.instance.showCameraOngoing(
      model: camera.model,
      saveFolder: saveFolder,
    );

    final stream = controller.startTether(
      camera: camera,
      saveFolder: saveFolder,
    );
    _sub = stream.listen(_onEvent);
  }

  void _onEvent(CameraEvent ev) {
    if (!ref.mounted) return;

    if (ev is CameraConnected) {
      state = state.copyWith(modelName: ev.model, isWaiting: false);
    } else if (ev is CameraLost) {
      state = state.copyWith(isWaiting: true);
    } else if (ev is CameraTakingShot) {
      state = state.copyWith(shutterFlash: true);
      _shutterDebouncer.run(const Duration(milliseconds: 200), () {
        if (ref.mounted) state = state.copyWith(shutterFlash: false);
      });
    } else if (ev is CameraError) {
      state = state.copyWith(lastError: ev.message);
    } else if (ev is CameraDisconnected) {
      stop();
      ref.read(tetherSessionNotifierProvider.notifier).stop();
    }
  }

  Future<void> stop() async {
    _shutterDebouncer.cancel();
    await _sub?.cancel();
    _sub = null;
    final ctrl = state.controller;
    _controller = null;
    state = state.copyWith(clearController: true);
    try {
      await ctrl?.stopTether();
    } finally {
      // 销毁通知
      TetherNotificationService.instance.dismissCameraOngoing();
    }
  }

  // Riverpod 通过 ref.onDispose 异步清理；此方法供同步场景调用
  void dispose() {
    _shutterDebouncer.dispose();
    _sub?.cancel();
    _sub = null;
  }

  Future<void> triggerCapture() async {
    // 同样的错误再来一次，也要再提示
    state = state.copyWith(clearError: true);
    try {
      await state.controller?.triggerCapture();
    } on CameraException catch (e) {
      if (ref.mounted) state = state.copyWith(lastError: e.message);
    }
  }
}

/// 每次联机（和每次看接着哪些相机）用一个新的
final newCameraControllerProvider = Provider<CameraController Function()>(
  (_) => () => Platform.isAndroid ? LibGphoto2AndroidController() : Gphoto2CameraController(),
);

final cameraNotifierProvider = NotifierProvider<CameraNotifier, CameraState>(
  CameraNotifier.new,
);

/// 相机或者文件夹监听开着。只是问一声：没有用过的不为此建出来
bool isTethering(ProviderContainer c) =>
    c.exists(cameraNotifierProvider) && c.read(cameraNotifierProvider).isActive ||
    c.exists(tetherSessionNotifierProvider) && c.read(tetherSessionNotifierProvider) != null;

/// 停掉相机和文件夹监听；没有开着的不碰
Future<void> stopTethering(ProviderContainer c) async {
  try {
    if (c.exists(cameraNotifierProvider) && c.read(cameraNotifierProvider).isActive) {
      await c.read(cameraNotifierProvider.notifier).stop();
    }
  } finally {
    if (c.exists(tetherSessionNotifierProvider) && c.read(tetherSessionNotifierProvider) != null) {
      await c.read(tetherSessionNotifierProvider.notifier).stop();
    }
  }
}
