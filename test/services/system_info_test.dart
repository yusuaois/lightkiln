// Device information: without the computer or user name; Windows 11 is recognized by its build
// number.
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/services/app/system_info.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('name of Windows: the registry calls 11 "10" too, so the build number decides', () {
    expect(SystemInfo.windowsName(26100, '24H2'), 'Windows 11 24H2 (26100)');
    expect(SystemInfo.windowsName(19045, '22H2'), 'Windows 10 22H2 (19045)');
    expect(SystemInfo.windowsName(17763, ''), 'Windows 10 (17763)');
  });

  test('memory: the system reports a little less than the nominal size, so round up; missing items are not listed', () {
    const phone = SystemInfo(app: '3.0.0 (98)', os: 'Android 14', model: 'Xiaomi 13', memoryBytes: 11500000000);
    expect(phone.memory, '11 GB');
    expect(phone.toMap().keys, containsAll(['app', 'os', 'model', 'memory']));
    const bare = SystemInfo(app: 'unknown', os: 'linux');
    expect(bare.toMap().keys, isNot(contains('gpu')));
    expect(bare.memory, isNull);
  });

  test('there is a result even without the plugin, and it has no user or computer name', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('dev.fluttercommunity.plus/package_info'),
      (_) async => throw PlatformException(code: 'none'),
    );
    final info = await SystemInfo.collect();
    expect(info.os, isNotEmpty);
    final text = info.toMap().values.join('\n').toLowerCase();
    for (final name in [Platform.environment['COMPUTERNAME'], Platform.localHostname]) {
      if (name != null && name.length > 3) expect(text, isNot(contains(name.toLowerCase())));
    }
  });

  test('a graphics card on Linux is named by its driver and PCI id, one without a driver is left out', () {
    const amd = 'DRIVER=amdgpu\nPCI_CLASS=30000\nPCI_ID=1002:744C\nPCI_SUBSYS_ID=1DA2:471E\n';
    expect(SystemInfo.describeCard(amd), 'amdgpu 1002:744C');
    expect(SystemInfo.describeCard('DRIVER=simple-framebuffer\n'), 'simple-framebuffer');
    expect(SystemInfo.describeCard('PCI_ID=1002:744C\n'), isNull);
  });

  test('the name of the graphics card is readable', () {
    expect(SystemInfo.displayAdapters(), Platform.isWindows ? isNotEmpty : isEmpty);
  });
}
