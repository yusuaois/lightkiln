// Mixes two wide images by coverage: out = mix(under, over, cov·opacity).
//
// The canvas cannot blend wide images: srcOver would mix the high and low bytes separately. Retouch
// strokes and the opacity of a retouch layer are mixed here instead.
//
// Inputs, all covering the same rectangle of the layer, FilterQuality.none
//   uUnder     Content below, a wide image, opaque.
//   uOver      Content above, a wide image. No content where alpha = 0.
//   uCoverage  Coverage: premultiplied white, .a is read. Not a wide image; may be a single texel
//              when it is uniform.
//   uOpacity   Opacity.
//   uSize      Size of the rectangle in pixels.
// Output: a wide image, opaque. Equals uUnder where the coverage is 0.
//
// Mixes sRGB-encoded values, like srcOver does for standard photos.

#define WIDE
#include "wide.frag"

uniform vec2 uSize;
uniform float uOpacity;

uniform sampler2D uUnder;
uniform sampler2D uOver;
uniform sampler2D uCoverage;

out vec4 fragColor;

void main() {
    vec2 idx = floor(FlutterFragCoord().xy);
    vec2 size = max(uSize, vec2(1.0));
    vec2 uv = (idx + 0.5) / size;
    float a = clamp(texture(uCoverage, uv).a, 0.0, 1.0) * clamp(uOpacity, 0.0, 1.0) * texture(uOver, uv).a;
    vec3 c = TEXEL(uUnder, idx, size);
    if (a > 0.0) c = mix(c, TEXEL(uOver, idx, size), a);
    fragColor = vec4(quantize8(c, vec2(0.0)), 1.0);
}
