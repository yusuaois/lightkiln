// HDR 融合与图像对齐的共享常量

// ITU-R BT.601 亮度系数
const double kLumaR = 0.299;
const double kLumaG = 0.587;
const double kLumaB = 0.114;

/// 进度阶段边界（对话框绝对进度）
const double kProgressDecodeEnd = 0.3;
const double kProgressAlignEnd = 0.5;
const double kProgressFusionEnd = 0.86;
const double kProgressSaveStart = 0.9;

// ── 对齐 ──
// 这些数是连着的：大半是一边放宽、另一边就变差的，不单独改一个

/// 两级灰度小图的长边：粗的找大概的位置，细的定准
const int kAlignCoarseEdge = 600;
const int kAlignFineEdge = 2400;

/// 角点分格取，长边、短边各分这么多格，每格有名额：不分的话全挤在纹理最密的一处，四角没有点，转动就估不准
const int kCornerCellsLong = 12;
const int kCornerCellsShort = 8;
const int kCornersPerCell = 8;
const int kMaxCorners = 500;

/// 角点响应的下限，占最大的多少
const double kCornerMinRatio = 0.0005;

/// 块匹配。粗：在长边的这么多以内找（像素数再夹在 10–50）；细：在粗的一级自己找到的位置附近再找一遍
const double kCoarseSearch = 0.05;
const int kCoarsePatchRadius = 5;
const double kCoarseMinNcc = 0.6;
const int kFineSearchRadius = 4;
const int kFinePatchRadius = 8;
const double kFineMinNcc = 0.7;

/// 内点的门槛（各自那一级的像素），内点至少要有多少个、占多少
const double kCoarseInlierDistance = 3;
const double kFineInlierDistance = 1;
const int kMinInliers = 12;
const double kMinInlierRatio = 0.3;

/// 点够多、够散才用单应性，不然用相似变换：内点至少这么多个，占到 4×4 格里的这么多格，在自己最窄的方向上的
/// 均方根散开至少占长边的这么多（再窄就接近一条线，单应性会乱跑）
const int kHomographyMinInliers = 30;
const int kHomographyMinCells = 8;
const double kHomographyMinSpread = 0.01;

/// 四角相对画面中心动得超过长边的这么多：当作没对上
const double kMaxCornerShift = 0.08;

/// 四角都动不到这么多像素：当作没动，不重新取样（取样会让图变软）
const double kStillCornerShift = 0.3;
