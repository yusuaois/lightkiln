# Color

This page follows a pixel through the color math: input profile, noise reduction, global adjustments, local adjustments,
and sharpening. For the order of passes and how they are tiled, see [render-pipeline.md](render-pipeline.md).

## Working values

The whole pipeline works in sRGB primaries. Pictures travel between passes as sRGB-encoded values with opaque alpha. A
pass that needs linear light decodes on input and encodes on output.

- **Encoded value** `v`: what an sRGB file stores, from 0 to 1.
- **Linear light** `y`: proportional to the amount of light.
- **Perceptual luminance** `v = P(Y)`: the sRGB encoding applied to the BT.709 luminance `Y` of a linear color. For
  `Y > 1`, `P` continues along the same power function.

RAW files are developed by LibRaw into sRGB (see [raw-and-hdr.md](raw-and-hdr.md)). Wide-range photos keep values above
white. In that case `v` runs up to `TOP`, which is 16 times white in linear light.

## Embedded color profiles

Photos that carry a profile other than sRGB are converted when they are loaded. `IccToSrgb` in
[icc_to_srgb.dart](../lib/services/image/icc_to_srgb.dart) reads the profile from JPEG, PNG, WebP, and TIFF files and
supports RGB profiles made of curves and a matrix, such as Display P3 and Adobe RGB, and grayscale profiles with one
curve:

```text
linear RGB = curve(v) per channel
linear sRGB = M · linear RGB        (both relative to D50)
v' = encode(clamp(linear sRGB, 0, 1))
```

Profiles based on lookup tables (`A2B0`) and CMYK profiles aren't supported. Such photos display as if they were sRGB.

Some engines apply embedded profiles while decoding and others don't. `ImageLoader` decodes a tiny Display P3 test image
once per run to find out, and converts only when the engine didn't.

A camera that is set to Adobe RGB writes JPEGs without a profile. Only the EXIF data tells: `ColorSpace` is 0xFFFF and
the interoperability index is `R03`. `IccToSrgb` treats such a file as Adobe RGB (1998), on every platform, because
engines read only profiles.

## Global adjustments

One fragment shader, [develop.frag](../assets/shaders/develop.frag), applies all global adjustments except sharpening
and noise reduction. [develop_uniforms.dart](../lib/render/develop_uniforms.dart) is the only place that binds its
uniforms. The order is fixed:

| Step | Adjustment | Works on |
|---|---|---|
| 1 | Decode sRGB | |
| 2 | White balance | linear light |
| 3 | Exposure | linear light |
| 4 | Tone curve: contrast, highlights, shadows, whites, blacks | perceptual luminance |
| 5 | Encode and clamp | |
| 6 | Curves | encoded values |
| 7 | HSL bands | encoded values |
| 8 | Saturation, then vibrance | encoded values |
| 9 | LUT A, then LUT B | encoded values |
| 10 | Grain | encoded values |

If every adjustment is neutral, the pass doesn't run at all, and an unedited photo passes through bit for bit.

### White balance and exposure

`t` is the distance of the temperature slider from 5500 K, scaled to `[−1, 1]`. `n` is the tint slider divided by 100:

```text
(r, g, b) ← (r·(1 + α·t),  g·(1 − β·n),  b·(1 − α·t))
(r, g, b) ← (r, g, b) · 2^EV
```

`α` and `β` are constants in `applyWB`. The temperature is an offset from the photo as shot, not an absolute camera
value.

### Tone curve

Five sliders form a single curve `F` on perceptual luminance. The shader scales the color by the change in luminance,
which preserves hue and the ratio of the channels:

```text
rgb ← rgb · P⁻¹(F(P(Y))) / Y
```

`ToneParams` in [tone_curve.dart](../lib/render/tone_curve.dart) builds `F` from five steps, applied in order. `b`, `w`,
`s`, `h`, and `c` are the slider values divided by 100. Each `A` is a constant:

```text
bump(t) = 6.75 · t · (1 − t)²  on [0, 1], else 0

1. blacks      v + b·A·bump(v / L)              b ≥ 0, black stays black
               v − |b|·A·(1 − v / L)²           b < 0, with a smooth start at zero
2. whites      v + w·A·smoothstep(w0, 1, v)
3. shadows     v + s·A·bump(v / L)
4. highlights  v + h·A·smoothstep(h0, 1, v)
5. contrast    S-curve through (0, 0), middle gray, and (1, 1), slope 2^c at middle gray
```

The amounts are chosen so that each step keeps a positive minimum slope. The composed curve is therefore always
monotonic, at any combination of sliders. [tone_curve_test.dart](../test/render/tone_curve_test.dart) scans the extreme
combinations.

Past white, whites and highlights turn into a constant shift and contrast into a straight line. An exposure that pushes
the photo above white can therefore be pulled back with the highlights slider before step 5 clamps. For wide-range
photos, negative highlights compress everything above `highlightFrom` instead:

```text
x = max(v − h0, 0)
v ← v − x + x / (1 + |h|·K·x)
```

`ToneCurve` samples `F` into a table with more points in the dark part, and the shader interpolates the table linearly.
[local_apply.frag](../assets/shaders/core/local_apply.frag) contains the same code for local adjustments. A test
compares the two blocks character by character.

### Curves

The point curves are baked into a small texture by [curve_baker.dart](../lib/render/curve_baker.dart), one row per
curve. Each curve is a monotonic cubic through its control points. The red, green, and blue curves apply first, then the
master curve, then the luminance curve, which scales the color by the ratio of new to old luminance.

### HSL bands

The hue circle has eight bands: red, orange, yellow, green, cyan, blue, purple, and magenta. A pixel blends the settings
of the two nearest bands, then:

```text
H ← H + hue·range,   S ← S·(1 + sat),   L ← L + lum·range
```

All three changes are weighted by saturation and chroma. The hue of a nearly gray pixel is noise, and without the weight
gray areas would show colored speckles.

### Saturation and vibrance

Both mix the color with its luminance: `rgb ← mix(Y, rgb, 1 + k)`. For saturation, `k` is the slider. For vibrance, `k`
shrinks as the chroma of the pixel grows, and shrinks further for reddish colors to protect skin.

### LUTs

A document can use two LUTs in sequence, each with its own intensity. [cube_lut.dart](../lib/core/lut/cube_lut.dart)
reads `.cube` and `.vlt` files with a 3D table. The table is stored as a strip of `N` slices, and the shader reads eight
entries and interpolates between them. Input and output are sRGB-encoded values. `DOMAIN_` lines and 1D tables are
ignored.

### Grain

Grain is smoothed Gaussian noise added to the encoded values. Its strength and size differ for shadows, midtones, and
highlights, and the red and blue channels can deviate from green. Tones between two of these zones mix the noise of
both. A size that followed the tone would shift the noise from pixel to pixel and tear it into streaks.

The noise field is fixed to the full-size output, not to the screen. A preview at a coarser level averages the noise
over the area that each pixel covers. Grain therefore sits in the same place in the preview and in the export, and gets
weaker when the picture is zoomed out, as in a reduced export.

## Noise reduction

Noise reduction runs before the retouch strokes, on the canonical image, so that clone sources are already clean. It
works on luma and chroma of the encoded values:

- **Luminance:** a bilateral filter. The spatial kernel has a fixed size in full-size pixels.
- **Color:** the chroma is averaged over small blocks, filtered with a bilateral filter that also looks at luma
  differences, and scaled back up with the full-size luma as a guide. Blocks cover the wide blotches of color noise
  cheaply, and the luma guide keeps color from bleeding across edges.

A bilateral filter weighs each neighbor by distance and by similarity:

```text
out(p) = Σ G(q − p)·exp(−|c(q) − c(p)|² / 2σ²)·c(q) / Σ weights
```

`DenoisePlan` in [detail_kernels.dart](../lib/render/graph/v2/detail_kernels.dart) computes all kernels and widths. On a
coarser level, `lodMatchedSigma` picks the kernel that leaves the same amount of noise as filtering at full size and
then reducing. The preview thus predicts how smooth the export will be.

## Local adjustments

[local_apply.frag](../assets/shaders/core/local_apply.frag) applies one local adjustment per pass:

```text
out = mix(in, adjust(in), c)
```

`c` is the mask, described in [masks-and-brushes.md](masks-and-brushes.md). The adjustment decodes to linear light and
applies exposure, white balance, the tone curve, saturation, and vibrance. The mix happens on encoded values. Pixels
with `c = 0` are returned unchanged.

Local saturation and vibrance work on linear light, unlike the global ones, so equal slider values don't give equal
results.

## Sharpening

Sharpening is the last step, at the output size. It changes luma only, which avoids colored edges:

```text
detail = Y − blur(Y, σ)
Y' = Y + amount · mask · detail
rgb ← rgb + (Y' − Y)
```

- `blur` is a separable Gaussian with `σ` equal to the radius slider in full-size pixels.
- `mask` depends on the masking slider. At zero, everything is sharpened. Higher values keep the effect on strong edges.
- Halo limit: the part of `Y'` that leaves the range of the 3×3 neighborhood is compressed softly, to `e·L / (e + L)`
  for an excess of `e`.

The kernels are discrete Gaussians (`discreteGaussianHalf`). Their variance is exactly `σ²` even when `σ` is below one
pixel, where a sampled Gaussian loses most of its effect. This keeps the effect alike between levels.

## Differences between preview levels

A coarser preview level averages pixels before the color math runs, and most of the math isn't linear. Exposure and
white balance match a reduced export closely. Fine detail with strong contrast, sharpening, and noise reduction can look
slightly different when zoomed out. At 1:1 the preview and the export compute the same pixels.

## Rules

- Bind the develop uniforms in `applyDocDevelopUniforms` only. Preview, export, and thumbnails share it.
- Add a tonal control as a step of `ToneParams`, not as another pass. Keep the slope positive.
- Keep the shared blocks of the shaders identical: tone curve, color distance, mask fold, and dithering.
  [architecture_test.dart](../test/architecture_test.dart) compares them.
- Keep a neutral setting an exact no-op.
