import 'dart:io';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';

/// Notification permission, requested at runtime on Android 13+.
class NotificationPermissionService {
  NotificationPermissionService._();

  /// Requests the permission with the system dialog. [plugin] must be initialized.
  static Future<bool> requestNotificationPermission(
    FlutterLocalNotificationsPlugin plugin,
  ) async {
    if (!Platform.isAndroid) return true;
    final impl = plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    return (await impl?.requestNotificationsPermission()) ?? true;
  }
}
