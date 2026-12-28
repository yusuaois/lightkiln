import 'package:flutter/foundation.dart';
import 'package:permission_handler/permission_handler.dart';

/// Permission to show notifications. On Android 13+ and iOS the user decides.
class NotificationPermissionService {
  NotificationPermissionService._();

  /// True on a computer.
  static Future<bool> isGranted() async => switch (defaultTargetPlatform) {
    TargetPlatform.android || TargetPlatform.iOS => await Permission.notification.isGranted,
    _ => true,
  };

  /// Asks the user unless granted. After two refusals, on iOS after one, the system shows no dialog, so the settings of
  /// the app open.
  static Future<void> request() async {
    if (await isGranted()) return;
    if (await Permission.notification.isPermanentlyDenied) {
      await openAppSettings();
    } else {
      await Permission.notification.request();
    }
  }

  /// Asks when a notification is coming up, unless the user has refused before.
  static Future<void> requestOnce() async {
    if (await isGranted() || await Permission.notification.shouldShowRequestRationale) return;
    await Permission.notification.request();
  }
}
