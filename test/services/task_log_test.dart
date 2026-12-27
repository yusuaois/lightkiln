import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/services/debug/task_log.dart';
import 'package:lightkiln/utils/monotonic.dart';

import '../helpers/log_lines.dart';

void main() {
  var now = Duration.zero;
  setUp(() => debugMonotonicNow = () => now);
  tearDown(() => debugMonotonicNow = null);

  /// Lines of [action] without the memory, which changes.
  Future<List<String>> lines(void Function(TaskLog log) action) async {
    final all = await logLines(() => action(TaskLog('[Export] "a.nef"', 'jpeg 95')));
    return [for (final line in all) line.replaceAll(RegExp(r', \d+ MB used(, \d+ MB free)?'), ', memory')];
  }

  void spend(int ms) => now += Duration(milliseconds: ms);

  test('the end has the time of every stage and the result', () async {
    expect(
      await lines((log) {
        log.stage('decode');
        spend(1200);
        log.stage('render');
        spend(300);
        log.stage('render');
        log.detail = '2 of 2 blocks';
        spend(40);
        log.stage('write');
        log.detail = '6000x4000, 8.1 MB';
        spend(20);
        log.done();
      }),
      [
        '[Export] "a.nef" started: jpeg 95, memory',
        '[Export] "a.nef" done in 1.6 s (decode 1200 ms, render 340 ms, write 20 ms), 6000x4000, 8.1 MB',
      ],
    );
  });

  test('a failure names the stage, how far it was, and the error', () async {
    final all = await lines((log) {
      log.stage('decode');
      spend(1000);
      log.stage('render');
      log.detail = '1 of 4 blocks';
      spend(500);
      log.failed(const FormatException('boom'), StackTrace.current);
    });
    expect(
      all.last,
      '[Export] "a.nef" failed in render, 1 of 4 blocks after 1.5 s (decode 1000 ms, render 500 ms), memory: '
      'FormatException: boom',
    );
  });

  test('a mistake in the program is logged with its stack trace', () async {
    final all = await lines((log) => log.failed(StateError('boom'), StackTrace.fromString('#0 here')));
    expect(all.last, '[Export] "a.nef" failed after 0.0 s, memory: Bad state: boom\n#0 here');
  });

  test('a cancelled task names the stage', () async {
    final all = await lines((log) {
      log.stage('decode');
      spend(2500);
      log.cancelled();
    });
    expect(all.last, '[Export] "a.nef" cancelled in decode after 2.5 s (decode 2500 ms), memory');
  });

  testWidgets('a stage that goes on for long is logged, less and less often', (tester) async {
    late TaskLog task;
    final all = await lines((log) => task = log..stage('render'));
    Future<void> wait(int seconds) async {
      spend(seconds * 1000);
      await tester.pump(Duration(seconds: seconds));
    }

    all.addAll(
      await logLines(() async {
        await wait(9);
        await wait(1);
        task.detail = '1 of 4 blocks';
        await wait(19);
        await wait(1);
        task.stage('encode');
        await wait(9);
        task.done();
        await wait(1000);
      }),
    );
    expect([for (final line in all) line.replaceAll(RegExp(r', \d+ MB used(, \d+ MB free)?'), '')], [
      '[Export] "a.nef" started: jpeg 95, memory',
      '[Export] "a.nef" still in render after 10.0 s',
      '[Export] "a.nef" still in render after 30.0 s, 1 of 4 blocks',
      '[Export] "a.nef" done in 39.0 s (render 30000 ms, encode 9000 ms)',
    ]);
  });
}
