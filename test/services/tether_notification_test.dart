import 'package:flutter_test/flutter_test.dart';
import 'package:lightkiln/services/notifications/tether_notification_service.dart';

import '../helpers/fake_permissions.dart';
import '../helpers/log_lines.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // Host tests have no plugin for notifications, like a Linux desktop without a service for them.
  test('tethering goes on when the system shows no notifications', () async {
    FakePermissions();
    final service = TetherNotificationService.instance;
    final lines = await logLines(() async {
      await service.showWatcherOngoing(watchPath: 'photos');
      await service.dismissWatcherOngoing();
      await service.showCameraOngoing(model: 'DC-S5', saveFolder: 'photos');
      await service.dismissCameraOngoing();
    });
    expect(lines.where((line) => line.startsWith('[Notification]')), hasLength(4));
  });
}
