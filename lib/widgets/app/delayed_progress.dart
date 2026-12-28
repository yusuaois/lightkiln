import 'package:flutter/material.dart';

/// A progress ring that fades in after a moment, so that it does not flash when loading is quick.
class DelayedProgress extends StatelessWidget {
  const DelayedProgress({super.key});

  @override
  Widget build(BuildContext context) => IgnorePointer(
    child: TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: const Duration(milliseconds: 400),
      curve: const Interval(0.6, 1),
      builder: (_, opacity, child) => Opacity(opacity: opacity, child: child),
      child: const Center(child: CircularProgressIndicator(strokeWidth: 2)),
    ),
  );
}
