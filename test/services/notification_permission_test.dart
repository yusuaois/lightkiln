import 'package:lightkiln/services/permission/notification_permission_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:permission_handler/permission_handler.dart';

import '../helpers/fake_permissions.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const request = NotificationPermissionService.request, requestOnce = NotificationPermissionService.requestOnce;
  late FakePermissions permissions;
  setUp(() => permissions = FakePermissions());

  test('asked for once when a notification is coming up, and always on request', () async {
    permissions.answer = PermissionStatus.denied;
    await requestOnce();
    expect(permissions.asked, hasLength(1));
    permissions.refused = true;
    await requestOnce();
    expect(permissions.asked, hasLength(1));
    await request();
    expect(permissions.asked, hasLength(2));
  });

  test('granted: not asked for', () async {
    permissions.status[Permission.notification] = PermissionStatus.granted;
    await requestOnce();
    await request();
    expect(permissions.asked, isEmpty);
  });

  test('iOS asks too, a computer does not', () async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    await requestOnce();
    expect(permissions.asked, isEmpty);
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    expect(await NotificationPermissionService.isGranted(), isFalse);
    await requestOnce();
    expect(permissions.asked, [Permission.notification]);
    expect(await NotificationPermissionService.isGranted(), isTrue);
  });

  test('refused twice: on request the settings of the app open', () async {
    permissions.status[Permission.notification] = PermissionStatus.permanentlyDenied;
    await request();
    expect(permissions.asked, isEmpty);
    expect(permissions.settings, 1);
  });
}
