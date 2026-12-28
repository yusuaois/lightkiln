import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/services/feedback/crash_traces.dart';

/// Encodes protobuf fields in the order given: numbers, texts, and messages as nested lists.
Uint8List _encode(List<(int, Object)> fields) {
  final out = BytesBuilder();
  void varint(int value) {
    for (; value >>> 7 != 0; value >>>= 7) {
      out.addByte(value & 0x7F | 0x80);
    }
    out.addByte(value);
  }

  for (final (field, value) in fields) {
    if (value is int) {
      varint(field << 3);
      varint(value);
      continue;
    }
    final bytes = value is String ? utf8.encode(value) : _encode(value as List<(int, Object)>);
    varint(field << 3 | 2);
    varint(bytes.length);
    out.add(bytes);
  }
  return out.toBytes();
}

void main() {
  /// A thread as entry of the map `threads`.
  (int, Object) thread(int id, String name, List<List<(int, Object)>> frames) => (
    16,
    [
      (1, id),
      (
        2,
        [
          (1, id),
          (2, name),
          (3, const [(1, 'x0'), (2, 1)]),
          for (final frame in frames) (4, frame),
        ],
      ),
    ],
  );

  const lib = '/data/app/~~kX3==/com.lightkiln.lightkiln-9Q==/lib/arm64/liblightkiln_raw.so';
  final crash = _encode([
    (1, 1),
    (4, '2026-03-04 05:06:07.123456789+0100'),
    (5, 4000),
    (6, 4012),
    (9, 'com.lightkiln.lightkiln'),
    (10, const [(1, 11), (2, 'SIGSEGV'), (3, 1), (4, 'SEGV_MAPERR'), (8, 1), (9, 0xB400007000000010 - (1 << 63) * 2)]),
    (14, 'the buffer is too small\n'),
    (15, const [(1, 'null pointer dereference')]),
    thread(4000, 'main', [
      const [(1, 0x99), (6, '/system/lib64/libc.so')],
    ]),
    thread(4012, 'DartWorker', [
      const [(1, 0x1B1AC0), (2, 0x7000001B1AC0), (4, 'lightkiln_raw_decode'), (5, 24), (6, lib)],
      const [(1, 0x7F0), (6, '/apex/com.android.runtime/lib64/bionic/libc.so')],
    ]),
  ]);

  test('native crash: the signal, the message, and only the crashed thread, without folders', () {
    expect(
      describeTombstone(crash),
      'signal 11 (SIGSEGV), SEGV_MAPERR at 0xb400007000000010\n'
      'the buffer is too small\n'
      'null pointer dereference\n'
      'thread DartWorker\n'
      '#0 liblightkiln_raw.so 0x1b1ac0 lightkiln_raw_decode+24\n'
      '#1 libc.so 0x7f0',
    );
  });

  test('cut off or something else: nothing, and never an error', () {
    for (var length = 1; length < crash.length; length++) {
      expect(() => describeTombstone(Uint8List.sublistView(crash, 0, length)), returnsNormally);
    }
    expect(describeTombstone(utf8.encode('----- pid 4000 at 2026-03-04 05:06:07 -----')), isNull);
    expect(describeAnr(crash), isNull);
  });

  test('not responding: where the main thread was, without scheduling and folders', () {
    const trace =
        '''
Subject: Input dispatching timed out

----- pid 4000 at 2026-03-04 05:06:07.123 -----
Cmd line: com.lightkiln.lightkiln

DALVIK THREADS (52):
"Signal Catcher" daemon prio=10 tid=3 Runnable
  native: #00 pc 000000000059c1a4  /apex/com.android.art/lib64/libart.so (art::DumpNativeStack+108)

"main" prio=5 tid=1 Native
  | group="main" sCount=1 ucsCount=0 flags=1 obj=0x72d4f7a8 self=0xb400007a4b0d1c00
  | sysTid=4000 nice=-10 cgrp=top-app sched=0/0 handle=0x7b5a2f24f8
  native: #00 pc 00000000000a1b2c  /apex/com.android.runtime/lib64/bionic/libc.so (syscall+28)
  native: #01 pc 0000000000712f0c  $lib (lightkiln_raw_decode+24)
  at io.flutter.embedding.engine.FlutterJNI.nativeSurfaceChanged(Native method)
  at android.os.Looper.loop(Looper.java:288)

"1.raster" prio=5 tid=20 Native
  native: #00 pc 00000000000a1b2c  /apex/com.android.runtime/lib64/bionic/libc.so (syscall+28)
''';
    expect(
      describeAnr(utf8.encode(trace)),
      '"main" prio=5 tid=1 Native\n'
      'native: #00 pc 00000000000a1b2c  libc.so (syscall+28)\n'
      'native: #01 pc 0000000000712f0c  liblightkiln_raw.so (lightkiln_raw_decode+24)\n'
      'at io.flutter.embedding.engine.FlutterJNI.nativeSurfaceChanged(Native method)\n'
      'at android.os.Looper.loop(Looper.java:288)',
    );
  });

  test('a report of iOS: crashes with the thread that crashed, innermost first, and hangs', () {
    Map<String, Object?> stack(List<(String, int)> frames, {bool attributed = false}) => {
      'threadAttributed': attributed,
      'callStackRootFrames': [
        frames.reversed.fold<Map<String, Object?>?>(
          null,
          (inner, frame) => {
            'binaryUUID': '70B89F27-1634-3580-A695-57CDB41D7743',
            'binaryName': frame.$1,
            'offsetIntoBinaryTextSegment': frame.$2,
            'address': 4096 + frame.$2,
            'sampleCount': 1,
            'subFrames': ?(inner == null ? null : [inner]),
          },
        ),
      ],
    };
    const meta = {'appVersion': '3.0.0', 'appBuildVersion': '98', 'osVersion': 'iPhone OS 17.2 (21C62)'};
    final report = {
      'timeStampBegin': '2026-03-04 05:00:00',
      'crashDiagnostics': [
        {
          'version': '1.0.0',
          'callStackTree': {
            'callStackPerThread': true,
            'callStacks': [
              stack([('libsystem_kernel.dylib', 16)]),
              stack([('lightkiln_raw', 0x1a2b), ('App', 0x5c6d7e)], attributed: true),
            ],
          },
          'diagnosticMetaData': {
            ...meta,
            'signal': 11,
            'exceptionType': 1,
            'exceptionCode': 1,
            'terminationReason': 'Namespace SIGNAL, Code 0xb',
          },
        },
      ],
      'hangDiagnostics': [
        {
          'callStackTree': {
            'callStacks': [
              stack([('Flutter', 0x10)]),
            ],
          },
          'diagnosticMetaData': {...meta, 'hangDuration': '20 sec'},
        },
      ],
      'cpuExceptionDiagnostics': [<String, Object?>{}],
    };
    expect(describeDiagnostics(jsonEncode(report)), [
      'crash: signal 11, exception 1, code 1, Namespace SIGNAL, Code 0xb, app 3.0.0, iPhone OS 17.2 (21C62)\n'
          '#0 lightkiln_raw 0x1a2b\n'
          '#1 App 0x5c6d7e',
      'not responding for 20 sec, app 3.0.0, iPhone OS 17.2 (21C62)\n#0 Flutter 0x10',
    ]);
    expect(describeDiagnostics('{}'), isEmpty);
    expect(describeDiagnostics('not a report'), isEmpty);
  });
}
