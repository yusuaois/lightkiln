// Access to all files, which RAW photos need on Android. The log has the answer of the user.
import 'package:flutter_test/flutter_test.dart';
import 'package:permission_handler/permission_handler.dart';

import 'package:lightkiln/services/permission/storage_permission_service.dart';

import '../helpers/fake_permissions.dart';
import '../helpers/log_lines.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final (answer, line) in [
    (PermissionStatus.granted, '[Permission] access to all files was granted'),
    (PermissionStatus.denied, '[Permission] cannot read photos: access to all files was refused'),
  ]) {
    test('the user answers ${answer.name}', () async {
      final permissions = FakePermissions()..answer = answer;
      late final bool granted;
      final lines = await logLines(() async => granted = await StoragePermissionService.requestAllFilesAccess());
      expect(permissions.asked, [Permission.manageExternalStorage]);
      expect(granted, answer.isGranted);
      expect(lines, [line]);
    });
  }

  test('refused for good: opens the settings of the app, because the system would not ask', () async {
    final permissions = FakePermissions();
    permissions.status[Permission.manageExternalStorage] = PermissionStatus.permanentlyDenied;
    expect(await StoragePermissionService.requestAllFilesAccess(), isFalse);
    expect(permissions.asked, isEmpty);
    expect(permissions.settings, 1);
  });

  test('granted before: does not ask and logs nothing', () async {
    final permissions = FakePermissions()..status[Permission.manageExternalStorage] = PermissionStatus.granted;
    final lines = await logLines(() async => expect(await StoragePermissionService.requestAllFilesAccess(), isTrue));
    expect(permissions.asked, isEmpty);
    expect(lines, isEmpty);
  });
}
