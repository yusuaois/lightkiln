import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:easy_localization/easy_localization.dart';

import '../permission/notification_permission_service.dart';

/// Ongoing notifications for tethering and folder watching.
class TetherNotificationService {
  TetherNotificationService._();
  static final instance = TetherNotificationService._();

  // FlutterLocalNotificationsPlugin
  final _plugin = FlutterLocalNotificationsPlugin();
  bool _initialized = false;

  /// Test hook: neither shows nor cancels. Host tests have no notification plugin, and calls nobody
  /// awaits would throw.
  @visibleForTesting
  static bool debugDisabled = false;

  // Fixed ids, so that a notification is updated in place.
  static const int _cameraNotificationId = 2001;
  static const int _watcherNotificationId = 2002;

  Future<void> init() async {
    if (_initialized) return;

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

  Future<void> _ensureInit() async {
    if (!_initialized) await init();
    await NotificationPermissionService.requestOnce();
  }

  // ---- Camera ----

  /// Shows or updates the ongoing notification for a tethered camera.
  Future<void> showCameraOngoing({
    required String model,
    required String saveFolder,
  }) async {
    if (debugDisabled) return;
    await _ensureInit();

    await _plugin.show(
      id: _cameraNotificationId,
      title: tr('tetherCameraNotificationTitle'),
      body: '$model (${tr('saveTo')}: $saveFolder)',
      notificationDetails: _buildNotificationDetails(
        'lightkiln_camera_tether',
        'Camera Tethering',
      ),
    );
  }

  Future<void> dismissCameraOngoing() async {
    if (debugDisabled) return;
    await _plugin.cancel(id: _cameraNotificationId);
  }

  // ---- Folder watching ----

  /// Shows or updates the ongoing notification for folder watching.
  Future<void> showWatcherOngoing({required String watchPath}) async {
    if (debugDisabled) return;
    await _ensureInit();

    await _plugin.show(
      id: _watcherNotificationId,
      title: tr('tetherWatcherNotificationTitle'),
      body: watchPath,
      notificationDetails: _buildNotificationDetails(
        'lightkiln_folder_watcher',
        'Folder Watcher',
      ),
    );
  }

  Future<void> dismissWatcherOngoing() async {
    if (debugDisabled) return;
    await _plugin.cancel(id: _watcherNotificationId);
  }

  // ---- Helpers ----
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
