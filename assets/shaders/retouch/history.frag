// History brush stroke: out = mix(out, snapshot(p), cov·opacity).
//
// Reads Tap.retouched of the snapshot at the same position and draws it premultiplied with srcOver.
//
// Coordinates are pixels of the canonical layer. To draw a patch, Dart translates the canvas. The
// snapshot is read by layer pixel index, whichever part of it is bound.
//
// Inputs
//   uSnapshot  Retouched image of the snapshot in the same frame, sRGB-encoded, premultiplied,
//              alpha = 1; the part uInRect of the layer. Bind with FilterQuality.none.
//   uCoverage  Coverage of the stroke, premultiplied white, .a is read, placed at uCovFrame.
//   uCovFrame  Rectangle of the coverage in the layer: left, top, width, height.
//   uInRect    Pixel rectangle of the layer that uSnapshot holds: x, y, width, height. Must contain
//              the coverage rectangle.
//   uOpacity   Opacity of the stroke.
//
// Output: premultiplied (rgb·a, a), a = cov·opacity.
//
// Copies sRGB-encoded values.

#include <flutter/runtime_effect.glsl>

precision highp float;

uniform vec4 uCovFrame;
uniform vec4 uInRect;
uniform float uOpacity;

uniform sampler2D uSnapshot;
uniform sampler2D uCoverage;

out vec4 fragColor;

void main() {
    vec2 p = floor(FlutterFragCoord().xy) + 0.5;
    float cov = clamp(texture(uCoverage, (p - uCovFrame.xy) / max(uCovFrame.zw, vec2(1.0))).a, 0.0, 1.0);
    float a = cov * clamp(uOpacity, 0.0, 1.0);
    if (a <= 0.0) {
        fragColor = vec4(0.0);
        return;
    }
    vec2 tsz = max(uInRect.zw, vec2(1.0));
    vec2 t = clamp(floor(p) - uInRect.xy, vec2(0.0), tsz - vec2(1.0));
    vec3 snap = clamp(texture(uSnapshot, (t + 0.5) / tsz).rgb, 0.0, 1.0);
    fragColor = vec4(snap * a, a);
}
