import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:permission_handler/permission_handler.dart';

/// Storage permission.
///
/// LibRaw opens RAW files by path, which under scoped storage needs "All files access":
/// READ_MEDIA_IMAGES does not cover RAW files, and `Directory.list()` would leave them out. That
/// permission exists since Android 11. Older versions always report it as denied, so they are asked
/// for "Storage" instead.
class StoragePermissionService {
  StoragePermissionService._();

  static Future<Permission> _permission() async {
    final android = await DeviceInfoPlugin().androidInfo;
    return android.version.sdkInt >= 30 ? Permission.manageExternalStorage : Permission.storage;
  }

  /// Whether all files are readable. True outside Android.
  static Future<bool> isAllFilesAccessGranted() async {
    if (defaultTargetPlatform != TargetPlatform.android) return true;
    return (await _permission()).isGranted;
  }

  /// Opens the system settings when not yet granted (a dialog up to Android 10) and waits for the
  /// user to return.
  static Future<bool> requestAllFilesAccess() async {
    if (await isAllFilesAccessGranted()) return true;
    final permission = await _permission();
    // After two refusals the system shows no dialog, so the settings of the app open.
    if (await permission.isPermanentlyDenied) {
      await openAppSettings();
      return false;
    }
    final granted = await permission.request().isGranted;
    debugPrint(
      granted
          ? '[Permission] access to all files was granted'
          : '[Permission] cannot read photos: access to all files was refused',
    );
    return granted;
  }
}
