import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Stands in for the window code of Windows and Linux. With it, the app draws the title bar.
class FakeWindow {
  FakeWindow(this.tester) {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, _answer);
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, null));
  }

  static const _channel = MethodChannel('lightkiln/window');

  final WidgetTester tester;

  /// Calls so far, without `isMaximized` and `setAreas`.
  final calls = <String>[];

  /// Area of the three window buttons, in logical pixels.
  Rect buttons = Rect.zero;

  /// Areas that drag the window.
  List<Rect> drag = const [];

  /// How often the areas arrived.
  int areasSent = 0;

  bool drags(Offset at) => drag.any((area) => area.contains(at));

  Future<Object?> _answer(MethodCall call) async {
    switch (call.method) {
      case 'isMaximized':
        return false;
      case 'setAreas':
        areasSent++;
        final edges = [for (final edge in call.arguments as Int32List) edge / tester.view.devicePixelRatio];
        final areas = [
          for (var i = 0; i < edges.length; i += 4) Rect.fromLTRB(edges[i], edges[i + 1], edges[i + 2], edges[i + 3]),
        ];
        buttons = areas.first;
        drag = areas.sublist(1);
      default:
        calls.add(call.method);
    }
    return null;
  }

  /// Sends a message of the window to the app.
  Future<void> send(String method, Object argument) async {
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      _channel.name,
      _channel.codec.encodeMethodCall(MethodCall(method, argument)),
      (_) {},
    );
    await tester.pump();
  }
}
