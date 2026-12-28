import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:easy_localization/easy_localization.dart';

import '../permission/notification_permission_service.dart';

/// Ongoing notifications for tethering and folder watching. iOS has no ongoing ones, so none are shown there.
class TetherNotificationService {
  TetherNotificationService._();
  static final instance = TetherNotificationService._();

  // FlutterLocalNotificationsPlugin
  final _plugin = FlutterLocalNotificationsPlugin();
  bool _initialized = false;

  /// Test hook: neither shows nor cancels, nor asks for the permission.
  @visibleForTesting
  static bool debugDisabled = false;

  // Fixed ids, so that a notification is updated in place.
  static const int _cameraNotificationId = 2001;
  static const int _watcherNotificationId = 2002;

  Future<void> init() async {
    if (_initialized || Platform.isIOS) return;

    const androidSettings = AndroidInitializationSettings(
      '@drawable/ic_notification',
    );
    const darwinSettings = DarwinInitializationSettings();
    const linuxSettings = LinuxInitializationSettings(
      defaultActionName: 'Open notification',
    );
    const windowsSettings = WindowsInitializationSettings(
      appName: 'Lightkiln',
      appUserModelId: 'com.lightkiln.lightkiln',
      guid: '489c0219-224b-4c14-8f71-28631e993895',
    );

    const settings = InitializationSettings(
      android: androidSettings,
      macOS: darwinSettings,
      linux: linuxSettings,
      windows: windowsSettings,
    );

    await _plugin.initialize(settings: settings);
    // When the system ends the process while tethered, the ongoing notification stays and cannot be
    // swiped away.
    if (Platform.isAndroid) {
      await _plugin.cancel(id: _cameraNotificationId);
      await _plugin.cancel(id: _watcherNotificationId);
    }

    _initialized = true;
  }

  // ---- Camera ----

  /// Shows or updates the ongoing notification for a tethered camera.
  Future<void> showCameraOngoing({required String model, required String saveFolder}) => _show(
    _cameraNotificationId,
    tr('tetherCameraNotificationTitle'),
    '$model (${tr('saveTo')}: $saveFolder)',
    _buildNotificationDetails('lightkiln_camera_tether', 'Camera Tethering'),
  );

  Future<void> dismissCameraOngoing() => _dismiss(_cameraNotificationId);

  // ---- Folder watching ----

  /// Shows or updates the ongoing notification for folder watching.
  Future<void> showWatcherOngoing({required String watchPath}) => _show(
    _watcherNotificationId,
    tr('tetherWatcherNotificationTitle'),
    watchPath,
    _buildNotificationDetails('lightkiln_folder_watcher', 'Folder Watcher'),
  );

  Future<void> dismissWatcherOngoing() => _dismiss(_watcherNotificationId);

  // ---- Helpers ----

  Future<void> _show(int id, String title, String body, NotificationDetails details) => _guard(() async {
    await init();
    await NotificationPermissionService.requestOnce();
    await _plugin.show(id: id, title: title, body: body, notificationDetails: details);
  });

  Future<void> _dismiss(int id) => _guard(() => _plugin.cancel(id: id));

  /// Nobody awaits these calls, and tethering works without a notification, such as on a Linux
  /// desktop without a notification service.
  Future<void> _guard(Future<void> Function() call) async {
    if (debugDisabled || Platform.isIOS) return;
    try {
      await call();
    } catch (e) {
      debugPrint('[Notification] $e');
    }
  }

  NotificationDetails _buildNotificationDetails(
    String channelId,
    String channelName,
  ) {
    return NotificationDetails(
      android: AndroidNotificationDetails(
        channelId,
        channelName,
        channelDescription: 'Lightkiln active tethering session status',
        importance: Importance.low,
        priority: Priority.low,
        ongoing: true,
        autoCancel: false,
        icon: '@drawable/ic_notification',
      ),
    );
  }
}
