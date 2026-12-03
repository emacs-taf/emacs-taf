/* egfx_metal_macos.m --- Native macOS Metal rendering backend for L1 providers  -*- objc -*-

   Implements Metal (MSL) pipelines for the built-in `pixels' and `egfx-2d'
   providers strictly inside native/providers/ (includes only egfx_abi.h and
   egfx_providers_internal.h; zero core/ or emacs-module.h dependencies):
   - Process-wide cached MTLLibrary & MTLRenderPipelineStates (BGRA8Unorm
     onscreen CAMetalLayer + RGBA8Unorm offscreen snapshot)
   - Triple-buffered shared MTLBuffer rings (shapes, groups, instanced labels)
     with O(1) patch replay and zero CPU/GPU race
   - 2048x2048 shelf-packed text atlas texture with safe reset replacement
   - Synchronous offscreen RGBA8 snapshot without vertical flip or glReadPixels

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

#include "egfx_providers_internal.h"

#include <pthread.h>
#include <stdlib.h>
#include <string.h>

#define EGFX_MTL_INFLIGHT    3
#define EGFX_MTL_ATLAS_SIZE  2048
#define EGFX_MTL_IMG_SLOTS   128
#define EGFX_MTL_PATCH_RING  128

/* -------------------------------------------------------------------------
   MSL Shader Source (shared visual parity with HLSL SM 5.0 and SPIR-V 1.0)
   ------------------------------------------------------------------------- */

static NSString *const k_egfx_msl_src = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"\n"
"struct PxOut {\n"
"  float4 pos [[position]];\n"
"  float2 uv;\n"
"};\n"
"\n"
"vertex PxOut px_vs(uint vid [[vertex_id]]) {\n"
"  float2 p = float2((vid & 1u) ? 1.0f : -1.0f,\n"
"                    (vid & 2u) ? 1.0f : -1.0f);\n"
"  PxOut o;\n"
"  o.pos = float4(p, 0.0f, 1.0f);\n"
"  o.uv = float2(p.x * 0.5f + 0.5f, 0.5f - p.y * 0.5f);\n"
"  return o;\n"
"}\n"
"\n"
"fragment float4 px_fs(PxOut in [[stage_in]],\n"
"                      texture2d<float> u_tex [[texture(0)]],\n"
"                      sampler u_samp [[sampler(0)]]) {\n"
"  return u_tex.sample(u_samp, in.uv);\n"
"}\n"
"\n"
"struct D2Uniforms {\n"
"  float2 res;\n"
"  float  scale;\n"
"  int    base_idx;\n"
"};\n"
"\n"
"struct D2Out {\n"
"  float4 pos      [[position]];\n"
"  int    v_idx    [[flat]];\n"
"  float4 v_c0     [[flat]];\n"
"  float4 v_c1     [[flat]];\n"
"  float4 v_c2     [[flat]];\n"
"  float4 v_fill   [[flat]];\n"
"  float4 v_stroke [[flat]];\n"
"  float4 v_clip   [[flat]];\n"
"  float4 v_gxf    [[flat]];\n"
"  float4 v_gclip  [[flat]];\n"
"  float2 v_px;\n"
"  float2 v_wpx;\n"
"};\n"
"\n"
"vertex D2Out d2_vs(uint vid [[vertex_id]],\n"
"                   uint iid [[instance_id]],\n"
"                   constant D2Uniforms &u [[buffer(0)]],\n"
"                   device const float4 *cmds [[buffer(1)]],\n"
"                   device const float4 *groups [[buffer(2)]]) {\n"
"  D2Out o;\n"
"  int idx = u.base_idx + int(iid);\n"
"  o.v_idx = idx;\n"
"  uint base = uint(idx) * 9u;\n"
"  float4 c0 = cmds[base + 0u];\n"
"  float4 c1 = cmds[base + 1u];\n"
"  float4 c2 = cmds[base + 2u];\n"
"  float4 fill = cmds[base + 3u];\n"
"  float4 stroke = cmds[base + 4u];\n"
"  float4 clip = cmds[base + 5u];\n"
"  float4 c8 = cmds[base + 8u];\n"
"  uint gslot = uint(max(int(c8.x + 0.5f), 0));\n"
"  float4 gxf = groups[gslot * 2u + 0u];\n"
"  float4 gclip = groups[gslot * 2u + 1u];\n"
"  o.v_c0 = c0;\n"
"  o.v_c1 = c1;\n"
"  o.v_c2 = c2;\n"
"  o.v_fill = fill;\n"
"  o.v_stroke = stroke;\n"
"  o.v_clip = clip;\n"
"  o.v_gxf = gxf;\n"
"  o.v_gclip = gclip;\n"
"  if (gxf.w <= 0.001f) {\n"
"    o.pos = float4(2.0f, 2.0f, 0.0f, 1.0f);\n"
"    o.v_px = float2(0.0f); o.v_wpx = float2(0.0f);\n"
"    return o;\n"
"  }\n"
"  float gsc = max(gxf.z, 0.001f);\n"
"  int kind = int(c0.x + 0.5f);\n"
"  float pad = max(c2.z * 0.5f, 0.0f) + 3.0f / gsc;\n"
"  float2 log_res = u.res / max(u.scale, 0.001f);\n"
"  float2 bmin = float2(0.0f);\n"
"  float2 bmax = log_res;\n"
"  if (kind == 1 || kind == 2 || kind == 8) {\n"
"    bmin = float2(c0.y, c0.z) - pad;\n"
"    bmax = float2(c0.y + c0.w, c0.z + c1.x) + pad;\n"
"  } else if (kind == 9) {\n"
"    float margin = max(c1.y, 0.5f / gsc) * 2.5f + max(c1.z, 0.0f) + 3.0f / gsc;\n"
"    bmin = float2(c0.y, c0.z) - margin;\n"
"    bmax = float2(c0.y + c0.w, c0.z + c1.x) + margin;\n"
"  } else if (kind == 3 || kind == 7) {\n"
"    float r = c0.w + pad;\n"
"    bmin = float2(c0.y - r, c0.z - r);\n"
"    bmax = float2(c0.y + r, c0.z + r);\n"
"  } else if (kind == 4) {\n"
"    bmin = min(float2(c0.y, c0.z), float2(c0.w, c1.x)) - pad;\n"
"    bmax = max(float2(c0.y, c0.z), float2(c0.w, c1.x)) + pad;\n"
"  } else if (kind == 5) {\n"
"    float2 p0 = float2(c0.y, c0.z), p1 = float2(c0.w, c1.x);\n"
"    float2 p2 = float2(c1.y, c1.z), p3 = float2(c1.w, c2.x);\n"
"    bmin = min(min(p0, p1), min(p2, p3)) - pad;\n"
"    bmax = max(max(p0, p1), max(p2, p3)) + pad;\n"
"  } else if (kind == 6) {\n"
"    float2 a = float2(c0.y, c0.z), b = float2(c0.w, c1.x), c = float2(c1.y, c1.z);\n"
"    bmin = min(a, min(b, c)) - pad;\n"
"    bmax = max(a, max(b, c)) + pad;\n"
"  }\n"
"  float2 wmin = bmin * gxf.z + gxf.xy;\n"
"  float2 wmax = bmax * gxf.z + gxf.xy;\n"
"  if (wmax.x < 0.0f || wmax.y < 0.0f || wmin.x > log_res.x || wmin.y > log_res.y) {\n"
"    o.pos = float4(2.0f, 2.0f, 0.0f, 1.0f);\n"
"    o.v_px = float2(0.0f); o.v_wpx = float2(0.0f);\n"
"    return o;\n"
"  }\n"
"  if (gclip.z > 0.0f && gclip.w > 0.0f) {\n"
"    if (wmax.x < gclip.x || wmax.y < gclip.y || wmin.x > gclip.x + gclip.z || wmin.y > gclip.y + gclip.w) {\n"
"      o.pos = float4(2.0f, 2.0f, 0.0f, 1.0f);\n"
"      o.v_px = float2(0.0f); o.v_wpx = float2(0.0f);\n"
"      return o;\n"
"    }\n"
"  }\n"
"  float2 corner = float2((vid & 1u) ? 1.0f : 0.0f,\n"
"                         (vid & 2u) ? 1.0f : 0.0f);\n"
"  float2 lp = mix(bmin, bmax, corner);\n"
"  float2 wp = lp * gxf.z + gxf.xy;\n"
"  o.v_px = lp;\n"
"  o.v_wpx = wp;\n"
"  float2 ndc = (wp * u.scale / max(u.res, float2(1.0f))) * 2.0f - 1.0f;\n"
"  ndc.y = -ndc.y;\n"
"  o.pos = float4(ndc, 0.0f, 1.0f);\n"
"  return o;\n"
"}\n"
"\n"
"static inline float sdRoundBox(float2 p, float2 b, float r) {\n"
"  float2 q = abs(p) - b + r;\n"
"  return min(max(q.x, q.y), 0.0f) + length(max(q, 0.0f)) - r;\n"
"}\n"
"\n"
"static inline float sdSegment(float2 p, float2 a, float2 b) {\n"
"  float2 pa = p - a, ba = b - a;\n"
"  float h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-6f), 0.0f, 1.0f);\n"
"  return length(pa - ba * h);\n"
"}\n"
"\n"
"static inline float sdCubicApprox(float2 p, float2 p0, float2 p1, float2 p2, float2 p3) {\n"
"  float d = 1e9f;\n"
"  float2 prev = p0;\n"
"  for (int i = 1; i <= 16; i++) {\n"
"    float t = float(i) / 16.0f;\n"
"    float u = 1.0f - t;\n"
"    float2 cur = u*u*u*p0 + 3.0f*u*u*t*p1 + 3.0f*u*t*t*p2 + t*t*t*p3;\n"
"    d = min(d, sdSegment(p, prev, cur));\n"
"    prev = cur;\n"
"  }\n"
"  return d;\n"
"}\n"
"\n"
"static inline float sdTriangle(float2 p, float2 p0, float2 p1, float2 p2) {\n"
"  float2 e0 = p1 - p0, e1 = p2 - p1, e2 = p0 - p2;\n"
"  float2 v0 = p - p0, v1 = p - p1, v2 = p - p2;\n"
"  float2 pq0 = v0 - e0 * clamp(dot(v0, e0) / max(dot(e0, e0), 1e-6f), 0.0f, 1.0f);\n"
"  float2 pq1 = v1 - e1 * clamp(dot(v1, e1) / max(dot(e1, e1), 1e-6f), 0.0f, 1.0f);\n"
"  float2 pq2 = v2 - e2 * clamp(dot(v2, e2) / max(dot(e2, e2), 1e-6f), 0.0f, 1.0f);\n"
"  float s = sign(e0.x * e2.y - e0.y * e2.x);\n"
"  float2 d = min(min(float2(dot(pq0, pq0), s * (v0.x * e0.y - v0.y * e0.x)),\n"
"                     float2(dot(pq1, pq1), s * (v1.x * e1.y - v1.y * e1.x))),\n"
"                     float2(dot(pq2, pq2), s * (v2.x * e2.y - v2.y * e2.x)));\n"
"  return -sqrt(d.x) * sign(d.y);\n"
"}\n"
"\n"
"static inline float sdArcWedge(float2 p, float r_out, float r_in, float a0, float sweep) {\n"
"  float sw = clamp(sweep, 0.0f, 6.2831853f);\n"
"  float len_p = length(p);\n"
"  float d_rad = (r_in > 0.0f) ? max(len_p - r_out, r_in - len_p) : (len_p - r_out);\n"
"  if (sw >= 6.282f) return d_rad;\n"
"  float mid = a0 + sw * 0.5f;\n"
"  float half_sw = sw * 0.5f;\n"
"  float cs = cos(-mid), sn = sin(-mid);\n"
"  float2 q = float2(cs * p.x - sn * p.y, abs(sn * p.x + cs * p.y));\n"
"  float2 dir = float2(cos(half_sw), sin(half_sw));\n"
"  float m = length(q - dir * clamp(dot(q, dir), max(r_in, 0.0f), r_out));\n"
"  float side = sign(dir.x * q.y - dir.y * q.x);\n"
"  return max(d_rad, m * side);\n"
"}\n"
"\n"
"fragment float4 d2_fs(D2Out in [[stage_in]],\n"
"                      constant D2Uniforms &u [[buffer(0)]],\n"
"                      device const float4 *cmds [[buffer(1)]],\n"
"                      texture2d<float> u_font [[texture(0)]]) {\n"
"  if (in.v_gclip.z > 0.0f && in.v_gclip.w > 0.0f) {\n"
"    if (in.v_wpx.x < in.v_gclip.x || in.v_wpx.y < in.v_gclip.y\n"
"        || in.v_wpx.x > in.v_gclip.x + in.v_gclip.z || in.v_wpx.y > in.v_gclip.y + in.v_gclip.w)\n"
"      return float4(0.0f);\n"
"  }\n"
"  float4 clip = in.v_clip;\n"
"  if (clip.z > 0.0f && clip.w > 0.0f) {\n"
"    if (in.v_px.x < clip.x || in.v_px.y < clip.y\n"
"        || in.v_px.x > clip.x + clip.z || in.v_px.y > clip.y + clip.w)\n"
"      return float4(0.0f);\n"
"  }\n"
"  float4 c0 = in.v_c0;\n"
"  float4 c1 = in.v_c1;\n"
"  float4 c2 = in.v_c2;\n"
"  float4 fill = in.v_fill;\n"
"  float4 stroke = in.v_stroke;\n"
"  float gsc = max(in.v_gxf.z, 0.001f);\n"
"  float gop = in.v_gxf.w;\n"
"  int kind = int(c0.x + 0.5f);\n"
"  if (kind == 9) {\n"
"    float blur = max(c1.y, 0.5f / gsc);\n"
"    float spread = c1.z;\n"
"    float2 half_sz = max(float2(c0.w, c1.x) * 0.5f + float2(spread), float2(0.5f / gsc));\n"
"    float2 center = float2(c0.y, c0.z) + float2(c0.w, c1.x) * 0.5f;\n"
"    float r = min(max(c2.y + spread, 0.0f), min(half_sz.x, half_sz.y));\n"
"    float d = sdRoundBox(in.v_px - center, half_sz, r);\n"
"    float sigma = max(blur * 0.55f, 0.5f / gsc);\n"
"    float e = exp(-1.6f * clamp(d / sigma, -10.0f, 10.0f));\n"
"    float a = fill.a * gop * (e / (1.0f + e));\n"
"    return (a <= 0.002f) ? float4(0.0f) : float4(fill.rgb, a);\n"
"  }\n"
"  int grad_mode = int(c2.w + 0.5f);\n"
"  if (grad_mode != 0) {\n"
"    uint base = uint(in.v_idx) * 9u;\n"
"    float4 gp = cmds[base + 6u];\n"
"    float4 gc = cmds[base + 7u];\n"
"    if (grad_mode == 1) {\n"
"      float2 d0 = gp.zw - gp.xy;\n"
"      float t = clamp(dot(in.v_px - gp.xy, d0) / max(dot(d0, d0), 1e-6f), 0.0f, 1.0f);\n"
"      fill = mix(fill, gc, t);\n"
"    } else if (grad_mode == 2) {\n"
"      float t = clamp(length(in.v_px - gp.xy) / max(gp.z, 1e-6f), 0.0f, 1.0f);\n"
"      fill = mix(fill, gc, t);\n"
"    }\n"
"  }\n"
"  fill.a *= gop;\n"
"  stroke.a *= gop;\n"
"  if (kind == 8) {\n"
"    float2 uv = (in.v_px - float2(c0.y, c0.z)) / max(float2(c0.w, c1.x), float2(1e-4f));\n"
"    if (uv.x < 0.0f || uv.x >= 1.0f || uv.y < 0.0f || uv.y >= 1.0f) return float4(0.0f);\n"
"    int ch = clamp(int(c2.y + 0.5f) - 32, 0, 94);\n"
"    int gx = clamp(int(floor(uv.x * 8.0f)), 0, 7);\n"
"    int gy = clamp(int(floor(uv.y * 8.0f)), 0, 7);\n"
"    float a = u_font.read(uint2(uint(ch * 8 + gx), uint(gy))).r;\n"
"    return (a <= 0.1f) ? float4(0.0f) : float4(fill.rgb, fill.a * a);\n"
"  }\n"
"  float aa = (0.75f / max(u.scale, 1.0f)) / gsc;\n"
"  float lw = c2.z;\n"
"  float d = 1e6f;\n"
"  bool stroked_only = false;\n"
"  if (kind == 1 || kind == 2) {\n"
"    float2 half_sz = float2(c0.w, c1.x) * 0.5f;\n"
"    float2 center = float2(c0.y, c0.z) + half_sz;\n"
"    float r = (kind == 2) ? min(c2.y, min(half_sz.x, half_sz.y)) : 0.0f;\n"
"    d = sdRoundBox(in.v_px - center, half_sz, r);\n"
"  } else if (kind == 3) {\n"
"    d = length(in.v_px - float2(c0.y, c0.z)) - c0.w;\n"
"  } else if (kind == 4) {\n"
"    d = sdSegment(in.v_px, float2(c0.y, c0.z), float2(c0.w, c1.x)) - max(lw * 0.5f, 0.5f / gsc);\n"
"    stroked_only = true;\n"
"  } else if (kind == 5) {\n"
"    d = sdCubicApprox(in.v_px, float2(c0.y, c0.z), float2(c0.w, c1.x),\n"
"                      float2(c1.y, c1.z), float2(c1.w, c2.x)) - max(lw * 0.5f, 0.5f / gsc);\n"
"    stroked_only = true;\n"
"  } else if (kind == 6) {\n"
"    d = sdTriangle(in.v_px, float2(c0.y, c0.z), float2(c0.w, c1.x), float2(c1.y, c1.z));\n"
"  } else if (kind == 7) {\n"
"    d = sdArcWedge(in.v_px - float2(c0.y, c0.z), c0.w, c1.x, c1.y, c1.z);\n"
"  }\n"
"  float4 col = float4(0.0f);\n"
"  if (stroked_only) {\n"
"    float a = 1.0f - smoothstep(-aa, aa, d);\n"
"    col = float4(stroke.rgb, stroke.a * a);\n"
"  } else {\n"
"    float edge_lo = (kind == 6) ? 0.0f : -aa;\n"
"    float fill_a = (fill.a > 0.0f) ? (1.0f - smoothstep(edge_lo, aa, d)) * fill.a : 0.0f;\n"
"    col = float4(fill.rgb, fill_a);\n"
"    if (stroke.a > 0.0f && lw > 0.0f) {\n"
"      float sd = abs(d) - lw * 0.5f;\n"
"      float sa = (1.0f - smoothstep(-aa, aa, sd)) * stroke.a;\n"
"      col.rgb = mix(col.rgb, stroke.rgb, sa / max(sa + col.a * (1.0f - sa), 1e-5f));\n"
"      col.a = sa + col.a * (1.0f - sa);\n"
"    }\n"
"  }\n"
"  return (col.a <= 0.001f) ? float4(0.0f) : col;\n"
"}\n"
"\n"
"struct ImgUniforms {\n"
"  float4 rect;\n"
"  float4 clip;\n"
"  float2 res;\n"
"  float  scale;\n"
"  float  radius;\n"
"  float  opacity;\n"
"  float  _pad0;\n"
"  float  _pad1;\n"
"  float  _pad2;\n"
"};\n"
"\n"
"struct ImgOut {\n"
"  float4 pos [[position]];\n"
"  float2 uv;\n"
"  float2 px;\n"
"};\n"
"\n"
"vertex ImgOut img_vs(uint vid [[vertex_id]],\n"
"                     constant ImgUniforms &u [[buffer(0)]]) {\n"
"  float2 c = float2((vid & 1u) ? 1.0f : 0.0f,\n"
"                    (vid & 2u) ? 1.0f : 0.0f);\n"
"  ImgOut o;\n"
"  o.uv = c;\n"
"  float2 lp = u.rect.xy + c * u.rect.zw;\n"
"  o.px = lp;\n"
"  float2 ndc = (lp * u.scale / max(u.res, float2(1.0f))) * 2.0f - 1.0f;\n"
"  ndc.y = -ndc.y;\n"
"  o.pos = float4(ndc, 0.0f, 1.0f);\n"
"  return o;\n"
"}\n"
"\n"
"fragment float4 img_fs(ImgOut in [[stage_in]],\n"
"                       constant ImgUniforms &u [[buffer(0)]],\n"
"                       texture2d<float> u_tex [[texture(0)]],\n"
"                       sampler u_samp [[sampler(0)]]) {\n"
"  if (u.clip.z > 0.0f && u.clip.w > 0.0f) {\n"
"    if (in.px.x < u.clip.x || in.px.y < u.clip.y\n"
"        || in.px.x > u.clip.x + u.clip.z || in.px.y > u.clip.y + u.clip.w)\n"
"      return float4(0.0f);\n"
"  }\n"
"  float4 texel = u_tex.sample(u_samp, in.uv);\n"
"  float alpha = texel.a * u.opacity;\n"
"  if (u.radius > 0.0f) {\n"
"    float2 half_sz = u.rect.zw * 0.5f;\n"
"    float2 center = u.rect.xy + half_sz;\n"
"    float r = min(u.radius, min(half_sz.x, half_sz.y));\n"
"    float d = sdRoundBox(in.px - center, half_sz, r);\n"
"    float aa = 0.75f / max(u.scale, 1.0f);\n"
"    alpha *= 1.0f - smoothstep(-aa, aa, d);\n"
"  }\n"
"  return (alpha <= 0.004f) ? float4(0.0f) : float4(texel.rgb, alpha);\n"
"}\n"
"\n"
"struct LblUniforms {\n"
"  float2 res;\n"
"  float  scale;\n"
"  float  _pad;\n"
"};\n"
"\n"
"struct LblOut {\n"
"  float4 pos        [[position]];\n"
"  float2 uv;\n"
"  float2 px;\n"
"  float4 col        [[flat]];\n"
"  float4 clip       [[flat]];\n"
"  float  is_color   [[flat]];\n"
"};\n"
"\n"
"vertex LblOut lbl_vs(uint vid [[vertex_id]],\n"
"                     uint iid [[instance_id]],\n"
"                     constant LblUniforms &u [[buffer(0)]],\n"
"                     device const float4 *lcmds [[buffer(1)]]) {\n"
"  uint base = iid * 4u;\n"
"  float4 rect = lcmds[base + 0u];\n"
"  float4 uvr  = lcmds[base + 1u];\n"
"  LblOut o;\n"
"  o.col = lcmds[base + 2u];\n"
"  o.clip = lcmds[base + 3u];\n"
"  o.is_color = (uvr.z < 0.0f) ? 1.0f : 0.0f;\n"
"  float du = abs(uvr.z);\n"
"  float2 c = float2((vid & 1u) ? 1.0f : 0.0f,\n"
"                    (vid & 2u) ? 1.0f : 0.0f);\n"
"  o.uv = uvr.xy + c * float2(du, uvr.w);\n"
"  float2 lp = rect.xy + c * rect.zw;\n"
"  o.px = lp;\n"
"  float2 ndc = (lp * u.scale / max(u.res, float2(1.0f))) * 2.0f - 1.0f;\n"
"  ndc.y = -ndc.y;\n"
"  o.pos = float4(ndc, 0.0f, 1.0f);\n"
"  return o;\n"
"}\n"
"\n"
"fragment float4 lbl_fs(LblOut in [[stage_in]],\n"
"                       texture2d<float> u_tex [[texture(0)]],\n"
"                       sampler u_samp [[sampler(0)]]) {\n"
"  if (in.clip.z > 0.0f && in.clip.w > 0.0f) {\n"
"    if (in.px.x < in.clip.x || in.px.y < in.clip.y\n"
"        || in.px.x > in.clip.x + in.clip.z || in.px.y > in.clip.y + in.clip.w)\n"
"      return float4(0.0f);\n"
"  }\n"
"  float4 t = u_tex.sample(u_samp, in.uv);\n"
"  float a = t.a * in.col.a;\n"
"  if (a <= 0.004f) return float4(0.0f);\n"
"  float3 rgb = (in.is_color > 0.5f) ? t.rgb : in.col.rgb;\n"
"  return float4(rgb, a);\n"
"}\n";

/* -------------------------------------------------------------------------
   Shared per-device compiled pipeline & sampler cache
   ------------------------------------------------------------------------- */

typedef struct {
	id<MTLDevice> device;
	id<MTLCommandQueue> queue;
	id<MTLSamplerState> linear_samp;
	id<MTLRenderPipelineState> px_bgra;
	id<MTLRenderPipelineState> px_rgba;
	id<MTLRenderPipelineState> d2_bgra;
	id<MTLRenderPipelineState> d2_rgba;
	id<MTLRenderPipelineState> img_bgra;
	id<MTLRenderPipelineState> img_rgba;
	id<MTLRenderPipelineState> lbl_bgra;
	id<MTLRenderPipelineState> lbl_rgba;
	bool ready;
} egfx_mtl_shared_t;

static pthread_mutex_t g_mtl_mu = PTHREAD_MUTEX_INITIALIZER;
static egfx_mtl_shared_t g_mtl;

static id<MTLRenderPipelineState>
mtl_make_pipe (id<MTLDevice> dev, id<MTLLibrary> lib,
               NSString *vs_name, NSString *fs_name, MTLPixelFormat fmt)
{
	id<MTLFunction> vf = [lib newFunctionWithName:vs_name];
	id<MTLFunction> ff = [lib newFunctionWithName:fs_name];
	if (!vf || !ff)
		return nil;
	MTLRenderPipelineDescriptor *desc = [[MTLRenderPipelineDescriptor alloc] init];
	desc.vertexFunction = vf;
	desc.fragmentFunction = ff;
	MTLRenderPipelineColorAttachmentDescriptor *ca = desc.colorAttachments[0];
	ca.pixelFormat = fmt;
	ca.blendingEnabled = YES;
	ca.rgbBlendOperation = MTLBlendOperationAdd;
	ca.alphaBlendOperation = MTLBlendOperationAdd;
	ca.sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
	ca.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
	ca.sourceAlphaBlendFactor = MTLBlendFactorOne;
	ca.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
	NSError *err = nil;
	id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:desc error:&err];
	return pso;
}

static egfx_mtl_shared_t *
mtl_get_shared (id<MTLDevice> dev)
{
	if (!dev)
		return NULL;
	pthread_mutex_lock(&g_mtl_mu);
	if (g_mtl.ready && g_mtl.device == dev) {
		pthread_mutex_unlock(&g_mtl_mu);
		return &g_mtl;
	}
	@autoreleasepool {
		NSError *err = nil;
		id<MTLLibrary> lib = [dev newLibraryWithSource:k_egfx_msl_src options:nil error:&err];
		if (!lib) {
			pthread_mutex_unlock(&g_mtl_mu);
			return NULL;
		}
		id<MTLCommandQueue> q = [dev newCommandQueue];
		MTLSamplerDescriptor *sd = [[MTLSamplerDescriptor alloc] init];
		sd.minFilter = MTLSamplerMinMagFilterLinear;
		sd.magFilter = MTLSamplerMinMagFilterLinear;
		sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
		sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
		id<MTLSamplerState> samp = [dev newSamplerStateWithDescriptor:sd];

		id<MTLRenderPipelineState> px_b  = mtl_make_pipe(dev, lib, @"px_vs",  @"px_fs",  MTLPixelFormatBGRA8Unorm);
		id<MTLRenderPipelineState> px_r  = mtl_make_pipe(dev, lib, @"px_vs",  @"px_fs",  MTLPixelFormatRGBA8Unorm);
		id<MTLRenderPipelineState> d2_b  = mtl_make_pipe(dev, lib, @"d2_vs",  @"d2_fs",  MTLPixelFormatBGRA8Unorm);
		id<MTLRenderPipelineState> d2_r  = mtl_make_pipe(dev, lib, @"d2_vs",  @"d2_fs",  MTLPixelFormatRGBA8Unorm);
		id<MTLRenderPipelineState> img_b = mtl_make_pipe(dev, lib, @"img_vs", @"img_fs", MTLPixelFormatBGRA8Unorm);
		id<MTLRenderPipelineState> img_r = mtl_make_pipe(dev, lib, @"img_vs", @"img_fs", MTLPixelFormatRGBA8Unorm);
		id<MTLRenderPipelineState> lbl_b = mtl_make_pipe(dev, lib, @"lbl_vs", @"lbl_fs", MTLPixelFormatBGRA8Unorm);
		id<MTLRenderPipelineState> lbl_r = mtl_make_pipe(dev, lib, @"lbl_vs", @"lbl_fs", MTLPixelFormatRGBA8Unorm);

		if (!q || !samp || !px_b || !px_r || !d2_b || !d2_r || !img_b || !img_r || !lbl_b || !lbl_r) {
			pthread_mutex_unlock(&g_mtl_mu);
			return NULL;
		}
		g_mtl.device = dev;
		g_mtl.queue = q;
		g_mtl.linear_samp = samp;
		g_mtl.px_bgra = px_b;
		g_mtl.px_rgba = px_r;
		g_mtl.d2_bgra = d2_b;
		g_mtl.d2_rgba = d2_r;
		g_mtl.img_bgra = img_b;
		g_mtl.img_rgba = img_r;
		g_mtl.lbl_bgra = lbl_b;
		g_mtl.lbl_rgba = lbl_r;
		g_mtl.ready = true;
	}
	pthread_mutex_unlock(&g_mtl_mu);
	return &g_mtl;
}

static id<MTLTexture>
mtl_ensure_offscreen_rt (id<MTLDevice> dev, id<MTLTexture> __strong *slot,
                         int *cur_w, int *cur_h, int w, int h)
{
	if (*slot && *cur_w == w && *cur_h == h)
		return *slot;
	MTLTextureDescriptor *td = [MTLTextureDescriptor
		texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
		                             width:(NSUInteger) w
		                            height:(NSUInteger) h
		                         mipmapped:NO];
	td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	td.storageMode = dev.hasUnifiedMemory ? MTLStorageModeShared : MTLStorageModeManaged;
	id<MTLTexture> t = [dev newTextureWithDescriptor:td];
	*slot = t;
	*cur_w = t ? w : 0;
	*cur_h = t ? h : 0;
	return t;
}

/* -------------------------------------------------------------------------
   Metal Backend for `pixels' Provider
   ------------------------------------------------------------------------- */

struct egfx_gpu_px {
	egfx_mtl_shared_t *sh;
	__unsafe_unretained CAMetalLayer *layer;
	id<MTLTexture> texs[EGFX_MTL_INFLIGHT];
	int tex_w[EGFX_MTL_INFLIGHT];
	int tex_h[EGFX_MTL_INFLIGHT];
	int cur_tex;
	bool has_tex;
	id<MTLTexture> grab_tex;
	int grab_w;
	int grab_h;
};

egfx_gpu_px_t *
egfx_gpu_px_create (const egfx_gpu_desc_t *gpu)
{
	if (!gpu || gpu->api != EGFX_GPU_METAL || !gpu->metal_device || !gpu->metal_layer)
		return NULL;
	id<MTLDevice> dev = (__bridge id<MTLDevice>) gpu->metal_device;
	egfx_mtl_shared_t *sh = mtl_get_shared(dev);
	if (!sh)
		return NULL;
	egfx_gpu_px_t *m = calloc(1, sizeof *m);
	if (!m)
		return NULL;
	m->sh = sh;
	m->layer = (__bridge CAMetalLayer *) gpu->metal_layer;
	return m;
}

void
egfx_gpu_px_resize (egfx_gpu_px_t *m, int phys_w, int phys_h)
{
	(void) m; (void) phys_w; (void) phys_h;
}

void
egfx_gpu_px_upload (egfx_gpu_px_t *m, const uint8_t *rgba, int w, int h)
{
	if (!m || !rgba || w <= 0 || h <= 0)
		return;
	@autoreleasepool {
		int s = (m->cur_tex + 1) % EGFX_MTL_INFLIGHT;
		if (!m->texs[s] || m->tex_w[s] != w || m->tex_h[s] != h) {
			MTLTextureDescriptor *td = [MTLTextureDescriptor
				texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
				                             width:(NSUInteger) w
				                            height:(NSUInteger) h
				                         mipmapped:NO];
			td.usage = MTLTextureUsageShaderRead;
			td.storageMode = m->sh->device.hasUnifiedMemory
				? MTLStorageModeShared : MTLStorageModeManaged;
			m->texs[s] = [m->sh->device newTextureWithDescriptor:td];
			m->tex_w[s] = m->texs[s] ? w : 0;
			m->tex_h[s] = m->texs[s] ? h : 0;
		}
		if (m->texs[s]) {
			[m->texs[s] replaceRegion:MTLRegionMake2D(0, 0, (NSUInteger) w, (NSUInteger) h)
			              mipmapLevel:0
			                withBytes:rgba
			              bytesPerRow:(NSUInteger) w * 4u];
			m->cur_tex = s;
			m->has_tex = true;
		}
	}
}

static bool
mtl_px_encode (egfx_gpu_px_t *m, id<MTLTexture> target, bool is_rgba_rt,
               int phys_w, int phys_h, const float clear_rgba[4],
               id<CAMetalDrawable> drawable, uint8_t *grab_dst)
{
	id<MTLCommandBuffer> cmd = [m->sh->queue commandBuffer];
	if (!cmd)
		return false;
	double ca = clear_rgba[3];
	MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
	rpd.colorAttachments[0].texture = target;
	rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
	rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
	rpd.colorAttachments[0].clearColor = MTLClearColorMake(
		clear_rgba[0] * ca, clear_rgba[1] * ca, clear_rgba[2] * ca, ca);

	id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rpd];
	if (!enc)
		return false;
	MTLViewport vp = { 0.0, 0.0, (double) phys_w, (double) phys_h, 0.0, 1.0 };
	[enc setViewport:vp];
	id<MTLTexture> src_tex = m->has_tex ? m->texs[m->cur_tex] : nil;
	if (src_tex) {
		[enc setRenderPipelineState:is_rgba_rt ? m->sh->px_rgba : m->sh->px_bgra];
		[enc setFragmentTexture:src_tex atIndex:0];
		[enc setFragmentSamplerState:m->sh->linear_samp atIndex:0];
		[enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
	}
	[enc endEncoding];

	if (grab_dst) {
		if (!m->sh->device.hasUnifiedMemory) {
			id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
			[blit synchronizeResource:target];
			[blit endEncoding];
		}
		[cmd commit];
		[cmd waitUntilCompleted];
		[target getBytes:grab_dst
		     bytesPerRow:(NSUInteger) phys_w * 4u
		      fromRegion:MTLRegionMake2D(0, 0, (NSUInteger) phys_w, (NSUInteger) phys_h)
		     mipmapLevel:0];
		return true;
	}
	if (drawable)
		[cmd presentDrawable:drawable];
	[cmd commit];
	return true;
}

bool
egfx_gpu_px_render (egfx_gpu_px_t *m, int phys_w, int phys_h, const float clear_rgba[4])
{
	if (!m || !m->layer || phys_w <= 0 || phys_h <= 0)
		return false;
	@autoreleasepool {
		id<CAMetalDrawable> drawable = [m->layer nextDrawable];
		if (!drawable || !drawable.texture)
			return false;
		return mtl_px_encode(m, drawable.texture, false, phys_w, phys_h,
		                     clear_rgba, drawable, NULL);
	}
}

bool
egfx_gpu_px_grab (egfx_gpu_px_t *m, int w, int h,
                  const float clear_rgba[4], uint8_t *dst_rgba)
{
	if (!m || !dst_rgba || w <= 0 || h <= 0)
		return false;
	@autoreleasepool {
		id<MTLTexture> rt = mtl_ensure_offscreen_rt(
			m->sh->device, &m->grab_tex, &m->grab_w, &m->grab_h, w, h);
		if (!rt)
			return false;
		return mtl_px_encode(m, rt, true, w, h, clear_rgba, nil, dst_rgba);
	}
}

void
egfx_gpu_px_destroy (egfx_gpu_px_t *m)
{
	if (!m)
		return;
	@autoreleasepool {
		for (int i = 0; i < EGFX_MTL_INFLIGHT; i++)
			m->texs[i] = nil;
		m->grab_tex = nil;
	}
	free(m);
}

/* -------------------------------------------------------------------------
   Metal Backend for `egfx-2d' Provider
   ------------------------------------------------------------------------- */

typedef struct {
	float res[2];
	float scale;
	int32_t base_idx;
} mtl_d2_uniforms_t;

typedef struct {
	float rect[4];
	float clip[4];
	float res[2];
	float scale;
	float radius;
	float opacity;
	float pad[3];
} mtl_img_uniforms_t;

typedef struct {
	float res[2];
	float scale;
	float pad;
} mtl_lbl_uniforms_t;

typedef struct {
	uint64_t gen;
	int gl_idx;
} mtl_patch_entry_t;

struct egfx_gpu_2d {
	egfx_mtl_shared_t *sh;
	__unsafe_unretained CAMetalLayer *layer;
	dispatch_semaphore_t inflight_sem;
	int frame_slot;

	id<MTLTexture> font_tex;
	id<MTLTexture> atlas_tex;
	id<MTLTexture> img_texs[EGFX_MTL_IMG_SLOTS];

	/* CPU mirror + triple-buffered shared GPU rings */
	float *shapes_cpu;
	int shapes_count;
	int shapes_cap;
	uint64_t shapes_gen;
	uint64_t shapes_full_gen;
	mtl_patch_entry_t patch_log[EGFX_MTL_PATCH_RING];
	int patch_log_head;

	id<MTLBuffer> shape_bufs[EGFX_MTL_INFLIGHT];
	size_t shape_buf_caps[EGFX_MTL_INFLIGHT];
	uint64_t shape_buf_gen[EGFX_MTL_INFLIGHT];
	uint64_t shape_buf_full_gen[EGFX_MTL_INFLIGHT];

	float *groups_cpu;
	int groups_count;
	int groups_cap;
	uint64_t groups_gen;
	id<MTLBuffer> group_bufs[EGFX_MTL_INFLIGHT];
	size_t group_buf_caps[EGFX_MTL_INFLIGHT];
	uint64_t group_buf_gen[EGFX_MTL_INFLIGHT];

	id<MTLBuffer> label_bufs[EGFX_MTL_INFLIGHT];
	size_t label_buf_caps[EGFX_MTL_INFLIGHT];
	size_t frame_label_off;

	/* Offscreen grab target */
	id<MTLTexture> grab_tex;
	int grab_w;
	int grab_h;

	/* Active frame encoding state */
	bool in_frame;
	bool frame_offscreen;
	int active_slot;
	id<CAMetalDrawable> cur_drawable;
	id<MTLTexture> cur_target;
	id<MTLCommandBuffer> cur_cmd;
	id<MTLRenderCommandEncoder> cur_enc;
};

static id<MTLTexture>
mtl_create_font_tex (id<MTLDevice> dev, const uint8_t font8x8[95][8])
{
	const int w = 95 * 8, h = 8;
	uint8_t *px = calloc((size_t) w * (size_t) h, 1);
	if (!px)
		return nil;
	for (int ch = 0; ch < 95; ch++) {
		for (int row = 0; row < 8; row++) {
			uint8_t bits = font8x8[ch][row];
			for (int col = 0; col < 8; col++)
				px[row * w + ch * 8 + col] = (bits & (0x80u >> col)) ? 255 : 0;
		}
	}
	MTLTextureDescriptor *td = [MTLTextureDescriptor
		texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
		                             width:(NSUInteger) w
		                            height:(NSUInteger) h
		                         mipmapped:NO];
	td.usage = MTLTextureUsageShaderRead;
	td.storageMode = dev.hasUnifiedMemory ? MTLStorageModeShared : MTLStorageModeManaged;
	id<MTLTexture> t = [dev newTextureWithDescriptor:td];
	if (t) {
		[t replaceRegion:MTLRegionMake2D(0, 0, (NSUInteger) w, (NSUInteger) h)
		     mipmapLevel:0
		       withBytes:px
		     bytesPerRow:(NSUInteger) w];
	}
	free(px);
	return t;
}

static id<MTLTexture>
mtl_create_atlas_tex (id<MTLDevice> dev)
{
	MTLTextureDescriptor *td = [MTLTextureDescriptor
		texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
		                             width:EGFX_MTL_ATLAS_SIZE
		                            height:EGFX_MTL_ATLAS_SIZE
		                         mipmapped:NO];
	td.usage = MTLTextureUsageShaderRead;
	td.storageMode = dev.hasUnifiedMemory ? MTLStorageModeShared : MTLStorageModeManaged;
	return [dev newTextureWithDescriptor:td];
}

egfx_gpu_2d_t *
egfx_gpu_2d_create (const egfx_gpu_desc_t *gpu, const uint8_t font8x8[95][8])
{
	if (!gpu || gpu->api != EGFX_GPU_METAL || !gpu->metal_device || !gpu->metal_layer)
		return NULL;
	id<MTLDevice> dev = (__bridge id<MTLDevice>) gpu->metal_device;
	egfx_mtl_shared_t *sh = mtl_get_shared(dev);
	if (!sh)
		return NULL;
	egfx_gpu_2d_t *m = calloc(1, sizeof *m);
	if (!m)
		return NULL;
	m->sh = sh;
	m->layer = (__bridge CAMetalLayer *) gpu->metal_layer;
	m->inflight_sem = dispatch_semaphore_create(EGFX_MTL_INFLIGHT);
	@autoreleasepool {
		m->font_tex = mtl_create_font_tex(dev, font8x8);
		if (!m->font_tex) {
			egfx_gpu_2d_destroy(m);
			return NULL;
		}
		/* Seed identity group slot 0 so immediate mode is valid immediately. */
		float id_grp[8] = { 0.0f, 0.0f, 1.0f, 1.0f, 0.0f, 0.0f, 0.0f, 0.0f };
		egfx_gpu_2d_upload_groups(m, id_grp, 1);
	}
	return m;
}

void
egfx_gpu_2d_resize (egfx_gpu_2d_t *m, int phys_w, int phys_h)
{
	(void) m; (void) phys_w; (void) phys_h;
}

void
egfx_gpu_2d_upload_shapes (egfx_gpu_2d_t *m, const float *packed, int count)
{
	if (!m)
		return;
	if (count <= 0 || !packed) {
		m->shapes_count = 0;
		m->shapes_gen++;
		m->shapes_full_gen = m->shapes_gen;
		return;
	}
	if (count > m->shapes_cap) {
		int ncap = m->shapes_cap ? m->shapes_cap * 2 : 64;
		while (ncap < count) ncap *= 2;
		float *nb = realloc(m->shapes_cpu, (size_t) ncap * 36u * sizeof(float));
		if (!nb)
			return;
		m->shapes_cpu = nb;
		m->shapes_cap = ncap;
	}
	memcpy(m->shapes_cpu, packed, (size_t) count * 36u * sizeof(float));
	m->shapes_count = count;
	m->shapes_gen++;
	m->shapes_full_gen = m->shapes_gen;
}

void
egfx_gpu_2d_patch_shape_row (egfx_gpu_2d_t *m, int gl_idx, const float row36[36])
{
	if (!m || !m->shapes_cpu || gl_idx < 0 || gl_idx >= m->shapes_count || !row36)
		return;
	memcpy(m->shapes_cpu + (size_t) gl_idx * 36u, row36, 36u * sizeof(float));
	m->shapes_gen++;
	m->patch_log[m->patch_log_head].gen = m->shapes_gen;
	m->patch_log[m->patch_log_head].gl_idx = gl_idx;
	m->patch_log_head = (m->patch_log_head + 1) & (EGFX_MTL_PATCH_RING - 1);
}

void
egfx_gpu_2d_upload_groups (egfx_gpu_2d_t *m, const float *buf8, int count)
{
	if (!m || count <= 0 || !buf8)
		return;
	if (count > m->groups_cap) {
		int ncap = m->groups_cap ? m->groups_cap * 2 : 32;
		while (ncap < count) ncap *= 2;
		float *nb = realloc(m->groups_cpu, (size_t) ncap * 8u * sizeof(float));
		if (!nb)
			return;
		m->groups_cpu = nb;
		m->groups_cap = ncap;
	}
	memcpy(m->groups_cpu, buf8, (size_t) count * 8u * sizeof(float));
	m->groups_count = count;
	m->groups_gen++;
}

void
egfx_gpu_2d_atlas_reset (egfx_gpu_2d_t *m)
{
	if (!m)
		return;
	@autoreleasepool {
		/* Replace with a fresh texture on next upload so any in-flight command
		   buffer referencing the previous atlas remains valid under ARC. */
		m->atlas_tex = nil;
	}
}

void
egfx_gpu_2d_atlas_upload (egfx_gpu_2d_t *m, int x, int y, int w, int h,
                          const uint8_t *rgba)
{
	if (!m || !rgba || w <= 0 || h <= 0)
		return;
	@autoreleasepool {
		if (!m->atlas_tex)
			m->atlas_tex = mtl_create_atlas_tex(m->sh->device);
		if (m->atlas_tex) {
			[m->atlas_tex replaceRegion:MTLRegionMake2D((NSUInteger) x, (NSUInteger) y,
			                                           (NSUInteger) w, (NSUInteger) h)
			                mipmapLevel:0
			                  withBytes:rgba
			                bytesPerRow:(NSUInteger) w * 4u];
		}
	}
}

uint32_t
egfx_gpu_2d_img_create (egfx_gpu_2d_t *m, int w, int h, const uint8_t *rgba)
{
	if (!m || !rgba || w <= 0 || h <= 0)
		return 0;
	int slot = -1;
	for (int i = 0; i < EGFX_MTL_IMG_SLOTS; i++) {
		if (m->img_texs[i] == nil) {
			slot = i;
			break;
		}
	}
	if (slot < 0)
		return 0;
	@autoreleasepool {
		MTLTextureDescriptor *td = [MTLTextureDescriptor
			texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
			                             width:(NSUInteger) w
			                            height:(NSUInteger) h
			                         mipmapped:NO];
		td.usage = MTLTextureUsageShaderRead;
		td.storageMode = m->sh->device.hasUnifiedMemory
			? MTLStorageModeShared : MTLStorageModeManaged;
		id<MTLTexture> t = [m->sh->device newTextureWithDescriptor:td];
		if (!t)
			return 0;
		[t replaceRegion:MTLRegionMake2D(0, 0, (NSUInteger) w, (NSUInteger) h)
		     mipmapLevel:0
		       withBytes:rgba
		     bytesPerRow:(NSUInteger) w * 4u];
		m->img_texs[slot] = t;
	}
	return (uint32_t) (slot + 1);
}

void
egfx_gpu_2d_img_destroy (egfx_gpu_2d_t *m, uint32_t handle)
{
	if (!m || handle == 0 || handle > EGFX_MTL_IMG_SLOTS)
		return;
	@autoreleasepool {
		m->img_texs[handle - 1] = nil;
	}
}

static void
mtl_2d_sync_slot_buffers (egfx_gpu_2d_t *m, int s)
{
	/* Sync shape buffer (full upload or O(patches) incremental replay). */
	size_t need_sh = (size_t) (m->shapes_count > 0 ? m->shapes_count : 1) * 36u * sizeof(float);
	bool need_full = false;
	if (!m->shape_bufs[s] || m->shape_buf_caps[s] < need_sh) {
		size_t cap = m->shape_buf_caps[s] ? m->shape_buf_caps[s] * 2u : 16384u;
		while (cap < need_sh) cap *= 2u;
		m->shape_bufs[s] = [m->sh->device newBufferWithLength:cap
		                                             options:MTLResourceStorageModeShared];
		m->shape_buf_caps[s] = m->shape_bufs[s] ? cap : 0;
		need_full = true;
	}
	if (m->shape_bufs[s] && m->shapes_cpu && m->shapes_count > 0) {
		uint64_t sgen = m->shape_buf_gen[s];
		if (need_full || m->shape_buf_full_gen[s] != m->shapes_full_gen
		    || (m->shapes_gen > sgen && (m->shapes_gen - sgen) >= EGFX_MTL_PATCH_RING)) {
			memcpy(m->shape_bufs[s].contents, m->shapes_cpu,
			       (size_t) m->shapes_count * 36u * sizeof(float));
		} else if (sgen < m->shapes_gen) {
			float *dst = (float *) m->shape_bufs[s].contents;
			for (int i = 0; i < EGFX_MTL_PATCH_RING; i++) {
				if (m->patch_log[i].gen > sgen && m->patch_log[i].gen <= m->shapes_gen) {
					int gi = m->patch_log[i].gl_idx;
					if (gi >= 0 && gi < m->shapes_count) {
						memcpy(dst + (size_t) gi * 36u,
						       m->shapes_cpu + (size_t) gi * 36u,
						       36u * sizeof(float));
					}
				}
			}
		}
		m->shape_buf_gen[s] = m->shapes_gen;
		m->shape_buf_full_gen[s] = m->shapes_full_gen;
	}

	/* Sync group transform buffer (O(groups), typically <= 2 KB). */
	size_t need_gr = (size_t) (m->groups_count > 0 ? m->groups_count : 1) * 8u * sizeof(float);
	if (!m->group_bufs[s] || m->group_buf_caps[s] < need_gr) {
		size_t cap = m->group_buf_caps[s] ? m->group_buf_caps[s] * 2u : 1024u;
		while (cap < need_gr) cap *= 2u;
		m->group_bufs[s] = [m->sh->device newBufferWithLength:cap
		                                             options:MTLResourceStorageModeShared];
		m->group_buf_caps[s] = m->group_bufs[s] ? cap : 0;
		m->group_buf_gen[s] = 0;
	}
	if (m->group_bufs[s] && m->groups_cpu && m->groups_count > 0
	    && m->group_buf_gen[s] != m->groups_gen) {
		memcpy(m->group_bufs[s].contents, m->groups_cpu,
		       (size_t) m->groups_count * 8u * sizeof(float));
		m->group_buf_gen[s] = m->groups_gen;
	}
}

bool
egfx_gpu_2d_begin_frame (egfx_gpu_2d_t *m, int phys_w, int phys_h,
                         const float clear_rgba[4], bool offscreen)
{
	if (!m || phys_w <= 0 || phys_h <= 0 || m->in_frame)
		return false;

	dispatch_semaphore_wait(m->inflight_sem, DISPATCH_TIME_FOREVER);
	int s = m->frame_slot;
	m->frame_slot = (m->frame_slot + 1) % EGFX_MTL_INFLIGHT;

	id<CAMetalDrawable> drawable = nil;
	id<MTLTexture> target = nil;
	if (offscreen) {
		target = mtl_ensure_offscreen_rt(
			m->sh->device, &m->grab_tex, &m->grab_w, &m->grab_h, phys_w, phys_h);
	} else {
		if (!m->layer) {
			dispatch_semaphore_signal(m->inflight_sem);
			return false;
		}
		drawable = [m->layer nextDrawable];
		target = drawable ? drawable.texture : nil;
	}
	if (!target) {
		dispatch_semaphore_signal(m->inflight_sem);
		return false;
	}

	mtl_2d_sync_slot_buffers(m, s);
	m->frame_label_off = 0;

	id<MTLCommandBuffer> cmd = [m->sh->queue commandBuffer];
	if (!cmd) {
		dispatch_semaphore_signal(m->inflight_sem);
		return false;
	}
	double ca = clear_rgba[3];
	MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
	rpd.colorAttachments[0].texture = target;
	rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
	rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
	rpd.colorAttachments[0].clearColor = MTLClearColorMake(
		clear_rgba[0] * ca, clear_rgba[1] * ca, clear_rgba[2] * ca, ca);

	id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rpd];
	if (!enc) {
		dispatch_semaphore_signal(m->inflight_sem);
		return false;
	}
	MTLViewport vp = { 0.0, 0.0, (double) phys_w, (double) phys_h, 0.0, 1.0 };
	[enc setViewport:vp];

	m->in_frame = true;
	m->frame_offscreen = offscreen;
	m->active_slot = s;
	m->cur_drawable = drawable;
	m->cur_target = target;
	m->cur_cmd = cmd;
	m->cur_enc = enc;
	return true;
}

void
egfx_gpu_2d_draw_shapes (egfx_gpu_2d_t *m, int phys_w, int phys_h,
                         float scale, int base_idx, int count)
{
	if (!m || !m->in_frame || !m->cur_enc || count <= 0)
		return;
	int s = m->active_slot;
	if (!m->shape_bufs[s] || !m->group_bufs[s])
		return;
	mtl_d2_uniforms_t u = { { (float) phys_w, (float) phys_h }, scale, base_idx };
	id<MTLRenderCommandEncoder> enc = m->cur_enc;
	[enc setRenderPipelineState:m->frame_offscreen ? m->sh->d2_rgba : m->sh->d2_bgra];
	[enc setVertexBytes:&u length:sizeof u atIndex:0];
	[enc setVertexBuffer:m->shape_bufs[s] offset:0 atIndex:1];
	[enc setVertexBuffer:m->group_bufs[s] offset:0 atIndex:2];
	[enc setFragmentBytes:&u length:sizeof u atIndex:0];
	[enc setFragmentBuffer:m->shape_bufs[s] offset:0 atIndex:1];
	[enc setFragmentTexture:m->font_tex atIndex:0];
	[enc drawPrimitives:MTLPrimitiveTypeTriangleStrip
	        vertexStart:0
	        vertexCount:4
	      instanceCount:(NSUInteger) count];
}

void
egfx_gpu_2d_draw_image (egfx_gpu_2d_t *m, uint32_t img_handle,
                        int phys_w, int phys_h, float scale,
                        const float rect[4], float radius,
                        float opacity, const float clip[4])
{
	if (!m || !m->in_frame || !m->cur_enc || img_handle == 0 || img_handle > EGFX_MTL_IMG_SLOTS)
		return;
	id<MTLTexture> tex = m->img_texs[img_handle - 1];
	if (!tex)
		return;
	mtl_img_uniforms_t u;
	memset(&u, 0, sizeof u);
	memcpy(u.rect, rect, 4u * sizeof(float));
	memcpy(u.clip, clip, 4u * sizeof(float));
	u.res[0] = (float) phys_w;
	u.res[1] = (float) phys_h;
	u.scale = scale;
	u.radius = radius;
	u.opacity = opacity;
	id<MTLRenderCommandEncoder> enc = m->cur_enc;
	[enc setRenderPipelineState:m->frame_offscreen ? m->sh->img_rgba : m->sh->img_bgra];
	[enc setVertexBytes:&u length:sizeof u atIndex:0];
	[enc setFragmentBytes:&u length:sizeof u atIndex:0];
	[enc setFragmentTexture:tex atIndex:0];
	[enc setFragmentSamplerState:m->sh->linear_samp atIndex:0];
	[enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
}

void
egfx_gpu_2d_draw_labels (egfx_gpu_2d_t *m, int phys_w, int phys_h,
                         float scale, const float *inst16, int count)
{
	if (!m || !m->in_frame || !m->cur_enc || !m->atlas_tex || !inst16 || count <= 0)
		return;
	int s = m->active_slot;
	size_t bytes = (size_t) count * 16u * sizeof(float);
	if (!m->label_bufs[s] || m->frame_label_off + bytes > m->label_buf_caps[s]) {
		size_t cap = m->label_buf_caps[s] ? m->label_buf_caps[s] * 2u : 32768u;
		while (cap < bytes) cap *= 2u;
		/* If growing mid-frame, start at offset 0 in the fresh buffer while ARC
		   keeps any earlier slice's buffer alive for the current command buffer. */
		m->label_bufs[s] = [m->sh->device newBufferWithLength:cap
		                                             options:MTLResourceStorageModeShared];
		m->label_buf_caps[s] = m->label_bufs[s] ? cap : 0;
		m->frame_label_off = 0;
	}
	if (!m->label_bufs[s])
		return;
	size_t off = m->frame_label_off;
	memcpy((uint8_t *) m->label_bufs[s].contents + off, inst16, bytes);
	m->frame_label_off += bytes;

	mtl_lbl_uniforms_t u = { { (float) phys_w, (float) phys_h }, scale, 0.0f };
	id<MTLRenderCommandEncoder> enc = m->cur_enc;
	[enc setRenderPipelineState:m->frame_offscreen ? m->sh->lbl_rgba : m->sh->lbl_bgra];
	[enc setVertexBytes:&u length:sizeof u atIndex:0];
	[enc setVertexBuffer:m->label_bufs[s] offset:off atIndex:1];
	[enc setFragmentTexture:m->atlas_tex atIndex:0];
	[enc setFragmentSamplerState:m->sh->linear_samp atIndex:0];
	[enc drawPrimitives:MTLPrimitiveTypeTriangleStrip
	        vertexStart:0
	        vertexCount:4
	      instanceCount:(NSUInteger) count];
}

bool
egfx_gpu_2d_end_frame (egfx_gpu_2d_t *m, uint8_t *grab_dst_rgba,
                       int grab_w, int grab_h)
{
	if (!m || !m->in_frame)
		return false;
	id<MTLRenderCommandEncoder> enc = m->cur_enc;
	id<MTLCommandBuffer> cmd = m->cur_cmd;
	id<CAMetalDrawable> drawable = m->cur_drawable;
	id<MTLTexture> target = m->cur_target;
	bool offscreen = m->frame_offscreen;
	dispatch_semaphore_t sem = m->inflight_sem;

	m->in_frame = false;
	m->cur_enc = nil;
	m->cur_cmd = nil;
	m->cur_drawable = nil;
	m->cur_target = nil;

	[enc endEncoding];
	[cmd addCompletedHandler:^(id<MTLCommandBuffer> _Nonnull cb) {
		(void) cb;
		dispatch_semaphore_signal(sem);
	}];

	if (offscreen && grab_dst_rgba && target && grab_w > 0 && grab_h > 0) {
		if (!m->sh->device.hasUnifiedMemory) {
			id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
			[blit synchronizeResource:target];
			[blit endEncoding];
		}
		[cmd commit];
		[cmd waitUntilCompleted];
		[target getBytes:grab_dst_rgba
		     bytesPerRow:(NSUInteger) grab_w * 4u
		      fromRegion:MTLRegionMake2D(0, 0, (NSUInteger) grab_w, (NSUInteger) grab_h)
		     mipmapLevel:0];
		return true;
	}
	if (drawable)
		[cmd presentDrawable:drawable];
	[cmd commit];
	return true;
}

void
egfx_gpu_2d_destroy (egfx_gpu_2d_t *m)
{
	if (!m)
		return;
	@autoreleasepool {
		m->font_tex = nil;
		m->atlas_tex = nil;
		m->grab_tex = nil;
		for (int i = 0; i < EGFX_MTL_IMG_SLOTS; i++)
			m->img_texs[i] = nil;
		for (int i = 0; i < EGFX_MTL_INFLIGHT; i++) {
			m->shape_bufs[i] = nil;
			m->group_bufs[i] = nil;
			m->label_bufs[i] = nil;
		}
		m->cur_enc = nil;
		m->cur_cmd = nil;
		m->cur_drawable = nil;
		m->cur_target = nil;
		m->inflight_sem = nil;
	}
	free(m->shapes_cpu);
	free(m->groups_cpu);
	free(m);
}
