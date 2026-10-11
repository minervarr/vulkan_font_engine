// MSDF/MTSDF text: reconstructs a crisp, anti-aliased glyph edge from the
// multi-channel signed distance field (median of RGB), per Chlumsky. When the
// atlas is MTSDF (alpha = TRUE single-channel SDF; push.mtsdf == 1), heavily
// minified glyphs blend toward that true SDF — median(RGB) develops channel-
// conflict speckles below atlas resolution, the true SDF never does.
struct Push {
  float2 screen;
  float  pxRange;
  // Which kind of atlas is bound:
  //   0 = MSDF   (RGB field, constant alpha — a pre-baked v2 pair)
  //   1 = MTSDF  (RGB field + true single-channel SDF in alpha)
  //   2 = RASTER (R = 8-bit coverage, baked at the size it is drawn at)
  float  mtsdf;
  float2 atlasSize;
  float2 scroll;     // (unused in fragment; keeps push layout identical)
};

[[vk::push_constant]] ConstantBuffer<Push> push;

// An ARRAY sampler, always — a single-page atlas is bound as a one-layer array
// view and sampled at layer 0, which the spec defines identically to a plain 2D
// sample. One shader, one pipeline, whatever the atlas is.
[[vk::binding(0, 0)]] Sampler2DArray msdf;

// 1 when the colour attachment blends in linear light: an sRGB view of the
// swapchain image, or a float linear swapchain. 0 is the legacy UNORM (and
// PQ) path. Constant id 1, not 0 — id 0 is OUTPUT_ENCODE in the other
// shaders, and this file must not include output_encode.slang. The font
// engine's own Android slang compile does not have that include path, and a
// default of 0 leaves a pipeline that never sets the constant on the old
// encode. Renderer::createMsdfPipeline is what sets it.
//
// The two results are textCoverLinear and textCoverLegacy in
// framework/vk_canvas/core/text_cover.hh. That header is the tested copy.
[[vk::constant_id(1)]] const int LINEAR_SURFACE = 0;

float median(float r, float g, float b) {
  return max(min(r, g), min(max(r, g), b));
}

// Authored colours are display-referred sRGB. These are the IEC curve, the
// same one text_cover.hh uses. Kept here rather than included: see above.
float3 srgbToLinear(float3 c) {
  return select(c <= 0.04045,
                c / 12.92,
                pow((c + 0.055) / 1.055, 2.4));
}
float3 linearToSrgb(float3 c) {
  return select(c <= 0.0031308,
                c * 12.92,
                1.055 * pow(c, 1.0 / 2.4) - 0.055);
}

// Premultiplied coverage. The pipeline's colour source factor is ONE
// (createMsdfPipeline); these two are one change.
//
// LINEAR_SURFACE 0 — the attachment is UNORM, presented as SRGB_NONLINEAR,
// so fixed-function blend treats the stored bytes as linear. Encode the
// premultiplied source and let ONE / ONE_MINUS_SRC_ALPHA add it. Exact when
// the destination is black, which is why light type on a dark page stays
// the right weight (gamma SRC_ALPHA at 50% white is ~128, linear is ~178).
// On a chromatic or light page the destination's share is still attenuated
// in gamma, the edge goes pale, and a channel can clamp to white. That is
// the ring around pink type. This branch is the fallback for a device that
// cannot open an sRGB view, and for PQ.
//
// LINEAR_SURFACE 1 — the attachment is an sRGB view or a linear float
// surface. The hardware decodes the destination, blends in linear light, and
// (for sRGB) encodes on store. The source must already be linear. Encoding
// here as well would encode twice and wash the glyph out. Alpha is coverage
// and is not an sRGB quantity; the hardware does not convert it.
// select() rather than ?: — componentwise, and Slang deprecates the
// non-short-circuiting ?: for that.
float4 compositeCoverage(float3 srgbColor, float cov) {
  float3 lin = srgbToLinear(srgbColor) * cov;
  if (LINEAR_SURFACE != 0)
    return float4(lin, cov);
  return float4(linearToSrgb(lin), cov);
}

struct PSIn {
  float2 uv    : TEXCOORD0;
  float4 color : COLOR0;
  nointerpolation uint layer : TEXCOORD1;
};

[shader("fragment")]
float4 main(PSIn i) : SV_Target {
  float4 msd = msdf.Sample(float3(i.uv, (float)i.layer));

  // ── Raster path: the coverage is already the answer ──────────────────────
  //
  // A per-size raster cell holds true area coverage of the outline at the
  // exact size it is being drawn at, so there is no field to reconstruct and
  // no edge to sharpen — every line between here and `cov` below exists only
  // to turn a distance into a coverage that this atlas already stores. Doing
  // any of it anyway would filter an antialiased edge a second time.
  //
  // Note this also retires kTrueSdfAlphaTag: that hack stole vertex-alpha
  // precision to flag dense CJK glyphs whose median developed channel-conflict
  // blobs. Coverage has no channels to conflict, so vertex alpha is plain
  // alpha again.
  // THIS IS THE BRANCH MATRIX PLAYER RUNS. Its RasterFont reports
  // TextMode::Raster, so mtsdf == 2 on every text draw in that app; the MSDF
  // path below is never taken there.
  if (push.mtsdf > 1.5) {
    float rcov = i.color.a * msd.r;
    return compositeCoverage(i.color.rgb, rcov);
  }

  float  sd  = median(msd.r, msd.g, msd.b);

  // Canonical Chlumsky screen-px-range: convert the distance field's texel range to
  // the number of screen pixels it spans AT THIS fragment's scale, so the edge stays
  // exactly 1px-soft (razor sharp) at any zoom. `unitRange` is the field range in uv
  // units; `screenTexSize` is screen px per uv unit (from the per-axis derivative).
  // The 0.5*dot averages the two axes; the max(...,1) floor avoids over-sharpening
  // (shimmer) when the glyph is minified below the atlas resolution.
  float2 unitRange     = push.pxRange / push.atlasSize;
  float2 screenTexSize = 1.0 / max(fwidth(i.uv), 1e-8);
  float  rawRange      = 0.5 * dot(unitRange, screenTexSize);
  float  screenPxRange = max(rawRange, 1.0);

  // MTSDF small-size cleanup: once the field spans under ~2 screen px the
  // median's channel conflicts show as speckles; the alpha channel's true
  // SDF is artifact-free (its only cost — slightly rounded corners — is
  // invisible this small). Gated on push.mtsdf so pre-baked RGB-only
  // atlases (constant alpha) stay pixel-exact.
  //
  // Dense thin-stroked glyphs (CJK/Hangul/Kana) develop median channel-
  // conflict blobs in their margins over a much wider minification range
  // than the <2px threshold covers — visible as faint smudges that flicker
  // with sub-pixel scroll phase. The host tags those glyphs by emitting
  // vertex alpha just under 1.0 (see the emitter's kTrueSdfAlphaTag); they
  // render from the true SDF outright. Untagged (Latin) fragments keep the
  // original formula bit-exactly.
  bool trueSdfTagged = i.color.a < 0.9995;
  float t = push.mtsdf * (trueSdfTagged ? 1.0 : clamp(2.0 - rawRange, 0.0, 1.0));
  sd = lerp(sd, msd.a, t);

  float screenPxDist = screenPxRange * (sd - 0.5);
  float a = clamp(screenPxDist + 0.5, 0.0, 1.0);
  float cov = i.color.a * a;
  return compositeCoverage(i.color.rgb, cov);
}
