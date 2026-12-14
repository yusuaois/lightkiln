// edge_refine_mean.frag —— 边缘感知的第二步：系数 (a, b) 在粗网格上的盒式平均（EdgeRefineNode；规范空间 C）
//
// 格 J 的输出 = 它周围 (2r + 1)² 个格（层里有的那些）的码的平均，按整数算、四舍五入（.5 进位）：码的和在 float 里
// 是精确的，所以结果与按整数算的逐格相同。
//
// 输入（按名字绑定）
//   uCoeff      `edge_refine_coeff.frag` 的输出：粗网格的一块，(a, b) 各 12 位的码。FilterQuality.none
//   uCoeffRect  uCoeff 在粗网格里的矩形：x, y = 左上角的格下标，z, w = 尺寸（格）
//   uGrid       x, y = 层的格数（ceil(W / f), ceil(H / f)）；z = r（窗口半径，格，0..4）
// 输出      同样打包的 (ā, b̄) 的码（码是 a、b 的仿射函数，码的平均就是平均的码），A = 1
//
// 坐标约定：画布是粗网格，平移到这一块的左上角（整数）；FlutterFragCoord 是格的下标 + 0.5，先取 floor。
// 颜色空间：不涉及颜色。
// 保护：窗口里没有格时输出中心那一格（不会发生：自己那一格总在层里）；格下标钳到纹理内、取纹素中心；
//       循环上限是常量 9；除数 n ≥ 1。

#include <flutter/runtime_effect.glsl>
precision highp float;

uniform vec4 uCoeffRect;
uniform vec4 uGrid;

uniform sampler2D uCoeff;

out vec4 fragColor;

const int MAX_R = 4;

vec2 unpack12(vec3 t) {
    vec3 b = floor(t * 255.0 + 0.5);
    float loX = floor(b.z / 16.0);
    float loY = b.z - loX * 16.0;
    return vec2(b.x * 16.0 + loX, b.y * 16.0 + loY);
}

vec3 pack12(vec2 n) {
    vec2 hi = floor(n / 16.0);
    vec2 lo = n - hi * 16.0;
    return vec3(hi.x, hi.y, lo.x * 16.0 + lo.y) / 255.0;
}

// 粗网格里下标为 idx 的格的码
vec2 fetchCell(vec2 idx) {
    vec2 csz = max(uCoeffRect.zw, vec2(1.0));
    vec2 c = clamp(idx - uCoeffRect.xy, vec2(0.0), csz - 1.0);
    return unpack12(texture(uCoeff, (c + 0.5) / csz).rgb);
}

void main() {
    vec2 cell = floor(FlutterFragCoord().xy);
    float r = clamp(uGrid.z, 0.0, float(MAX_R));
    float n = 0.0;
    vec2 s = vec2(0.0);
    for (int j = 0; j <= 2 * MAX_R; j++) {
        if (float(j) > 2.0 * r) break;
        float y = cell.y + float(j) - r;
        if (y < 0.0 || y >= uGrid.y) continue;
        for (int i = 0; i <= 2 * MAX_R; i++) {
            if (float(i) > 2.0 * r) break;
            float x = cell.x + float(i) - r;
            if (x < 0.0 || x >= uGrid.x) continue;
            s += fetchCell(vec2(x, y));
            n += 1.0;
        }
    }
    if (n < 0.5) {
        s = fetchCell(cell);
        n = 1.0;
    }
    // 加的 0.5 让不精确的除法落不到整数的另一边（商的小数部分是 1 / n 的整数倍 + 0.5 / n）
    vec2 m = clamp(floor((s + floor(n * 0.5) + 0.5) / n), 0.0, 4095.0);
    fragColor = vec4(pack12(m), 1.0);
}
