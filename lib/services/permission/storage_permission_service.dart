import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:permission_handler/permission_handler.dart';

/// 存储权限服务
///
/// e4pix 经 FFI(LibRaw) 按路径解码 RAW，Android 13+ 作用域存储下需
/// 「所有文件访问」权限；仅 READ_MEDIA_IMAGES 覆盖不到 RAW 文件
/// （Directory.list() 会将其过滤为空）。
///
/// 这个权限 Android 11 才有，再旧的系统上问它总是「拒绝」，要问的是「存储」
class StoragePermissionService {
  StoragePermissionService._();

  static Future<Permission> _permission() async {
    final android = await DeviceInfoPlugin().androidInfo;
    return android.version.sdkInt >= 30 ? Permission.manageExternalStorage : Permission.storage;
  }

  /// 是否能读到所有文件（非 Android 视为已授予）
  static Future<bool> isAllFilesAccessGranted() async {
    if (!Platform.isAndroid) return true;
    return (await _permission()).isGranted;
  }

  /// 请求：未授权则打开系统设置页（Android 10 及以下是一个对话框），等待用户返回
  static Future<bool> requestAllFilesAccess() async {
    if (await isAllFilesAccessGranted()) return true;
    return (await _permission()).request().isGranted;
  }
}
