// The prompt when a camera is plugged in: a burst of device changes leads to one look once it
// settles, each model is announced once, and nothing is looked up at a bad moment.
import 'package:e4pix/services/camera/camera_arrivals.dart';
import 'package:e4pix/services/camera/camera_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/fake_camera.dart';

const _s5 = DetectedCamera(model: 'DC-S5', port: 'usb:04da,2382');
const _r10 = DetectedCamera(model: 'Canon EOS R10', port: 'usb:04a9,32f8');

void main() {
  late FakeCamera camera;
  late List<String> arrived;
  late bool isWanted;
  late CameraArrivals arrivals;

  Future<void> start() async {
    camera = FakeCamera();
    arrived = [];
    isWanted = true;
    arrivals = CameraArrivals(
      detect: camera.detectCameras,
      isWanted: () => isWanted,
      onArrived: (c) => arrived.add(c.model),
    );
    addTearDown(arrivals.dispose);
  }

  Future<void> change(WidgetTester tester) => tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    'e4pix/devices',
    const StandardMethodCodec().encodeMethodCall(const MethodCall('changed')),
    null,
  );

  testWidgets('一串变化只看一次；插着别的东西不说；同一个型号不再说', (tester) async {
    await start();
    camera.found = const [_s5];
    for (var i = 0; i < 5; i++) {
      await change(tester);
      await tester.pump(const Duration(milliseconds: 600));
    }
    expect(camera.detects, 0);
    await tester.pump(const Duration(milliseconds: 400));
    expect(camera.detects, 1);
    expect(arrived, ['DC-S5']);

    for (final found in const [
      <DetectedCamera>[],
      [_s5],
      [_s5, _r10],
      [_r10],
    ]) {
      camera.found = found;
      await change(tester);
      await tester.pump(const Duration(seconds: 1));
    }
    expect(camera.detects, 5);
    expect(arrived, ['DC-S5', 'Canon EOS R10']);
  });

  testWidgets('不合适的时候不看、不算说过；已经在用的不说；看不了的时候不出声', (tester) async {
    await start();
    camera.found = const [_s5, _r10];
    isWanted = false;
    await change(tester);
    await tester.pump(const Duration(seconds: 1));
    expect(camera.detects, 0);

    isWanted = true;
    camera.error = CameraException('x');
    await change(tester);
    await tester.pump(const Duration(seconds: 1));
    expect(camera.detects, 1);
    expect(arrived, isEmpty);

    camera.error = null;
    arrivals.markKnown(_s5);
    await change(tester);
    await tester.pump(const Duration(seconds: 1));
    expect(arrived, ['Canon EOS R10']);

    await change(tester);
    arrivals.dispose();
    await tester.pump(const Duration(seconds: 2));
    expect(camera.detects, 2);
  });

  testWidgets('页面重建：新的接上之后旧的才拆，照样说', (tester) async {
    await start();
    final old = arrivals;
    await start();
    old.dispose();
    camera.found = const [_s5];
    await change(tester);
    await tester.pump(const Duration(seconds: 1));
    expect(arrived, ['DC-S5']);
  });
}
