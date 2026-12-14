// edge_refine_coeff.frag —— 边缘感知的第一步：导向滤波的系数 (a, b)，在粗网格上算（EdgeRefineNode；规范空间 C）
//
// 画笔组件的覆盖率 p 按规范层的亮度 I 收边：q = a·I + b。粗网格锚在规范层的原点，格 J 盖住层的像素
// [f·J, f·J + f)。格 J 的窗口是它周围 (2r + 1)² 个格盖住的像素 [f·(J − r), f·(J + r + 1))，落在层外的不算
// （按实际的像素数平均）。窗口里一次求和（float），矩量不落进 8 位的中间图：
//   a = cov(I, p) / (var(I) + ε)，b = mean(p) − a·mean(I)
//
// 输入（按名字绑定）
//   uGuide      导向图：规范层的一块，8 位 sRGB 编码值，不透明。FilterQuality.none
//   uCov        覆盖率：覆盖率层（与规范层同一个像素网格，可以比它大）的一块，预乘白色 (c, c, c, c)，读 alpha。
//               FilterQuality.none
//   uGuideRect  uGuide 在层里的像素矩形：x, y = 左上角的下标，z, w = 尺寸
//   uCovRect    uCov 在层的像素网格上的矩形：同上（左上角可以是负的）
//   uLayer      x, y = 规范层的像素尺寸 W, H（窗口只数 [0, W) × [0, H) 里的像素）；z = f（格的边长，像素，整数）；
//               w = r（窗口半径，格）
//   uParam      x = ε；y = a 的码的比例 2047 / AMAX；z = b 的码的比例 S；w = b 的零点 B0（S、B0 是整数）。
//               AMAX = 1 / (4√ε) 是 |a| 的上界；都由 Dart 算好
// 输出      (a, b) 各一个 12 位的码，打包进 RGB（R、G = 高 8 位，B = 两个低 4 位），A = 1：
//             a 的码 = 2048 + round(a · 2047 / AMAX)，b 的码 = B0 + round(b · S)。a = 0、b = 0、b = 1 都恰好是码
//
// 坐标约定：画布是粗网格（一个像素一格），平移到这一块的左上角（整数）；FlutterFragCoord 是格的下标 + 0.5，先取 floor。
//           层的像素 (i, j) 覆盖 [i, i+1)。
// 颜色空间：亮度是 **sRGB 编码值**上的 Rec.709 加权（与明亮度范围组件相同）。
// 保护：窗口里没有像素时 a = b = 0；var + ε ≥ 1e-6；f ≥ 1、r ≥ 0；纹素下标钳到纹理内、取纹素中心；码钳到 12 位之内；
//       循环上限是常量 40（(2r + 1)·f ≤ 40）。

#include <flutter/runtime_effect.glsl>
precision highp float;

uniform vec4 uGuideRect;
uniform vec4 uCovRect;
uniform vec4 uLayer;
uniform vec4 uParam;

uniform sampler2D uGuide;
uniform sampler2D uCov;

out vec4 fragColor;

const int MAX_WIN = 40;

vec3 pack12(vec2 n) {
    vec2 hi = floor(n / 16.0);
    vec2 lo = n - hi * 16.0;
    return vec3(hi.x, hi.y, lo.x * 16.0 + lo.y) / 255.0;
}

void main() {
    vec2 cell = floor(FlutterFragCoord().xy);
    float f = max(uLayer.z, 1.0);
    float r = max(uLayer.w, 0.0);
    float win = (2.0 * r + 1.0) * f;
    vec2 first = f * (cell - r);
    vec2 gsz = max(uGuideRect.zw, vec2(1.0));
    vec2 csz = max(uCovRect.zw, vec2(1.0));
    float n = 0.0;
    float sI = 0.0;
    float sP = 0.0;
    float sII = 0.0;
    float sIP = 0.0;
    for (int j = 0; j < MAX_WIN; j++) {
        if (float(j) >= win) break;
        float y = first.y + float(j);
        if (y < 0.0 || y >= uLayer.y) continue;
        for (int i = 0; i < MAX_WIN; i++) {
            if (float(i) >= win) break;
            float x = first.x + float(i);
            if (x < 0.0 || x >= uLayer.x) continue;
            vec2 q = vec2(x, y);
            vec2 gi = clamp(q - uGuideRect.xy, vec2(0.0), gsz - 1.0);
            vec2 ci = clamp(q - uCovRect.xy, vec2(0.0), csz - 1.0);
            float I = dot(texture(uGuide, (gi + 0.5) / gsz).rgb, vec3(0.2126, 0.7152, 0.0722));
            float p = texture(uCov, (ci + 0.5) / csz).a;
            n += 1.0;
            sI += I;
            sP += p;
            sII += I * I;
            sIP += I * p;
        }
    }
    float a = 0.0;
    float b = 0.0;
    if (n > 0.5) {
        float inv = 1.0 / n;
        float mI = sI * inv;
        float mP = sP * inv;
        float varI = max(sII * inv - mI * mI, 0.0);
        float covIP = sIP * inv - mI * mP;
        a = covIP / (varI + max(uParam.x, 1e-6));
        b = mP - a * mI;
    }
    float na = clamp(floor(a * uParam.y + 2048.5), 1.0, 4095.0);
    float nb = clamp(floor(b * uParam.z + uParam.w + 0.5), 0.0, 4095.0);
    fragColor = vec4(pack12(vec2(na, nb)), 1.0);
}
