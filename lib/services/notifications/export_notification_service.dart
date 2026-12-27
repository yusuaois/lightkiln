import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';

import '../permission/notification_permission_service.dart';

/// 导出完成/失败通知服务
class ExportNotificationService {
  ExportNotificationService._();
  static final instance = ExportNotificationService._();

  // FlutterLocalNotificationsPlugin
  final _plugin = FlutterLocalNotificationsPlugin();
  bool _initialized = false;

  /// 测试里不发系统通知，交给它
  @visibleForTesting
  static void Function(String title, String body)? debugShow;
  int _idCounter = 0;

  /// 初始化通知服务
  Future<void> init() async {
    if (_initialized) return;

    // 各平台初始化
    const androidSettings = AndroidInitializationSettings(
      '@drawable/ic_launcher_foreground',
    );
    const darwinSettings = DarwinInitializationSettings();
    const linuxSettings = LinuxInitializationSettings(
      defaultActionName: 'Open notification',
    );
    const windowsSettings = WindowsInitializationSettings(
      appName: 'e4pix',
      appUserModelId: 'com.yusuaois.e4pix',
      guid: '889f074a-463d-4c3e-8c85-618d360fbc35',
    );

    const settings = InitializationSettings(
      android: androidSettings,
      macOS: darwinSettings,
      linux: linuxSettings,
      windows: windowsSettings,
    );

    await _plugin.initialize(settings: settings);

    // Android 13+ 运行时申请通知权限
    await NotificationPermissionService.requestNotificationPermission(_plugin);

    _initialized = true;
  }

  /// 导出了、选区数据缺失的照片：一张时带文件名（[name]），几张时说张数
  static String selectionMissingText(int count, String? name) => count == 1 && name != null
      ? tr('exportSelectionMissingOne', args: [name])
      : tr('exportSelectionMissingMany', args: ['$count']);

  /// 一批导完（文件名）：成功的一条，没导出的另一条，导出了但选区数据缺失的（[selectionMissing]，在 [done] 里）再一条
  Future<void> notifyBatch({
    required List<String> done,
    required List<String> failed,
    List<String> selectionMissing = const [],
  }) async {
    if (done.isNotEmpty) {
      final one = done.length == 1;
      await _show(
        tr(one ? 'exportNotifyDoneTitle' : 'exportNotifyBatchDoneTitle'),
        one ? done.single : tr('exportNotifyBatchDoneBody', args: ['${done.length}']),
      );
    }
    if (failed.isNotEmpty) {
      await _show(
        tr('exportNotifyFailedTitle'),
        failed.length == 1 ? failed.single : tr('exportSomeFailed', args: ['${failed.length}']),
      );
    }
    if (selectionMissing.isNotEmpty) {
      await _show(
        tr('exportSelectionMissingTitle'),
        selectionMissingText(selectionMissing.length, selectionMissing.firstOrNull),
      );
    }
  }

  // —— 内部工具 ——

  Future<void> _show(String title, String body) async {
    if (debugShow case final show?) return show(title, body);
    await init();
    await _plugin.show(id: ++_idCounter, title: title, body: body, notificationDetails: _buildNotificationDetails());
  }

  /// 构建跨平台 NotificationDetails
  NotificationDetails _buildNotificationDetails() => const NotificationDetails(
    android: AndroidNotificationDetails(
      'e4pix_export',
      'Export',
      channelDescription: 'e4pix export results',
      importance: Importance.defaultImportance,
      priority: Priority.defaultPriority,
      icon: '@drawable/ic_launcher_foreground',
    ),
  );
}
