import 'dart:async';
import 'dart:io';

import 'package:lightkiln/services/notifications/tether_notification_service.dart';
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

  /// Whether the camera is disconnected and expected to return.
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

  /// Copy of the one in the state, which cannot be read in onDispose.
  CameraController? _controller;

  /// Starting: the folder watcher is not ready yet. Further starts are ignored meanwhile.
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
      TetherNotificationService.instance.dismissCameraOngoing();
    }
  }

  // For synchronous callers; Riverpod cleans up through ref.onDispose.
  void dispose() {
    _shutterDebouncer.dispose();
    _sub?.cancel();
    _sub = null;
  }

  Future<void> triggerCapture() async {
    // Clear it first, so that the same error is reported again.
    state = state.copyWith(clearError: true);
    try {
      await state.controller?.triggerCapture();
    } on CameraException catch (e) {
      if (ref.mounted) state = state.copyWith(lastError: e.message);
    }
  }
}

/// Whether the app can connect to a camera. iOS has another interface to cameras, which nothing here uses yet.
bool get cameraTetheringSupported => defaultTargetPlatform != TargetPlatform.iOS;

/// Creates a controller for each connection and each camera search.
final newCameraControllerProvider = Provider<CameraController Function()>(
  (_) => () => Platform.isAndroid ? LibGphoto2AndroidController() : Gphoto2CameraController(),
);

final cameraNotifierProvider = NotifierProvider<CameraNotifier, CameraState>(
  CameraNotifier.new,
);

/// Whether a camera or folder watcher is active. Does not create providers that were never used.
bool isTethering(ProviderContainer c) =>
    c.exists(cameraNotifierProvider) && c.read(cameraNotifierProvider).isActive ||
    c.exists(tetherSessionNotifierProvider) && c.read(tetherSessionNotifierProvider) != null;

/// Stops the camera and the folder watcher, whichever is active.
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
