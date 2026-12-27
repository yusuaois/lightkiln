import 'package:flutter/foundation.dart';

/// Logs every uncaught error with its stack trace.
///
/// By default Flutter prints the stack trace of the first error only, and errors in async code go to the console.
void logUncaughtErrors() {
  FlutterError.onError = (details) {
    if (!details.silent) debugPrint(describeFlutterError(details));
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    debugPrint('[Uncaught] $error\n$stack');
    return false;
  };
}

/// The error, what the framework was doing and with what, such as a widget, a gesture or the file of an image, and the
/// stack trace without frames of the async library.
@visibleForTesting
String describeFlutterError(FlutterErrorDetails details) {
  final doing = details.context?.toDescription();
  final stack = details.stack?.toString().trimRight().split('\n');
  return [
    '[FlutterError] ${details.exceptionAsString().trim()}${doing == null ? '' : ' ($doing)'}',
    ..._information(details).take(_facts),
    if (stack != null) ...FlutterError.defaultStackFilter(stack).take(_frames),
  ].join('\n');
}

const _facts = 10, _frames = 60;

Iterable<String> _information(FlutterErrorDetails details) {
  try {
    return [
      for (final node in details.informationCollector?.call() ?? const <DiagnosticsNode>[]) _describe(node),
    ].where((text) => text.isNotEmpty);
  } catch (e) {
    return ['no more information: $e'];
  }
}

/// A text of the framework, such as `Path: …`, or an object as `name: type`.
///
/// The description that an object gives of itself is not used: it can have text that the user has typed, and in a
/// release build it often lacks the type.
String _describe(DiagnosticsNode node) {
  final value = node.value;
  final isText = value == null || node is ErrorDescription || node is ErrorHint || node is ErrorSummary;
  final text = isText ? node.toDescription() : '${value.runtimeType}';
  return [?node.name, text].where((part) => part.isNotEmpty).join(': ');
}

/// An error that was caught, for a log line. A mistake in the program gets its stack trace; exceptions explain
/// themselves.
String describeError(Object error, StackTrace stack) => error is Error ? '$error\n$stack' : '$error';
