import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';

import '../permission/notification_permission_service.dart';

/// Notifications about finished and failed exports.
class ExportNotificationService {
  ExportNotificationService._();
  static final instance = ExportNotificationService._();

  // FlutterLocalNotificationsPlugin
  final _plugin = FlutterLocalNotificationsPlugin();
  bool _initialized = false;

  /// Test hook: receives the text instead of a system notification.
  @visibleForTesting
  static void Function(String title, String body)? debugShow;
  int _idCounter = 0;

  Future<void> init() async {
    if (_initialized) return;

    const androidSettings = AndroidInitializationSettings(
      '@drawable/ic_notification',
    );
    const darwinSettings = DarwinInitializationSettings();
    // NotificationPermissionService asks for the permission.
    const iosSettings = DarwinInitializationSettings(
      requestAlertPermission: false,
      requestSoundPermission: false,
      requestBadgePermission: false,
    );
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
      iOS: iosSettings,
      macOS: darwinSettings,
      linux: linuxSettings,
      windows: windowsSettings,
    );

    await _plugin.initialize(settings: settings);
    _initialized = true;
  }

  /// Text about exported photos whose selection data is missing: the file [name] for a single
  /// photo, otherwise the number.
  static String selectionMissingText(int count, String? name) => count == 1 && name != null
      ? tr('exportSelectionMissingOne', args: [name])
      : tr('exportSelectionMissingMany', args: ['$count']);

  /// After a batch: one notification for the exported files, another for the failed ones, and a
  /// third for those exported without their selection data ([selectionMissing], also in [done]).
  ///
  /// Returns false if the system did not show them all, such as on Android without the permission.
  Future<bool> notifyBatch({
    required List<String> done,
    required List<String> failed,
    List<String> selectionMissing = const [],
  }) async {
    if (!await NotificationPermissionService.isGranted()) return false;
    var shown = true;
    if (done.isNotEmpty) {
      final one = done.length == 1;
      shown &= await _show(
        tr(one ? 'exportNotifyDoneTitle' : 'exportNotifyBatchDoneTitle'),
        one ? done.single : tr('exportNotifyBatchDoneBody', args: ['${done.length}']),
      );
    }
    if (failed.isNotEmpty) {
      shown &= await _show(
        tr('exportNotifyFailedTitle'),
        failed.length == 1 ? failed.single : tr('exportSomeFailed', args: ['${failed.length}']),
      );
    }
    if (selectionMissing.isNotEmpty) {
      shown &= await _show(
        tr('exportSelectionMissingTitle'),
        selectionMissingText(selectionMissing.length, selectionMissing.firstOrNull),
      );
    }
    return shown;
  }

  // ---- Helpers ----

  Future<bool> _show(String title, String body) async {
    if (debugShow case final show?) {
      show(title, body);
      return true;
    }
    try {
      await init();
      await _plugin.show(id: ++_idCounter, title: title, body: body, notificationDetails: _buildNotificationDetails());
      return true;
    } catch (e) {
      debugPrint('[Notification] $e'); // Such as a Linux desktop without a notification service
      return false;
    }
  }

  NotificationDetails _buildNotificationDetails() => const NotificationDetails(
    android: AndroidNotificationDetails(
      'lightkiln_export',
      'Export',
      channelDescription: 'Lightkiln export results',
      importance: Importance.defaultImportance,
      priority: Priority.defaultPriority,
      icon: '@drawable/ic_notification',
    ),
  );
}
