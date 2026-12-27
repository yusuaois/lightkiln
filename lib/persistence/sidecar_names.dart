/// Ending of the edit file: `IMG_1.ARW` → `IMG_1.ARW.lightkiln.json`.
const kSidecarSuffix = '.lightkiln.json';

/// Ending of the edit files of version 2.x, when the app was called e4pix.
///
/// Such a file is read when there is none with the new ending. Neither it nor its asset folder is
/// changed: the first edit creates a file with the new ending, and from then on only that one counts.
const kOldSidecarSuffix = '.e4pix.json';
