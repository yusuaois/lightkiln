import 'package:flutter/foundation.dart';
import 'package:permission_handler/permission_handler.dart';

/// Permission to show notifications. Android 13+ has the user decide.
class NotificationPermissionService {
  NotificationPermissionService._();

  /// True outside Android.
  static Future<bool> isGranted() async =>
      defaultTargetPlatform != TargetPlatform.android || await Permission.notification.isGranted;

  /// Asks the user unless granted. After two refusals the system shows no dialog, so the settings of the app open.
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
