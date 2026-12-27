import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/debug/document_facts.dart';
import '../services/debug/file_facts.dart';
import 'document/document_state.dart';
import 'image/image_state.dart';
import 'tether/tether_state.dart';

/// The open photo with its edits, for a log line:
/// `open: "a.nef", 6064x4040, edits: exposure 0.50; 120 photos in the list`. Null when none is open.
String? describeOpenPhoto(ProviderContainer container) {
  final path = container.read(activeShotPathProvider);
  if (path == null) return null;
  final photo = container.read(imageNotifierProvider).value;
  final size = photo?.path == path ? '${photo!.width}x${photo.height}' : 'not decoded';
  return 'open: ${logName(path)}, $size, edits: ${describeEdits(container.read(documentProvider).doc)}; '
      '${container.read(shotsNotifierProvider).length} photos in the list';
}
