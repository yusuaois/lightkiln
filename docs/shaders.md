# Shaders

All pixel work of the renderer runs in fragment shaders, loaded through Flutter's `FragmentProgram`. They run on two
different backends: Skia on desktop and Impeller on Android (Vulkan) and iOS (Metal). This page lists what a shader needs
in order to give the same result on both, and how to add one.

## Where things are

- `assets/shaders/`: the sources. `develop.frag`, `denoise*.frag`, and `sharpen*.frag` are at the top level. The rest
  are in `core/` (geometry, pyramid, applying local adjustments), `mask/`, `raster/` (brush strokes), and `retouch/`.
- `pubspec.yaml`: every shader is listed under `flutter: shaders:`.
- [shader_registry.dart](../lib/render/graph/shader_registry.dart): `ShaderId` names each asset, and `ShaderRegistry`
  loads them. A missing shader throws `ShaderNotReady`. A render never skips a pass.
- [named_uniforms.dart](../lib/render/graph/v2/named_uniforms.dart): `NamedUniforms` binds uniforms and samplers. The
  tables `shaderUniformNames` and `shaderSamplerNames` list what each shader declares.
- [passes.dart](../lib/render/graph/v2/passes.dart): `passToRect` draws a shader over a rectangle of a layer.
  [intermediate_format.dart](../lib/render/graph/intermediate_format.dart) rasterizes the result.
- [gpu_warmup.dart](../lib/render/gpu_warmup.dart): renders small documents after the first photo that use every shader
  once, and again for the `_wide` variants after the first wide-range photo, so that the first real edit doesn't wait
  for compilation.

[architecture_test.dart](../test/architecture_test.dart) checks the tables against the shader sources, and enforces
several of the rules below by scanning them.

## Uniforms and samplers

- Bind `float`, `vec2`, `vec4`, and arrays by name. End each binding function with `debugExpectAll`. In debug builds it
  fails when a declared uniform wasn't set.
- Bind samplers by their position in the source. `NamedUniforms.sampler` does this through `shaderSamplerNames`. Don't
  use `getImageSampler(name)`: on Impeller it can return the index of another sampler, and the textures get swapped.
- Create shaders through `ShaderRegistry`. The engine doesn't clear uniform memory, so `newShader` writes zeros first.
- Don't look up names on every draw. `NamedUniforms` caches the offsets.
- Dispose of the shader after the draw. A living shader keeps its input textures alive. `passToRect` does this.
- Vulkan limits the size of the uniform block. The stroke shader is close to that limit, and the architecture test
  checks it.
- Metal gives each uniform a buffer of its own and has 31 of them, so a shader with more draws nothing on iOS. An array
  counts once. Combine values that belong together into a `vec2` or `vec4`. The architecture test checks this too.

### Uniform arrays

Skia only accepts array indices made of constants and loop variables. To look up a table at a computed position, loop
over the whole table and give each entry a weight that is zero except near the position. The tone curve does this
(`toneLookup` in `develop.frag`).

## Sampling

- Use `FilterQuality.none` for every sampler in the render graph, and interpolate in the shader. Hardware filtering uses
  low-precision weights that depend on the size and origin of the texture, so a tile wouldn't match the whole picture.
  `medium` and `high` differ between the backends and are rejected by the architecture test.
- Compute texel indices from the pixel coordinates of the *layer*. Use the rectangle of the bound texture (`uInRect`,
  `uTexRect`) only to turn an index into a texture coordinate.
- Clamp to the valid range of the layer (`uValidRect`), not to the edge of the tile.
- Read a texel at its center: `texture(tex, (index + 0.5) / size)`.

## Precision

- Declare `precision highp float;`.
- Snap the position first: `floor(FlutterFragCoord().xy) + 0.5`. On Impeller, `FlutterFragCoord()` is interpolated
  across the triangle and can be off in the last bits.
- Don't divide two values that come only from uniforms, constants, or loop counters. GPU division isn't exactly rounded
  and differs between devices. Compute the quotient in Dart with [float32.dart](../lib/render/float32.dart) and pass it
  in. A small error in a scale factor grows with the distance from the origin and shifts sampling at the far side of a
  large photo.
- Guard `pow`, `log`, `sqrt`, `normalize`, and each division against zero and negative input.
- Clamp the output to `[0, 1]`.

Intermediate textures have 8 bits per channel. A pass that writes a picture ends in `quantize8` or `quantize8Near`,
which add dithering. See [render-pipeline.md](render-pipeline.md#8-bit-intermediates-and-dithering). A value that needs
more bits is split over two channels. Never store data in alpha: colors are premultiplied, and values above alpha are
invalid.

## Loops

- The upper bound must be a constant. Leave the loop early with `break`.
- Limit the range with `break` on the loop counter, or with two comparisons of the offset: `d < -r || d > r`.
- Don't branch on `abs(d)`, `max(d, -d)`, or `d * d` of a loop offset. Some Android GPU drivers miscompile this form in
  an inner loop and give a wrong picture without an error. The architecture test scans for it.

## Compositing

- Use Porter-Duff blend modes only (`srcOver`, `dstOut`, `src`, `plus`). Impeller has to read the target back as a
  texture for the others, such as `multiply` or `lighten`.
- Don't use `saveLayer` in the render graph.
- When a pass needs the result of an earlier one, bind that result as a texture and blend in the shader.

## Wide-range variants

Wide-range photos need more than 8 bits per channel. In a *wide image*, one pixel is two texels side by side: the high
byte on the left and the low byte on the right. Shaders that touch pictures have a second entry in `pubspec.yaml`, named
`*_wide.frag`, which contains only:

```glsl
#define WIDE
#include "develop.frag"
```

An `#include` path starts at the folder of the entry, also inside an included file. It must not contain `..`, because
the shader compiler does not resolve it on Windows. Therefore the wide entries of the shaders in `retouch/` are one
folder up, in `assets/shaders/`.

[wide.frag](../assets/shaders/core/wide.frag) provides `TEXEL` to read a pixel, a matching `quantize8`, and the top of
the range (`TOP`, `LINEAR_TOP`). Read pictures through `TEXEL` and write them through the quantizers, and the same
source works for both. Wide shaders are loaded when the first wide-range photo is rendered (`ShaderRegistry.loadWide`).

## Differences between backends

| Topic | Skia (desktop) | Impeller (Android, iOS) |
|---|---|---|
| Rasterizing a pass | `toImageSync`, stays on the GPU | `toImage`, stays on the GPU |
| Reading the result of a failed pass | black picture, no exception | exception |
| Freed textures | reclaimed when a frame is drawn | reclaimed at once |

`rasterizePass` hides these differences. It also paces the GPU, as described in
[caching-and-scheduling.md](caching-and-scheduling.md).

[shader_capability_test.dart](../test/shader_capability_test.dart) records the engine behavior that the shaders rely on.
Run it on every platform after a Flutter upgrade.

## Add a shader

1. Write `assets/shaders/<folder>/<name>.frag`. Start with a comment that states what it does, each input with its unit
   and encoding, the output, the coordinate convention, and the color space of the math.
1. List it in `pubspec.yaml`.
1. Add it to `ShaderId`, to the set `ShaderId.v2`, and to `_floatCounts` with its number of floats.
1. Add its uniforms and samplers to the tables in `named_uniforms.dart`.
1. If it reads or writes pictures, add the `_wide` variant and include it in `ShaderId.wide`.
1. Write one function that binds the uniforms, ending in `debugExpectAll`, and draw with `passToRect`.
1. If it writes an 8-bit picture, give it a salt in `DitherSalt`.
1. Make sure that a document in `gpu_warmup.dart` uses it.
1. Test it against a reference computed in Dart, such as
   [sharpen_reference_test.dart](../test/render/v2/sharpen_reference_test.dart). Comparing two renders with each other
   can't find a compiler bug, because both contain it. Run the test on a phone as well. See [testing.md](testing.md).
