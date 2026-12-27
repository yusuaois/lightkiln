import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:permission_handler/permission_handler.dart';

/// Stands in for the permissions of Android 13. Host tests run as Android but have no plugins.
class FakePermissions {
  FakePermissions() {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const permissions = MethodChannel('flutter.baseflow.com/permissions/methods');
    const device = MethodChannel('dev.fluttercommunity.plus/device_info');
    messenger.setMockMethodCallHandler(permissions, _permissions);
    messenger.setMockMethodCallHandler(device, (_) async => _android13);
    addTearDown(() {
      messenger.setMockMethodCallHandler(permissions, null);
      messenger.setMockMethodCallHandler(device, null);
    });
  }

  /// Permissions not named are denied.
  final status = <Permission, PermissionStatus>{};

  /// What the user answers.
  PermissionStatus answer = PermissionStatus.granted;

  /// Whether the user has refused once.
  bool refused = false;

  /// The permissions the user was asked for.
  final asked = <Permission>[];

  /// How often the settings of the app were opened.
  int settings = 0;

  Future<Object?> _permissions(MethodCall call) async {
    PermissionStatus of(int value) => status[Permission.byValue(value)] ?? PermissionStatus.denied;
    switch (call.method) {
      case 'checkPermissionStatus':
        return of(call.arguments as int).index;
      case 'shouldShowRequestPermissionRationale':
        return refused;
      case 'openAppSettings':
        settings++;
        return true;
      case 'requestPermissions':
        final values = (call.arguments as List<Object?>).cast<int>();
        for (final value in values) {
          asked.add(Permission.byValue(value));
          status[asked.last] = answer;
        }
        return {for (final value in values) value: of(value).index};
    }
    throw MissingPluginException();
  }

  static final _android13 = <String, Object>{
    for (final name in [
      'board', 'bootloader', 'brand', 'device', 'display', 'fingerprint', 'hardware', 'host', 'id', 'manufacturer', //
      'model', 'product', 'tags', 'type',
    ])
      name: '',
    for (final name in ['freeDiskSize', 'totalDiskSize', 'physicalRamSize', 'availableRamSize']) name: 0,
    'isPhysicalDevice': true,
    'isLowRamDevice': false,
    'version': {'codename': 'REL', 'incremental': '', 'previewSdkInt': 0, 'release': '13', 'sdkInt': 33},
  };
}
