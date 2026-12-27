// Constants shared by HDR fusion and image alignment.

// ITU-R BT.601 luma weights.
const double kLumaR = 0.299;
const double kLumaG = 0.587;
const double kLumaB = 0.114;

/// Ends of the progress phases, as absolute progress in the dialog.
const double kProgressDecodeEnd = 0.3;
const double kProgressAlignEnd = 0.5;
const double kProgressFusionEnd = 0.86;
const double kProgressSaveStart = 0.9;

// ---- Alignment ----
// These values depend on each other: relaxing one usually makes another case worse. Do not change
// one alone.

/// Long edges of the two reduced gray levels: the coarse one finds the rough position, the fine one
/// refines it.
const int kAlignCoarseEdge = 600;
const int kAlignFineEdge = 2400;

/// Corners are picked per cell, with a quota each; these are the cells along the long and the short
/// edge.
///
/// Without cells all corners cluster in the densest texture and a rotation cannot be estimated.
const int kCornerCellsLong = 12;
const int kCornerCellsShort = 8;
const int kCornersPerCell = 8;
const int kMaxCorners = 500;

/// Lower limit of the corner response, relative to the largest one.
const double kCornerMinRatio = 0.0005;

/// Block matching. The coarse search radius is this fraction of the long edge, clamped to 10–50
/// pixels. The fine level searches again around the position found by the coarse one.
const double kCoarseSearch = 0.05;
const int kCoarsePatchRadius = 5;
const double kCoarseMinNcc = 0.6;
const int kFineSearchRadius = 4;
const int kFinePatchRadius = 8;
const double kFineMinNcc = 0.7;

/// Inlier distance in pixels of each level, and the smallest number and fraction of inliers.
const double kCoarseInlierDistance = 3;
const double kFineInlierDistance = 1;
const int kMinInliers = 12;
const double kMinInlierRatio = 0.3;

/// Requirements for a homography; otherwise a similarity is fitted.
///
/// At least this many inliers, spread over this many cells of a 4×4 grid, with an RMS spread along
/// their narrowest direction of at least this fraction of the long edge. Inliers close to a line
/// make the homography unstable.
const int kHomographyMinInliers = 30;
const int kHomographyMinCells = 8;
const double kHomographyMinSpread = 0.01;

/// A corner that moves more than this fraction of the long edge, relative to the center, means the
/// alignment failed.
const double kMaxCornerShift = 0.08;

/// If no corner moves by this many pixels, the photo counts as still and is not resampled, which
/// would soften it.
const double kStillCornerShift = 0.3;
