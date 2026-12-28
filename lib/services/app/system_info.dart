import 'dart:ffi';
import 'dart:io';
import 'dart:ui' show ImageFilter;

import 'package:device_info_plus/device_info_plus.dart';
import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../utils/system_memory.dart';

/// Describes the app and the device, for exported logs and problem reports.
///
/// Holds nothing that identifies a person: no computer name, user name or serial number.
@immutable
class SystemInfo {
  /// `2.10.1 (97)`
  final String app;

  /// `Windows 11 24H2 (26100)`, `Android 14 (API 34)`.
  final String os;

  /// Maker and model of a phone or tablet, null on a computer other than a Mac.
  final String? model;

  /// Board and firmware of an Android phone, which decide its graphics driver.
  final String? firmware;

  /// Graphics card, with the driver version on Windows. Null on phones and macOS.
  final String? gpu;

  /// Physical memory in bytes.
  final int? memoryBytes;

  const SystemInfo({required this.app, required this.os, this.model, this.firmware, this.gpu, this.memoryBytes});

  /// `16 GB`. Rounded up, because the system reports less than the nominal size.
  String? get memory => memoryBytes == null ? null : '${(memoryBytes! / (1 << 30)).ceil()} GB';

  /// Lists the known values by name.
  Map<String, String> toMap() => {
    'app': app,
    'os': os,
    'model': ?model,
    'firmware': ?firmware,
    'gpu': ?gpu,
    'renderer': ImageFilter.isShaderFilterSupported ? 'Impeller' : 'Skia',
    'memory': ?memory,
    'cpus': '${Platform.numberOfProcessors}',
    'locale': Platform.localeName,
    'dart': Platform.version,
  };

  /// Collects the values. Unreadable ones stay empty; never throws.
  static Future<SystemInfo> collect() async {
    var app = 'unknown';
    try {
      final info = await PackageInfo.fromPlatform();
      app = '${info.version} (${info.buildNumber})';
    } catch (_) {}
    final fallback = '${Platform.operatingSystem} ${Platform.operatingSystemVersion}';
    final device = DeviceInfoPlugin();
    try {
      if (Platform.isAndroid) {
        final d = await device.androidInfo;
        return SystemInfo(
          app: app,
          os: 'Android ${d.version.release} (API ${d.version.sdkInt}, ${d.supportedAbis.firstOrNull ?? '?'})',
          model: '${d.manufacturer} ${d.model}',
          firmware: '${d.board} ${d.display}',
          memoryBytes: SystemMemory.totalBytes(),
        );
      }
      if (Platform.isIOS) {
        final d = await device.iosInfo;
        // Not `name`: older versions of iOS put the name of the owner there.
        return SystemInfo(
          app: app,
          os: '${d.systemName} ${d.systemVersion}',
          model: '${d.modelName} (${d.utsname.machine})',
          memoryBytes: SystemMemory.totalBytes(),
        );
      }
      if (Platform.isWindows) {
        final d = await device.windowsInfo;
        return SystemInfo(
          app: app,
          os: windowsName(d.buildNumber, d.displayVersion),
          gpu: _gpu(),
          memoryBytes: d.systemMemoryInMegabytes << 20,
        );
      }
      if (Platform.isMacOS) {
        final d = await device.macOsInfo;
        return SystemInfo(app: app, os: 'macOS ${d.osRelease} (${d.arch})', model: d.model, memoryBytes: d.memorySize);
      }
      if (Platform.isLinux) {
        final d = await device.linuxInfo;
        final session = [
          for (final name in ['XDG_CURRENT_DESKTOP', 'XDG_SESSION_TYPE']) ?Platform.environment[name],
        ].join(' ');
        return SystemInfo(
          app: app,
          os: [d.prettyName, if (session.isNotEmpty) '($session)'].join(' '),
          gpu: _linuxGpu(),
          memoryBytes: SystemMemory.totalBytes(),
        );
      }
    } catch (e) {
      debugPrint('[SystemInfo] cannot read the device info: $e');
    }
    return SystemInfo(app: app, os: fallback);
  }

  /// Windows 11 is still called Windows 10 in the registry, so the build number decides.
  @visibleForTesting
  static String windowsName(int build, String displayVersion) =>
      ['Windows ${build >= 22000 ? 11 : 10}', if (displayVersion.isNotEmpty) displayVersion, '($build)'].join(' ');

  static String? _linuxGpu() {
    try {
      final all = [
        for (final card in Directory('/sys/class/drm').listSync())
          if (File('${card.path}/device/uevent') case final file
              when RegExp(r'/card\d+$').hasMatch(card.path) && file.existsSync())
            ?describeCard(file.readAsStringSync()),
      ];
      return all.isEmpty ? null : all.join(' + ');
    } on FileSystemException {
      return null;
    }
  }

  /// `amdgpu 1002:744C`: the kernel driver and the PCI id in the `uevent` file of a graphics card. Null without a
  /// driver.
  @visibleForTesting
  static String? describeCard(String uevent) {
    String? value(String name) => RegExp('^$name=(.+)\$', multiLine: true).firstMatch(uevent)?[1];
    final driver = value('DRIVER');
    return driver == null ? null : [driver, ?value('PCI_ID')].join(' ');
  }

  static String? _gpu() {
    try {
      final all = displayAdapters();
      return all.isEmpty ? null : all.join(' + ');
    } catch (e) {
      debugPrint('[SystemInfo] cannot read the graphics card: $e');
      return null;
    }
  }

  /// Graphics cards with driver versions, without duplicates (one entry per output). Empty outside
  /// Windows.
  static List<String> displayAdapters() {
    if (!Platform.isWindows) return const [];
    final enumerate = DynamicLibrary.open('user32.dll').lookupFunction<
      Int32 Function(Pointer<Utf16>, Uint32, Pointer<_DisplayDevice>, Uint32),
      int Function(Pointer<Utf16>, int, Pointer<_DisplayDevice>, int)
    >('EnumDisplayDevicesW');
    final found = <String>{};
    final device = calloc<_DisplayDevice>();
    try {
      for (var i = 0; ; i++) {
        device.ref.cb = sizeOf<_DisplayDevice>();
        if (enumerate(nullptr, i, device, 0) == 0) break;
        final name = _text(device.ref.deviceString, 128);
        final driver = _driverVersion(_text(device.ref.deviceKey, 128));
        if (name.isNotEmpty) found.add(driver == null ? name : '$name ($driver)');
      }
    } finally {
      calloc.free(device);
    }
    return found.toList();
  }

  /// [key] looks like `\Registry\Machine\System\…\Video\{…}\0000`.
  static String? _driverVersion(String key) {
    const root = r'\Registry\Machine\';
    if (!key.toLowerCase().startsWith(root.toLowerCase())) return null;
    final get = DynamicLibrary.open('advapi32.dll').lookupFunction<
      Int32 Function(IntPtr, Pointer<Utf16>, Pointer<Utf16>, Uint32, Pointer<Void>, Pointer<Void>, Pointer<Uint32>),
      int Function(int, Pointer<Utf16>, Pointer<Utf16>, int, Pointer<Void>, Pointer<Void>, Pointer<Uint32>)
    >('RegGetValueW');
    const localMachine = 0x80000002, stringOnly = 0x2, bytes = 256;
    return using((arena) {
      final value = arena<Uint16>(bytes ~/ 2);
      final size = arena<Uint32>()..value = bytes;
      final status = get(
        localMachine,
        key.substring(root.length).toNativeUtf16(allocator: arena),
        'DriverVersion'.toNativeUtf16(allocator: arena),
        stringOnly,
        nullptr,
        value.cast(),
        size,
      );
      return status == 0 ? value.cast<Utf16>().toDartString() : null;
    });
  }

  static String _text(Array<Uint16> chars, int length) {
    final units = [for (var i = 0; i < length; i++) chars[i]];
    final end = units.indexOf(0);
    return String.fromCharCodes(end < 0 ? units : units.sublist(0, end)).trim();
  }
}

/// `DISPLAY_DEVICEW` of Win32.
final class _DisplayDevice extends Struct {
  @Uint32()
  external int cb;
  @Array(32)
  external Array<Uint16> deviceName;
  @Array(128)
  external Array<Uint16> deviceString;
  @Uint32()
  external int stateFlags;
  @Array(128)
  external Array<Uint16> deviceId;
  @Array(128)
  external Array<Uint16> deviceKey;
}
