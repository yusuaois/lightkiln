import 'dart:io';

/// Whether this is a phone or tablet. Its system closes an app that takes too much memory, and its GPU and processor
/// are slower than those of a computer.
///
/// Unlike `defaultTargetPlatform`, which is Android in every test, this is the system that the code runs on.
final bool isMobile = Platform.isAndroid || Platform.isIOS;
