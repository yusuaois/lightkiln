import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';

/// 在 [body] 里发的请求跟着系统的代理走。只有 Windows 要管：别的平台看环境变量，Dart 自己会看
T withSystemProxy<T>(T Function() body) {
  final proxy = Platform.isWindows ? _windowsProxy() : null;
  if (proxy == null) return body();
  return HttpOverrides.runZoned(body, findProxyFromEnvironment: (url, _) => proxyFor(url, proxy.servers, proxy.bypass));
}

/// 系统设置里的代理 → [HttpClient.findProxy] 要的写法。
///
/// [servers]：`host:port`，或者按协议分开的 `http=host:port;https=host:port`；[bypass]：不走代理的地址，
/// `*` 是通配，`<local>` 是不带点的主机名
@visibleForTesting
String proxyFor(Uri url, String servers, String bypass) {
  final host = url.host.toLowerCase();
  for (final entry in bypass.toLowerCase().split(RegExp(r'[;\s]+'))) {
    if (entry.isEmpty) continue;
    if (entry == '<local>') {
      if (!host.contains('.')) return 'DIRECT';
    } else if (RegExp('^${entry.split('*').map(RegExp.escape).join('.*')}\$').hasMatch(host)) {
      return 'DIRECT';
    }
  }
  for (final entry in servers.split(RegExp(r'[;\s]+'))) {
    final at = entry.indexOf('=');
    if (at >= 0 && entry.substring(0, at).toLowerCase() != url.scheme) continue;
    final server = entry.substring(at + 1).replaceFirst(RegExp(r'^\w+://'), '');
    if (server.isNotEmpty) return 'PROXY $server';
  }
  return 'DIRECT';
}

final class _ProxyConfig extends Struct {
  @Int32()
  external int autoDetect;
  external Pointer<Utf16> autoConfigUrl;
  external Pointer<Utf16> proxy;
  external Pointer<Utf16> bypass;
}

/// 系统设置里手动填的代理；没有填、读不到时返回 null
({String servers, String bypass})? _windowsProxy() {
  final config = calloc<_ProxyConfig>();
  try {
    final read = DynamicLibrary.open('winhttp.dll')
        .lookupFunction<Int32 Function(Pointer<_ProxyConfig>), int Function(Pointer<_ProxyConfig>)>(
          'WinHttpGetIEProxyConfigForCurrentUser',
        );
    if (read(config) == 0) return null;
    final free = DynamicLibrary.open(
      'kernel32.dll',
    ).lookupFunction<Pointer Function(Pointer), Pointer Function(Pointer)>('GlobalFree');
    String take(Pointer<Utf16> s) {
      if (s == nullptr) return '';
      final text = s.toDartString();
      free(s);
      return text;
    }

    take(config.ref.autoConfigUrl);
    final servers = take(config.ref.proxy), bypass = take(config.ref.bypass);
    return servers.isEmpty ? null : (servers: servers, bypass: bypass);
  } catch (e) {
    debugPrint('[Update] 读不到系统代理：$e');
    return null;
  } finally {
    calloc.free(config);
  }
}
