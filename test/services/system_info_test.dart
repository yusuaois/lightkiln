// Device information: without the computer or user name; Windows 11 is recognized by its build
// number.
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/services/app/system_info.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Windows 的名字：注册表里 11 也叫 10，按内部版本号分', () {
    expect(SystemInfo.windowsName(26100, '24H2'), 'Windows 11 24H2 (26100)');
    expect(SystemInfo.windowsName(19045, '22H2'), 'Windows 10 22H2 (19045)');
    expect(SystemInfo.windowsName(17763, ''), 'Windows 10 (17763)');
  });

  test('内存：系统报的比标称少一点，往上取整；没有的项不列', () {
    const phone = SystemInfo(app: '3.0.0 (98)', os: 'Android 14', model: 'Xiaomi 13', memoryBytes: 11500000000);
    expect(phone.memory, '11 GB');
    expect(phone.toMap().keys, containsAll(['app', 'os', 'model', 'memory']));
    const bare = SystemInfo(app: 'unknown', os: 'linux');
    expect(bare.toMap().keys, isNot(contains('gpu')));
    expect(bare.memory, isNull);
  });

  test('读不到插件时也有结果；里面没有用户名、电脑名', () async {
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

  test('显卡的名字读得出来', () {
    expect(SystemInfo.displayAdapters(), Platform.isWindows ? isNotEmpty : isEmpty);
  });
}
