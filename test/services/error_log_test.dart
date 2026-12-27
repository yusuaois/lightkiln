// Errors in the log: what failed, what the framework was doing, and where.
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/services/debug/error_log.dart';

void main() {
  test('an error of the framework says what it was doing and keeps the frames of the app', () {
    final text = describeFlutterError(
      FlutterErrorDetails(
        exception: StateError('no photo'),
        stack: StackTrace.fromString(
          '#0      Panel.build (package:lightkiln/widgets/panel.dart:12:3)\n'
          '#1      StatelessElement.build (package:flutter/src/widgets/framework.dart:5812:49)\n',
        ),
        context: ErrorDescription('building Panel'),
      ),
    );
    expect(text, startsWith('[FlutterError] Bad state: no photo (building Panel)\n#0      Panel.build'));
    expect(text, contains('widgets/panel.dart:12:3'));
  });

  test('an error of the framework names the file, the event or the widget that it is about', () {
    String describe(InformationCollector collector) => describeFlutterError(
      FlutterErrorDetails(
        exception: Exception('Invalid image data'),
        context: ErrorDescription('resolving an image codec'),
        stack: StackTrace.fromString('#0      f (package:lightkiln/a.dart:1:1)'),
        informationCollector: collector,
      ),
    );
    expect(
      describe(
        () => [
          ErrorDescription('Path: /photos/a.jpg'),
          ErrorSpacer(),
          DiagnosticsNode.message('It was registered here:'),
          DiagnosticsProperty<PointerEvent>('Event', const PointerDownEvent()),
          RenderErrorBox().toDiagnosticsNode(name: 'RenderObject'),
          // Its description is the text itself.
          DiagnosticsProperty<ChangeNotifier>('The sender was', TextEditingController(text: 'my secret')),
        ],
      ),
      '[FlutterError] Exception: Invalid image data (resolving an image codec)\n'
      'Path: /photos/a.jpg\n'
      'It was registered here:\n'
      'Event: PointerDownEvent\n'
      'RenderObject: RenderErrorBox\n'
      'The sender was: TextEditingController\n'
      '#0      f (package:lightkiln/a.dart:1:1)',
    );
    expect(describe(() => throw StateError('gone')), contains('\nno more information: Bad state: gone\n#0 '));
    expect(describe(() => [for (var i = 0; i < 100; i++) ErrorDescription('$i')]).split('\n'), hasLength(12));
  });

  test('a caught mistake in the program has its stack trace, an exception explains itself', () {
    final stack = StackTrace.fromString('#0      f (package:lightkiln/a.dart:1:1)');
    expect(describeError(StateError('no photo'), stack), 'Bad state: no photo\n#0      f (package:lightkiln/a.dart:1:1)');
    expect(describeError(const FormatException('no JPEG'), stack), 'FormatException: no JPEG');
  });

  test('neither a missing stack trace nor a very long one is a problem', () {
    expect(describeFlutterError(const FlutterErrorDetails(exception: 'boom')), '[FlutterError] boom');
    final stack = [for (var i = 0; i < 500; i++) '#$i      f$i (package:lightkiln/a.dart:$i:1)'].join('\n');
    final text = describeFlutterError(FlutterErrorDetails(exception: 'boom', stack: StackTrace.fromString(stack)));
    expect(text.split('\n'), hasLength(lessThanOrEqualTo(61)));
  });
}
