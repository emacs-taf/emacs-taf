/* egfx_d3d11_win32.c --- Native Windows Direct3D 11 backend for L1 providers  -*- c-file-style: "linux" -*-

   Implements Direct3D 11 (HLSL SM 5.0) pipelines for the built-in `pixels'
   and `egfx-2d' providers strictly inside native/providers/ (includes only
   egfx_abi.h and egfx_providers_internal.h; zero core/ or emacs-module.h
   dependencies; zero OpenGL):
   - Process-wide cached ID3D11VertexShader / ID3D11PixelShader (runtime
     d3dcompiler_47.dll compilation), premultiplied-alpha ID3D11BlendState,
     cull-none ID3D11RasterizerState, and linear clamp sampler
   - Dynamic StructuredBuffer<float4> rings for shapes, groups, and instanced
     labels with CPU shadow + incremental updates
   - 2048x2048 shelf-packed RGBA8 text atlas + 128 image texture slots
   - Automatic DXGI Flip-Model swapchain ResizeBuffers + Present
   - Synchronous offscreen RGBA8 readback via D3D11 staging copy (zero flip)

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#define COBJMACROS
#include "egfx_providers_internal.h"

#include <d3d11.h>
#include <dxgi1_2.h>
#include <stdlib.h>
#include <string.h>

#define EGFX_D3D_ATLAS_SIZE 2048
#define EGFX_D3D_IMG_SLOTS  128

static const GUID EGFX_D3D_IID_ID3D11Texture2D = {
	0x6f15aaf2, 0xd208, 0x4e89, { 0x9a, 0xb4, 0x48, 0x95, 0x35, 0xd3, 0x4f, 0x9c }
};

/* Minimal runtime signature for d3dcompiler_47.dll::D3DCompile. */
typedef HRESULT (WINAPI *pfn_D3DCompile)(
	LPCVOID pSrcData, SIZE_T SrcDataSize, LPCSTR pSourceName,
	const void *pDefines, void *pInclude, LPCSTR pEntrypoint,
	LPCSTR pTarget, UINT Flags1, UINT Flags2,
	ID3DBlob **ppCode, ID3DBlob **ppErrorMsgs);

/* -------------------------------------------------------------------------
   HLSL Shader Model 5.0 Sources (1:1 visual parity with Metal MSL & SPIR-V)
   Split per pipeline so each shader owns its own register(b0/t0/s0) space.
   ------------------------------------------------------------------------- */

static const char k_hlsl_px[] =
"struct PxOut {\n"
"  float4 pos : SV_Position;\n"
"  float2 uv  : TEXCOORD0;\n"
"};\n"
"\n"
"PxOut px_vs(uint vid : SV_VertexID) {\n"
"  float2 p = float2((vid & 1u) ? 1.0f : -1.0f,\n"
"                    (vid & 2u) ? 1.0f : -1.0f);\n"
"  PxOut o;\n"
"  o.pos = float4(p, 0.0f, 1.0f);\n"
"  o.uv = float2(p.x * 0.5f + 0.5f, 0.5f - p.y * 0.5f);\n"
"  return o;\n"
"}\n"
"\n"
"Texture2D    u_tex  : register(t0);\n"
"SamplerState u_samp : register(s0);\n"
"\n"
"float4 px_fs(PxOut i) : SV_Target {\n"
"  return u_tex.Sample(u_samp, i.uv);\n"
"}\n";

static const char k_hlsl_d2[] =
"cbuffer D2Uniforms : register(b0) {\n"
"  float2 u_res;\n"
"  float  u_scale;\n"
"  int    u_base_idx;\n"
"};\n"
"\n"
"StructuredBuffer<float4> u_cmds   : register(t0);\n"
"StructuredBuffer<float4> u_groups : register(t1);\n"
"Texture2D<float>         u_font   : register(t2);\n"
"\n"
"struct D2Out {\n"
"  float4 pos                        : SV_Position;\n"
"  nointerpolation int    v_idx      : TEXCOORD0;\n"
"  nointerpolation float4 v_c0       : TEXCOORD1;\n"
"  nointerpolation float4 v_c1       : TEXCOORD2;\n"
"  nointerpolation float4 v_c2       : TEXCOORD3;\n"
"  nointerpolation float4 v_fill     : TEXCOORD4;\n"
"  nointerpolation float4 v_stroke   : TEXCOORD5;\n"
"  nointerpolation float4 v_clip     : TEXCOORD6;\n"
"  nointerpolation float4 v_gxf      : TEXCOORD7;\n"
"  nointerpolation float4 v_gclip    : TEXCOORD8;\n"
"  float2 v_px                       : TEXCOORD9;\n"
"  float2 v_wpx                      : TEXCOORD10;\n"
"};\n"
"\n"
"D2Out d2_vs(uint vid : SV_VertexID, uint iid : SV_InstanceID) {\n"
"  D2Out o;\n"
"  int idx = u_base_idx + (int)iid;\n"
"  o.v_idx = idx;\n"
"  uint base = (uint)idx * 9u;\n"
"  float4 c0 = u_cmds[base + 0u];\n"
"  float4 c1 = u_cmds[base + 1u];\n"
"  float4 c2 = u_cmds[base + 2u];\n"
"  float4 fill = u_cmds[base + 3u];\n"
"  float4 stroke = u_cmds[base + 4u];\n"
"  float4 clip = u_cmds[base + 5u];\n"
"  float4 c8 = u_cmds[base + 8u];\n"
"  uint gslot = (uint)max((int)(c8.x + 0.5f), 0);\n"
"  float4 gxf = u_groups[gslot * 2u + 0u];\n"
"  float4 gclip = u_groups[gslot * 2u + 1u];\n"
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
"    o.v_px = float2(0.0f, 0.0f); o.v_wpx = float2(0.0f, 0.0f);\n"
"    return o;\n"
"  }\n"
"  float gsc = max(gxf.z, 0.001f);\n"
"  int kind = (int)(c0.x + 0.5f);\n"
"  float pad = max(c2.z * 0.5f, 0.0f) + 3.0f / gsc;\n"
"  float2 log_res = u_res / max(u_scale, 0.001f);\n"
"  float2 bmin = float2(0.0f, 0.0f);\n"
"  float2 bmax = log_res;\n"
"  if (kind == 1 || kind == 2 || kind == 8) {\n"
"    bmin = float2(c0.y, c0.z) - float2(pad, pad);\n"
"    bmax = float2(c0.y + c0.w, c0.z + c1.x) + float2(pad, pad);\n"
"  } else if (kind == 9) {\n"
"    float margin = max(c1.y, 0.5f / gsc) * 2.5f + max(c1.z, 0.0f) + 3.0f / gsc;\n"
"    bmin = float2(c0.y, c0.z) - float2(margin, margin);\n"
"    bmax = float2(c0.y + c0.w, c0.z + c1.x) + float2(margin, margin);\n"
"  } else if (kind == 3 || kind == 7) {\n"
"    float r = c0.w + pad;\n"
"    bmin = float2(c0.y - r, c0.z - r);\n"
"    bmax = float2(c0.y + r, c0.z + r);\n"
"  } else if (kind == 4) {\n"
"    bmin = min(float2(c0.y, c0.z), float2(c0.w, c1.x)) - float2(pad, pad);\n"
"    bmax = max(float2(c0.y, c0.z), float2(c0.w, c1.x)) + float2(pad, pad);\n"
"  } else if (kind == 5) {\n"
"    float2 p0 = float2(c0.y, c0.z), p1 = float2(c0.w, c1.x);\n"
"    float2 p2 = float2(c1.y, c1.z), p3 = float2(c1.w, c2.x);\n"
"    bmin = min(min(p0, p1), min(p2, p3)) - float2(pad, pad);\n"
"    bmax = max(max(p0, p1), max(p2, p3)) + float2(pad, pad);\n"
"  } else if (kind == 6) {\n"
"    float2 a = float2(c0.y, c0.z), b = float2(c0.w, c1.x), c = float2(c1.y, c1.z);\n"
"    bmin = min(a, min(b, c)) - float2(pad, pad);\n"
"    bmax = max(a, max(b, c)) + float2(pad, pad);\n"
"  }\n"
"  float2 wmin = bmin * gxf.z + gxf.xy;\n"
"  float2 wmax = bmax * gxf.z + gxf.xy;\n"
"  if (wmax.x < 0.0f || wmax.y < 0.0f || wmin.x > log_res.x || wmin.y > log_res.y) {\n"
"    o.pos = float4(2.0f, 2.0f, 0.0f, 1.0f);\n"
"    o.v_px = float2(0.0f, 0.0f); o.v_wpx = float2(0.0f, 0.0f);\n"
"    return o;\n"
"  }\n"
"  if (gclip.z > 0.0f && gclip.w > 0.0f) {\n"
"    if (wmax.x < gclip.x || wmax.y < gclip.y || wmin.x > gclip.x + gclip.z || wmin.y > gclip.y + gclip.w) {\n"
"      o.pos = float4(2.0f, 2.0f, 0.0f, 1.0f);\n"
"      o.v_px = float2(0.0f, 0.0f); o.v_wpx = float2(0.0f, 0.0f);\n"
"      return o;\n"
"    }\n"
"  }\n"
"  float2 corner = float2((vid & 1u) ? 1.0f : 0.0f,\n"
"                         (vid & 2u) ? 1.0f : 0.0f);\n"
"  float2 lp = lerp(bmin, bmax, corner);\n"
"  float2 wp = lp * gxf.z + gxf.xy;\n"
"  o.v_px = lp;\n"
"  o.v_wpx = wp;\n"
"  float2 ndc = (wp * u_scale / max(u_res, float2(1.0f, 1.0f))) * 2.0f - 1.0f;\n"
"  ndc.y = -ndc.y;\n"
"  o.pos = float4(ndc, 0.0f, 1.0f);\n"
"  return o;\n"
"}\n"
"\n"
"float sdRoundBox(float2 p, float2 b, float r) {\n"
"  float2 q = abs(p) - b + float2(r, r);\n"
"  return min(max(q.x, q.y), 0.0f) + length(max(q, float2(0.0f, 0.0f))) - r;\n"
"}\n"
"\n"
"float sdSegment(float2 p, float2 a, float2 b) {\n"
"  float2 pa = p - a, ba = b - a;\n"
"  float h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-6f), 0.0f, 1.0f);\n"
"  return length(pa - ba * h);\n"
"}\n"
"\n"
"float sdCubicApprox(float2 p, float2 p0, float2 p1, float2 p2, float2 p3) {\n"
"  float d = 1e9f;\n"
"  float2 prev = p0;\n"
"  [unroll]\n"
"  for (int i = 1; i <= 16; i++) {\n"
"    float t = (float)i / 16.0f;\n"
"    float u = 1.0f - t;\n"
"    float2 cur = u*u*u*p0 + 3.0f*u*u*t*p1 + 3.0f*u*t*t*p2 + t*t*t*p3;\n"
"    d = min(d, sdSegment(p, prev, cur));\n"
"    prev = cur;\n"
"  }\n"
"  return d;\n"
"}\n"
"\n"
"float sdTriangle(float2 p, float2 p0, float2 p1, float2 p2) {\n"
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
"float sdArcWedge(float2 p, float r_out, float r_in, float a0, float sweep) {\n"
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
"float4 d2_fs(D2Out i) : SV_Target {\n"
"  if (i.v_gclip.z > 0.0f && i.v_gclip.w > 0.0f) {\n"
"    if (i.v_wpx.x < i.v_gclip.x || i.v_wpx.y < i.v_gclip.y\n"
"        || i.v_wpx.x > i.v_gclip.x + i.v_gclip.z || i.v_wpx.y > i.v_gclip.y + i.v_gclip.w)\n"
"      return float4(0.0f, 0.0f, 0.0f, 0.0f);\n"
"  }\n"
"  float4 clip = i.v_clip;\n"
"  if (clip.z > 0.0f && clip.w > 0.0f) {\n"
"    if (i.v_px.x < clip.x || i.v_px.y < clip.y\n"
"        || i.v_px.x > clip.x + clip.z || i.v_px.y > clip.y + clip.w)\n"
"      return float4(0.0f, 0.0f, 0.0f, 0.0f);\n"
"  }\n"
"  float4 c0 = i.v_c0;\n"
"  float4 c1 = i.v_c1;\n"
"  float4 c2 = i.v_c2;\n"
"  float4 fill = i.v_fill;\n"
"  float4 stroke = i.v_stroke;\n"
"  float gsc = max(i.v_gxf.z, 0.001f);\n"
"  float gop = i.v_gxf.w;\n"
"  int kind = (int)(c0.x + 0.5f);\n"
"  if (kind == 9) {\n"
"    float blur = max(c1.y, 0.5f / gsc);\n"
"    float spread = c1.z;\n"
"    float2 half_sz = max(float2(c0.w, c1.x) * 0.5f + float2(spread, spread), float2(0.5f / gsc, 0.5f / gsc));\n"
"    float2 center = float2(c0.y, c0.z) + float2(c0.w, c1.x) * 0.5f;\n"
"    float r = min(max(c2.y + spread, 0.0f), min(half_sz.x, half_sz.y));\n"
"    float d = sdRoundBox(i.v_px - center, half_sz, r);\n"
"    float sigma = max(blur * 0.55f, 0.5f / gsc);\n"
"    float e = exp(-1.6f * clamp(d / sigma, -10.0f, 10.0f));\n"
"    float a = fill.a * gop * (e / (1.0f + e));\n"
"    return (a <= 0.002f) ? float4(0.0f, 0.0f, 0.0f, 0.0f) : float4(fill.rgb, a);\n"
"  }\n"
"  int grad_mode = (int)(c2.w + 0.5f);\n"
"  if (grad_mode != 0) {\n"
"    uint base = (uint)i.v_idx * 9u;\n"
"    float4 gp = u_cmds[base + 6u];\n"
"    float4 gc = u_cmds[base + 7u];\n"
"    if (grad_mode == 1) {\n"
"      float2 d0 = gp.zw - gp.xy;\n"
"      float t = clamp(dot(i.v_px - gp.xy, d0) / max(dot(d0, d0), 1e-6f), 0.0f, 1.0f);\n"
"      fill = lerp(fill, gc, t);\n"
"    } else if (grad_mode == 2) {\n"
"      float t = clamp(length(i.v_px - gp.xy) / max(gp.z, 1e-6f), 0.0f, 1.0f);\n"
"      fill = lerp(fill, gc, t);\n"
"    }\n"
"  }\n"
"  fill.a *= gop;\n"
"  stroke.a *= gop;\n"
"  if (kind == 8) {\n"
"    float2 uv = (i.v_px - float2(c0.y, c0.z)) / max(float2(c0.w, c1.x), float2(1e-4f, 1e-4f));\n"
"    if (uv.x < 0.0f || uv.x >= 1.0f || uv.y < 0.0f || uv.y >= 1.0f)\n"
"      return float4(0.0f, 0.0f, 0.0f, 0.0f);\n"
"    int ch = clamp((int)(c2.y + 0.5f) - 32, 0, 94);\n"
"    int gx = clamp((int)floor(uv.x * 8.0f), 0, 7);\n"
"    int gy = clamp((int)floor(uv.y * 8.0f), 0, 7);\n"
"    float a = u_font.Load(int3(ch * 8 + gx, gy, 0));\n"
"    return (a <= 0.1f) ? float4(0.0f, 0.0f, 0.0f, 0.0f) : float4(fill.rgb, fill.a * a);\n"
"  }\n"
"  float aa = (0.75f / max(u_scale, 1.0f)) / gsc;\n"
"  float lw = c2.z;\n"
"  float d = 1e6f;\n"
"  bool stroked_only = false;\n"
"  if (kind == 1 || kind == 2) {\n"
"    float2 half_sz = float2(c0.w, c1.x) * 0.5f;\n"
"    float2 center = float2(c0.y, c0.z) + half_sz;\n"
"    float r = (kind == 2) ? min(c2.y, min(half_sz.x, half_sz.y)) : 0.0f;\n"
"    d = sdRoundBox(i.v_px - center, half_sz, r);\n"
"  } else if (kind == 3) {\n"
"    d = length(i.v_px - float2(c0.y, c0.z)) - c0.w;\n"
"  } else if (kind == 4) {\n"
"    d = sdSegment(i.v_px, float2(c0.y, c0.z), float2(c0.w, c1.x)) - max(lw * 0.5f, 0.5f / gsc);\n"
"    stroked_only = true;\n"
"  } else if (kind == 5) {\n"
"    d = sdCubicApprox(i.v_px, float2(c0.y, c0.z), float2(c0.w, c1.x),\n"
"                      float2(c1.y, c1.z), float2(c1.w, c2.x)) - max(lw * 0.5f, 0.5f / gsc);\n"
"    stroked_only = true;\n"
"  } else if (kind == 6) {\n"
"    d = sdTriangle(i.v_px, float2(c0.y, c0.z), float2(c0.w, c1.x), float2(c1.y, c1.z));\n"
"  } else if (kind == 7) {\n"
"    d = sdArcWedge(i.v_px - float2(c0.y, c0.z), c0.w, c1.x, c1.y, c1.z);\n"
"  }\n"
"  float4 col = float4(0.0f, 0.0f, 0.0f, 0.0f);\n"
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
"      col.rgb = lerp(col.rgb, stroke.rgb, sa / max(sa + col.a * (1.0f - sa), 1e-5f));\n"
"      col.a = sa + col.a * (1.0f - sa);\n"
"    }\n"
"  }\n"
"  return (col.a <= 0.001f) ? float4(0.0f, 0.0f, 0.0f, 0.0f) : col;\n"
"}\n";

static const char k_hlsl_img[] =
"cbuffer ImgUniforms : register(b0) {\n"
"  float4 u_rect;\n"
"  float4 u_clip;\n"
"  float2 u_res;\n"
"  float  u_scale;\n"
"  float  u_radius;\n"
"  float  u_opacity;\n"
"  float3 u_pad;\n"
"};\n"
"\n"
"Texture2D    u_tex  : register(t0);\n"
"SamplerState u_samp : register(s0);\n"
"\n"
"struct ImgOut {\n"
"  float4 pos : SV_Position;\n"
"  float2 uv  : TEXCOORD0;\n"
"  float2 px  : TEXCOORD1;\n"
"};\n"
"\n"
"float sdRoundBox(float2 p, float2 b, float r) {\n"
"  float2 q = abs(p) - b + float2(r, r);\n"
"  return min(max(q.x, q.y), 0.0f) + length(max(q, float2(0.0f, 0.0f))) - r;\n"
"}\n"
"\n"
"ImgOut img_vs(uint vid : SV_VertexID) {\n"
"  float2 c = float2((vid & 1u) ? 1.0f : 0.0f,\n"
"                    (vid & 2u) ? 1.0f : 0.0f);\n"
"  ImgOut o;\n"
"  o.uv = c;\n"
"  float2 lp = u_rect.xy + c * u_rect.zw;\n"
"  o.px = lp;\n"
"  float2 ndc = (lp * u_scale / max(u_res, float2(1.0f, 1.0f))) * 2.0f - 1.0f;\n"
"  ndc.y = -ndc.y;\n"
"  o.pos = float4(ndc, 0.0f, 1.0f);\n"
"  return o;\n"
"}\n"
"\n"
"float4 img_fs(ImgOut i) : SV_Target {\n"
"  if (u_clip.z > 0.0f && u_clip.w > 0.0f) {\n"
"    if (i.px.x < u_clip.x || i.px.y < u_clip.y\n"
"        || i.px.x > u_clip.x + u_clip.z || i.px.y > u_clip.y + u_clip.w)\n"
"      return float4(0.0f, 0.0f, 0.0f, 0.0f);\n"
"  }\n"
"  float4 texel = u_tex.Sample(u_samp, i.uv);\n"
"  float alpha = texel.a * u_opacity;\n"
"  if (u_radius > 0.0f) {\n"
"    float2 half_sz = u_rect.zw * 0.5f;\n"
"    float2 center = u_rect.xy + half_sz;\n"
"    float r = min(u_radius, min(half_sz.x, half_sz.y));\n"
"    float d = sdRoundBox(i.px - center, half_sz, r);\n"
"    float aa = 0.75f / max(u_scale, 1.0f);\n"
"    alpha *= 1.0f - smoothstep(-aa, aa, d);\n"
"  }\n"
"  return (alpha <= 0.004f) ? float4(0.0f, 0.0f, 0.0f, 0.0f) : float4(texel.rgb, alpha);\n"
"}\n";

static const char k_hlsl_lbl[] =
"cbuffer LblUniforms : register(b0) {\n"
"  float2 u_res;\n"
"  float  u_scale;\n"
"  float  u_pad;\n"
"};\n"
"\n"
"StructuredBuffer<float4> u_lcmds : register(t0);\n"
"Texture2D                u_tex   : register(t1);\n"
"SamplerState             u_samp  : register(s0);\n"
"\n"
"struct LblOut {\n"
"  float4 pos                         : SV_Position;\n"
"  float2 uv                          : TEXCOORD0;\n"
"  float2 px                          : TEXCOORD1;\n"
"  nointerpolation float4 col         : TEXCOORD2;\n"
"  nointerpolation float4 clip        : TEXCOORD3;\n"
"  nointerpolation float  is_color    : TEXCOORD4;\n"
"};\n"
"\n"
"LblOut lbl_vs(uint vid : SV_VertexID, uint iid : SV_InstanceID) {\n"
"  uint base = iid * 4u;\n"
"  float4 rect = u_lcmds[base + 0u];\n"
"  float4 uvr  = u_lcmds[base + 1u];\n"
"  LblOut o;\n"
"  o.col = u_lcmds[base + 2u];\n"
"  o.clip = u_lcmds[base + 3u];\n"
"  o.is_color = (uvr.z < 0.0f) ? 1.0f : 0.0f;\n"
"  float du = abs(uvr.z);\n"
"  float2 c = float2((vid & 1u) ? 1.0f : 0.0f,\n"
"                    (vid & 2u) ? 1.0f : 0.0f);\n"
"  o.uv = uvr.xy + c * float2(du, uvr.w);\n"
"  float2 lp = rect.xy + c * rect.zw;\n"
"  o.px = lp;\n"
"  float2 ndc = (lp * u_scale / max(u_res, float2(1.0f, 1.0f))) * 2.0f - 1.0f;\n"
"  ndc.y = -ndc.y;\n"
"  o.pos = float4(ndc, 0.0f, 1.0f);\n"
"  return o;\n"
"}\n"
"\n"
"float4 lbl_fs(LblOut i) : SV_Target {\n"
"  if (i.clip.z > 0.0f && i.clip.w > 0.0f) {\n"
"    if (i.px.x < i.clip.x || i.px.y < i.clip.y\n"
"        || i.px.x > i.clip.x + i.clip.z || i.px.y > i.clip.y + i.clip.w)\n"
"      return float4(0.0f, 0.0f, 0.0f, 0.0f);\n"
"  }\n"
"  float4 t = u_tex.Sample(u_samp, i.uv);\n"
"  float a = t.a * i.col.a;\n"
"  if (a <= 0.004f) return float4(0.0f, 0.0f, 0.0f, 0.0f);\n"
"  float3 rgb = (i.is_color > 0.5f) ? t.rgb : i.col.rgb;\n"
"  return float4(rgb, a);\n"
"}\n";

/* -------------------------------------------------------------------------
   Shared per-device compiled shader / state cache + context serialization
   ------------------------------------------------------------------------- */

typedef struct {
	ID3D11Device *dev;
	ID3D11DeviceContext *ctx;
	CRITICAL_SECTION ctx_mu;
	ID3D11BlendState *blend_state;
	ID3D11RasterizerState *rast_state;
	ID3D11SamplerState *linear_samp;
	ID3D11VertexShader *px_vs, *d2_vs, *img_vs, *lbl_vs;
	ID3D11PixelShader  *px_fs, *d2_fs, *img_fs, *lbl_fs;
	ID3D11Buffer *cb_d2;
	ID3D11Buffer *cb_img;
	ID3D11Buffer *cb_lbl;
	bool ready;
} egfx_d3d_shared_t;

static INIT_ONCE g_d3d_sh_once = INIT_ONCE_STATIC_INIT;
static CRITICAL_SECTION g_d3d_sh_mu;
static egfx_d3d_shared_t g_d3d_sh;
static HMODULE g_d3dcompiler_dll;
static pfn_D3DCompile g_d3d_compile;

static BOOL CALLBACK
d3d_sh_mu_init_cb (PINIT_ONCE once, PVOID p, PVOID *ctx)
{
	(void) once; (void) p; (void) ctx;
	InitializeCriticalSection(&g_d3d_sh_mu);
	return TRUE;
}

static bool
d3d_load_compiler (void)
{
	if (g_d3d_compile)
		return true;
	g_d3dcompiler_dll = LoadLibraryA("d3dcompiler_47.dll");
	if (!g_d3dcompiler_dll)
		g_d3dcompiler_dll = LoadLibraryA("d3dcompiler_43.dll");
	if (!g_d3dcompiler_dll)
		return false;
	g_d3d_compile = (pfn_D3DCompile) (void *)
		GetProcAddress(g_d3dcompiler_dll, "D3DCompile");
	return g_d3d_compile != NULL;
}

static ID3D11VertexShader *
d3d_compile_vs (ID3D11Device *dev, const char *src, size_t len, const char *entry)
{
	ID3DBlob *code = NULL, *err = NULL;
	HRESULT hr = g_d3d_compile(
		src, len, "egfx.hlsl",
		NULL, NULL, entry, "vs_5_0", 0, 0, &code, &err);
	if (err) ID3D10Blob_Release(err);
	if (FAILED(hr) || !code)
		return NULL;
	ID3D11VertexShader *vs = NULL;
	ID3D11Device_CreateVertexShader(
		dev, ID3D10Blob_GetBufferPointer(code),
		ID3D10Blob_GetBufferSize(code), NULL, &vs);
	ID3D10Blob_Release(code);
	return vs;
}

static ID3D11PixelShader *
d3d_compile_ps (ID3D11Device *dev, const char *src, size_t len, const char *entry)
{
	ID3DBlob *code = NULL, *err = NULL;
	HRESULT hr = g_d3d_compile(
		src, len, "egfx.hlsl",
		NULL, NULL, entry, "ps_5_0", 0, 0, &code, &err);
	if (err) ID3D10Blob_Release(err);
	if (FAILED(hr) || !code)
		return NULL;
	ID3D11PixelShader *ps = NULL;
	ID3D11Device_CreatePixelShader(
		dev, ID3D10Blob_GetBufferPointer(code),
		ID3D10Blob_GetBufferSize(code), NULL, &ps);
	ID3D10Blob_Release(code);
	return ps;
}

static ID3D11Buffer *
d3d_make_cbuffer (ID3D11Device *dev, UINT bytes)
{
	D3D11_BUFFER_DESC bd;
	memset(&bd, 0, sizeof bd);
	bd.ByteWidth = (bytes + 15u) & ~15u;
	bd.Usage = D3D11_USAGE_DYNAMIC;
	bd.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
	bd.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
	ID3D11Buffer *b = NULL;
	ID3D11Device_CreateBuffer(dev, &bd, NULL, &b);
	return b;
}

static void
d3d_upload_cbuffer (ID3D11DeviceContext *ctx, ID3D11Buffer *cb,
                    const void *data, size_t bytes)
{
	D3D11_MAPPED_SUBRESOURCE m;
	if (SUCCEEDED(ID3D11DeviceContext_Map(ctx, (ID3D11Resource *) cb,
	                                      0, D3D11_MAP_WRITE_DISCARD, 0, &m))) {
		memcpy(m.pData, data, bytes);
		ID3D11DeviceContext_Unmap(ctx, (ID3D11Resource *) cb, 0);
	}
}

static egfx_d3d_shared_t *
d3d_get_shared (ID3D11Device *dev, ID3D11DeviceContext *ctx)
{
	if (!dev || !ctx)
		return NULL;
	InitOnceExecuteOnce(&g_d3d_sh_once, d3d_sh_mu_init_cb, NULL, NULL);
	EnterCriticalSection(&g_d3d_sh_mu);
	if (g_d3d_sh.ready && g_d3d_sh.dev == dev) {
		LeaveCriticalSection(&g_d3d_sh_mu);
		return &g_d3d_sh;
	}
	if (!d3d_load_compiler()) {
		LeaveCriticalSection(&g_d3d_sh_mu);
		return NULL;
	}

	D3D11_BLEND_DESC bdesc;
	memset(&bdesc, 0, sizeof bdesc);
	bdesc.RenderTarget[0].BlendEnable = TRUE;
	bdesc.RenderTarget[0].SrcBlend = D3D11_BLEND_SRC_ALPHA;
	bdesc.RenderTarget[0].DestBlend = D3D11_BLEND_INV_SRC_ALPHA;
	bdesc.RenderTarget[0].BlendOp = D3D11_BLEND_OP_ADD;
	bdesc.RenderTarget[0].SrcBlendAlpha = D3D11_BLEND_ONE;
	bdesc.RenderTarget[0].DestBlendAlpha = D3D11_BLEND_INV_SRC_ALPHA;
	bdesc.RenderTarget[0].BlendOpAlpha = D3D11_BLEND_OP_ADD;
	bdesc.RenderTarget[0].RenderTargetWriteMask = D3D11_COLOR_WRITE_ENABLE_ALL;
	ID3D11BlendState *bs = NULL;
	ID3D11Device_CreateBlendState(dev, &bdesc, &bs);

	D3D11_RASTERIZER_DESC rdesc;
	memset(&rdesc, 0, sizeof rdesc);
	rdesc.FillMode = D3D11_FILL_SOLID;
	rdesc.CullMode = D3D11_CULL_NONE;
	rdesc.DepthClipEnable = TRUE;
	ID3D11RasterizerState *rs = NULL;
	ID3D11Device_CreateRasterizerState(dev, &rdesc, &rs);

	D3D11_SAMPLER_DESC sdesc;
	memset(&sdesc, 0, sizeof sdesc);
	sdesc.Filter = D3D11_FILTER_MIN_MAG_MIP_LINEAR;
	sdesc.AddressU = D3D11_TEXTURE_ADDRESS_CLAMP;
	sdesc.AddressV = D3D11_TEXTURE_ADDRESS_CLAMP;
	sdesc.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
	sdesc.MaxLOD = D3D11_FLOAT32_MAX;
	ID3D11SamplerState *samp = NULL;
	ID3D11Device_CreateSamplerState(dev, &sdesc, &samp);

	ID3D11VertexShader *px_vs  = d3d_compile_vs(dev, k_hlsl_px,  sizeof(k_hlsl_px) - 1,  "px_vs");
	ID3D11PixelShader  *px_fs  = d3d_compile_ps(dev, k_hlsl_px,  sizeof(k_hlsl_px) - 1,  "px_fs");
	ID3D11VertexShader *d2_vs  = d3d_compile_vs(dev, k_hlsl_d2,  sizeof(k_hlsl_d2) - 1,  "d2_vs");
	ID3D11PixelShader  *d2_fs  = d3d_compile_ps(dev, k_hlsl_d2,  sizeof(k_hlsl_d2) - 1,  "d2_fs");
	ID3D11VertexShader *img_vs = d3d_compile_vs(dev, k_hlsl_img, sizeof(k_hlsl_img) - 1, "img_vs");
	ID3D11PixelShader  *img_fs = d3d_compile_ps(dev, k_hlsl_img, sizeof(k_hlsl_img) - 1, "img_fs");
	ID3D11VertexShader *lbl_vs = d3d_compile_vs(dev, k_hlsl_lbl, sizeof(k_hlsl_lbl) - 1, "lbl_vs");
	ID3D11PixelShader  *lbl_fs = d3d_compile_ps(dev, k_hlsl_lbl, sizeof(k_hlsl_lbl) - 1, "lbl_fs");
	ID3D11Buffer *cb_d2  = d3d_make_cbuffer(dev, 16);
	ID3D11Buffer *cb_img = d3d_make_cbuffer(dev, 64);
	ID3D11Buffer *cb_lbl = d3d_make_cbuffer(dev, 16);

	if (!bs || !rs || !samp || !px_vs || !px_fs || !d2_vs || !d2_fs
	    || !img_vs || !img_fs || !lbl_vs || !lbl_fs
	    || !cb_d2 || !cb_img || !cb_lbl) {
		if (bs) ID3D11BlendState_Release(bs);
		if (rs) ID3D11RasterizerState_Release(rs);
		if (samp) ID3D11SamplerState_Release(samp);
		if (px_vs) ID3D11VertexShader_Release(px_vs);
		if (px_fs) ID3D11PixelShader_Release(px_fs);
		if (d2_vs) ID3D11VertexShader_Release(d2_vs);
		if (d2_fs) ID3D11PixelShader_Release(d2_fs);
		if (img_vs) ID3D11VertexShader_Release(img_vs);
		if (img_fs) ID3D11PixelShader_Release(img_fs);
		if (lbl_vs) ID3D11VertexShader_Release(lbl_vs);
		if (lbl_fs) ID3D11PixelShader_Release(lbl_fs);
		if (cb_d2) ID3D11Buffer_Release(cb_d2);
		if (cb_img) ID3D11Buffer_Release(cb_img);
		if (cb_lbl) ID3D11Buffer_Release(cb_lbl);
		LeaveCriticalSection(&g_d3d_sh_mu);
		return NULL;
	}

	InitializeCriticalSection(&g_d3d_sh.ctx_mu);
	g_d3d_sh.dev = dev;
	g_d3d_sh.ctx = ctx;
	g_d3d_sh.blend_state = bs;
	g_d3d_sh.rast_state = rs;
	g_d3d_sh.linear_samp = samp;
	g_d3d_sh.px_vs = px_vs;   g_d3d_sh.px_fs = px_fs;
	g_d3d_sh.d2_vs = d2_vs;   g_d3d_sh.d2_fs = d2_fs;
	g_d3d_sh.img_vs = img_vs; g_d3d_sh.img_fs = img_fs;
	g_d3d_sh.lbl_vs = lbl_vs; g_d3d_sh.lbl_fs = lbl_fs;
	g_d3d_sh.cb_d2 = cb_d2;
	g_d3d_sh.cb_img = cb_img;
	g_d3d_sh.cb_lbl = cb_lbl;
	g_d3d_sh.ready = true;
	LeaveCriticalSection(&g_d3d_sh_mu);
	return &g_d3d_sh;
}

/* -------------------------------------------------------------------------
   Swapchain RTV, offscreen RGBA8 readback target, and texture helpers
   ------------------------------------------------------------------------- */

static bool
d3d_ensure_sc_rtv (egfx_d3d_shared_t *sh, IDXGISwapChain1 *sc,
                   ID3D11RenderTargetView **rtv, int *rtv_w, int *rtv_h,
                   int phys_w, int phys_h)
{
	if (*rtv && *rtv_w == phys_w && *rtv_h == phys_h)
		return true;
	if (*rtv) {
		ID3D11RenderTargetView_Release(*rtv);
		*rtv = NULL;
	}
	ID3D11DeviceContext_OMSetRenderTargets(sh->ctx, 0, NULL, NULL);
	ID3D11DeviceContext_Flush(sh->ctx);
	HRESULT hr = IDXGISwapChain1_ResizeBuffers(
		sc, 0, (UINT) phys_w, (UINT) phys_h, DXGI_FORMAT_UNKNOWN, 0);
	if (FAILED(hr))
		return false;
	ID3D11Texture2D *bb = NULL;
	hr = IDXGISwapChain1_GetBuffer(sc, 0, &EGFX_D3D_IID_ID3D11Texture2D, (void **) &bb);
	if (FAILED(hr) || !bb)
		return false;
	hr = ID3D11Device_CreateRenderTargetView(sh->dev, (ID3D11Resource *) bb, NULL, rtv);
	ID3D11Texture2D_Release(bb);
	if (FAILED(hr) || !*rtv) {
		*rtv_w = 0;
		*rtv_h = 0;
		return false;
	}
	*rtv_w = phys_w;
	*rtv_h = phys_h;
	return true;
}

typedef struct {
	ID3D11Texture2D *rt_tex;
	ID3D11RenderTargetView *rtv;
	ID3D11Texture2D *staging;
	int w, h;
} d3d_grab_t;

static void
d3d_grab_release (d3d_grab_t *g)
{
	if (g->rtv)     { ID3D11RenderTargetView_Release(g->rtv); g->rtv = NULL; }
	if (g->rt_tex)  { ID3D11Texture2D_Release(g->rt_tex);     g->rt_tex = NULL; }
	if (g->staging) { ID3D11Texture2D_Release(g->staging);    g->staging = NULL; }
	g->w = g->h = 0;
}

static bool
d3d_grab_ensure (ID3D11Device *dev, d3d_grab_t *g, int w, int h)
{
	if (g->rtv && g->w == w && g->h == h)
		return true;
	d3d_grab_release(g);

	D3D11_TEXTURE2D_DESC td;
	memset(&td, 0, sizeof td);
	td.Width = (UINT) w;
	td.Height = (UINT) h;
	td.MipLevels = 1;
	td.ArraySize = 1;
	td.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
	td.SampleDesc.Count = 1;
	td.Usage = D3D11_USAGE_DEFAULT;
	td.BindFlags = D3D11_BIND_RENDER_TARGET;
	if (FAILED(ID3D11Device_CreateTexture2D(dev, &td, NULL, &g->rt_tex)) || !g->rt_tex)
		return false;
	if (FAILED(ID3D11Device_CreateRenderTargetView(
		    dev, (ID3D11Resource *) g->rt_tex, NULL, &g->rtv)) || !g->rtv) {
		d3d_grab_release(g);
		return false;
	}
	td.Usage = D3D11_USAGE_STAGING;
	td.BindFlags = 0;
	td.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
	if (FAILED(ID3D11Device_CreateTexture2D(dev, &td, NULL, &g->staging)) || !g->staging) {
		d3d_grab_release(g);
		return false;
	}
	g->w = w;
	g->h = h;
	return true;
}

static bool
d3d_grab_readback (ID3D11DeviceContext *ctx, d3d_grab_t *g,
                   int w, int h, uint8_t *dst_rgba)
{
	if (!g->rt_tex || !g->staging || !dst_rgba)
		return false;
	ID3D11DeviceContext_CopyResource(
		ctx, (ID3D11Resource *) g->staging, (ID3D11Resource *) g->rt_tex);
	D3D11_MAPPED_SUBRESOURCE m;
	if (FAILED(ID3D11DeviceContext_Map(
		    ctx, (ID3D11Resource *) g->staging, 0, D3D11_MAP_READ, 0, &m)))
		return false;
	const uint8_t *src = (const uint8_t *) m.pData;
	size_t row_bytes = (size_t) w * 4u;
	for (int y = 0; y < h; y++)
		memcpy(dst_rgba + (size_t) y * row_bytes, src + (size_t) y * m.RowPitch, row_bytes);
	ID3D11DeviceContext_Unmap(ctx, (ID3D11Resource *) g->staging, 0);
	return true;
}

static void
d3d_setup_pass (egfx_d3d_shared_t *sh, ID3D11RenderTargetView *rtv,
                int w, int h, const float clear_rgba[4])
{
	float a = clear_rgba[3];
	float clear_premul[4] = {
		clear_rgba[0] * a, clear_rgba[1] * a, clear_rgba[2] * a, a
	};
	float blend_factor[4] = { 0.0f, 0.0f, 0.0f, 0.0f };
	D3D11_VIEWPORT vp = { 0.0f, 0.0f, (FLOAT) w, (FLOAT) h, 0.0f, 1.0f };

	ID3D11DeviceContext_OMSetRenderTargets(sh->ctx, 1, &rtv, NULL);
	ID3D11DeviceContext_OMSetBlendState(sh->ctx, sh->blend_state, blend_factor, 0xFFFFFFFFu);
	ID3D11DeviceContext_RSSetState(sh->ctx, sh->rast_state);
	ID3D11DeviceContext_RSSetViewports(sh->ctx, 1, &vp);
	ID3D11DeviceContext_IASetInputLayout(sh->ctx, NULL);
	ID3D11DeviceContext_IASetPrimitiveTopology(sh->ctx, D3D11_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP);
	ID3D11DeviceContext_ClearRenderTargetView(sh->ctx, rtv, clear_premul);
}

static bool
d3d_ensure_sbuf (ID3D11Device *dev, ID3D11Buffer **buf, ID3D11ShaderResourceView **srv,
                 size_t *cap_f4, size_t need_f4)
{
	if (need_f4 == 0)
		need_f4 = 1;
	if (*buf && *srv && *cap_f4 >= need_f4)
		return true;
	size_t cap = *cap_f4 ? *cap_f4 * 2u : 256u;
	while (cap < need_f4) cap *= 2u;

	if (*srv) { ID3D11ShaderResourceView_Release(*srv); *srv = NULL; }
	if (*buf) { ID3D11Buffer_Release(*buf); *buf = NULL; }
	*cap_f4 = 0;

	D3D11_BUFFER_DESC bd;
	memset(&bd, 0, sizeof bd);
	bd.ByteWidth = (UINT) (cap * 16u);
	bd.Usage = D3D11_USAGE_DYNAMIC;
	bd.BindFlags = D3D11_BIND_SHADER_RESOURCE;
	bd.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
	bd.MiscFlags = D3D11_RESOURCE_MISC_BUFFER_STRUCTURED;
	bd.StructureByteStride = 16u;
	if (FAILED(ID3D11Device_CreateBuffer(dev, &bd, NULL, buf)) || !*buf)
		return false;

	D3D11_SHADER_RESOURCE_VIEW_DESC sd;
	memset(&sd, 0, sizeof sd);
	sd.Format = DXGI_FORMAT_UNKNOWN;
	sd.ViewDimension = D3D11_SRV_DIMENSION_BUFFER;
	sd.Buffer.FirstElement = 0;
	sd.Buffer.NumElements = (UINT) cap;
	if (FAILED(ID3D11Device_CreateShaderResourceView(
		    dev, (ID3D11Resource *) *buf, &sd, srv)) || !*srv) {
		ID3D11Buffer_Release(*buf);
		*buf = NULL;
		return false;
	}
	*cap_f4 = cap;
	return true;
}

static void
d3d_upload_sbuf (ID3D11DeviceContext *ctx, ID3D11Buffer *buf,
                 const void *data, size_t bytes)
{
	D3D11_MAPPED_SUBRESOURCE m;
	if (SUCCEEDED(ID3D11DeviceContext_Map(ctx, (ID3D11Resource *) buf,
	                                      0, D3D11_MAP_WRITE_DISCARD, 0, &m))) {
		memcpy(m.pData, data, bytes);
		ID3D11DeviceContext_Unmap(ctx, (ID3D11Resource *) buf, 0);
	}
}

/* -------------------------------------------------------------------------
   Direct3D 11 Backend for `pixels' Provider and Staged Blitter
   ------------------------------------------------------------------------- */

struct egfx_gpu_px {
	egfx_d3d_shared_t *sh;
	IDXGISwapChain1 *sc;
	ID3D11RenderTargetView *sc_rtv;
	int sc_w, sc_h;
	ID3D11Texture2D *tex;
	ID3D11ShaderResourceView *srv;
	int tex_w, tex_h;
	d3d_grab_t grab;
};

egfx_gpu_px_t *
egfx_gpu_px_create (const egfx_gpu_desc_t *gpu)
{
	if (!gpu || gpu->api != EGFX_GPU_D3D11
	    || !gpu->d3d11_device || !gpu->d3d11_context || !gpu->dxgi_swapchain)
		return NULL;
	egfx_d3d_shared_t *sh = d3d_get_shared(
		(ID3D11Device *) gpu->d3d11_device,
		(ID3D11DeviceContext *) gpu->d3d11_context);
	if (!sh)
		return NULL;
	egfx_gpu_px_t *g = calloc(1, sizeof *g);
	if (!g)
		return NULL;
	g->sh = sh;
	g->sc = (IDXGISwapChain1 *) gpu->dxgi_swapchain;
	return g;
}

void
egfx_gpu_px_resize (egfx_gpu_px_t *g, int phys_w, int phys_h)
{
	(void) phys_w; (void) phys_h;
	if (!g)
		return;
	EnterCriticalSection(&g->sh->ctx_mu);
	if (g->sc_rtv) {
		ID3D11RenderTargetView_Release(g->sc_rtv);
		g->sc_rtv = NULL;
		g->sc_w = g->sc_h = 0;
	}
	LeaveCriticalSection(&g->sh->ctx_mu);
}

void
egfx_gpu_px_upload (egfx_gpu_px_t *g, const uint8_t *rgba, int w, int h)
{
	if (!g || !rgba || w <= 0 || h <= 0)
		return;
	EnterCriticalSection(&g->sh->ctx_mu);
	if (!g->tex || g->tex_w != w || g->tex_h != h) {
		if (g->srv) { ID3D11ShaderResourceView_Release(g->srv); g->srv = NULL; }
		if (g->tex) { ID3D11Texture2D_Release(g->tex); g->tex = NULL; }
		D3D11_TEXTURE2D_DESC td;
		memset(&td, 0, sizeof td);
		td.Width = (UINT) w;
		td.Height = (UINT) h;
		td.MipLevels = 1;
		td.ArraySize = 1;
		td.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
		td.SampleDesc.Count = 1;
		td.Usage = D3D11_USAGE_DEFAULT;
		td.BindFlags = D3D11_BIND_SHADER_RESOURCE;
		D3D11_SUBRESOURCE_DATA init = { rgba, (UINT) w * 4u, 0 };
		if (SUCCEEDED(ID3D11Device_CreateTexture2D(g->sh->dev, &td, &init, &g->tex)) && g->tex) {
			if (SUCCEEDED(ID3D11Device_CreateShaderResourceView(
				    g->sh->dev, (ID3D11Resource *) g->tex, NULL, &g->srv)) && g->srv) {
				g->tex_w = w;
				g->tex_h = h;
			} else {
				ID3D11Texture2D_Release(g->tex);
				g->tex = NULL;
				g->tex_w = g->tex_h = 0;
			}
		}
	} else {
		ID3D11DeviceContext_UpdateSubresource(
			g->sh->ctx, (ID3D11Resource *) g->tex, 0, NULL, rgba, (UINT) w * 4u, 0);
	}
	LeaveCriticalSection(&g->sh->ctx_mu);
}

static void
d3d_px_draw (egfx_gpu_px_t *g, ID3D11RenderTargetView *rtv,
             int w, int h, const float clear_rgba[4])
{
	egfx_d3d_shared_t *sh = g->sh;
	d3d_setup_pass(sh, rtv, w, h, clear_rgba);
	if (g->srv) {
		ID3D11DeviceContext_VSSetShader(sh->ctx, sh->px_vs, NULL, 0);
		ID3D11DeviceContext_PSSetShader(sh->ctx, sh->px_fs, NULL, 0);
		ID3D11DeviceContext_PSSetShaderResources(sh->ctx, 0, 1, &g->srv);
		ID3D11DeviceContext_PSSetSamplers(sh->ctx, 0, 1, &sh->linear_samp);
		ID3D11DeviceContext_Draw(sh->ctx, 4, 0);
		ID3D11ShaderResourceView *null_srv = NULL;
		ID3D11DeviceContext_PSSetShaderResources(sh->ctx, 0, 1, &null_srv);
	}
	ID3D11DeviceContext_OMSetRenderTargets(sh->ctx, 0, NULL, NULL);
}

bool
egfx_gpu_px_render (egfx_gpu_px_t *g, int phys_w, int phys_h, const float clear_rgba[4])
{
	if (!g || !g->sc || phys_w <= 0 || phys_h <= 0)
		return false;
	EnterCriticalSection(&g->sh->ctx_mu);
	if (!d3d_ensure_sc_rtv(g->sh, g->sc, &g->sc_rtv, &g->sc_w, &g->sc_h, phys_w, phys_h)) {
		LeaveCriticalSection(&g->sh->ctx_mu);
		return false;
	}
	d3d_px_draw(g, g->sc_rtv, phys_w, phys_h, clear_rgba);
	IDXGISwapChain1_Present(g->sc, 0, 0);
	LeaveCriticalSection(&g->sh->ctx_mu);
	return true;
}

bool
egfx_gpu_px_grab (egfx_gpu_px_t *g, int w, int h,
                  const float clear_rgba[4], uint8_t *dst_rgba)
{
	if (!g || !dst_rgba || w <= 0 || h <= 0)
		return false;
	EnterCriticalSection(&g->sh->ctx_mu);
	bool ok = d3d_grab_ensure(g->sh->dev, &g->grab, w, h);
	if (ok) {
		d3d_px_draw(g, g->grab.rtv, w, h, clear_rgba);
		ok = d3d_grab_readback(g->sh->ctx, &g->grab, w, h, dst_rgba);
	}
	LeaveCriticalSection(&g->sh->ctx_mu);
	return ok;
}

void
egfx_gpu_px_destroy (egfx_gpu_px_t *g)
{
	if (!g)
		return;
	EnterCriticalSection(&g->sh->ctx_mu);
	d3d_grab_release(&g->grab);
	if (g->srv)    ID3D11ShaderResourceView_Release(g->srv);
	if (g->tex)    ID3D11Texture2D_Release(g->tex);
	if (g->sc_rtv) ID3D11RenderTargetView_Release(g->sc_rtv);
	LeaveCriticalSection(&g->sh->ctx_mu);
	free(g);
}

/* -------------------------------------------------------------------------
   Direct3D 11 Backend for `egfx-2d' Provider
   ------------------------------------------------------------------------- */

typedef struct {
	float res[2];
	float scale;
	int32_t base_idx;
} d3d_d2_uniforms_t;

typedef struct {
	float rect[4];
	float clip[4];
	float res[2];
	float scale;
	float radius;
	float opacity;
	float pad[3];
} d3d_img_uniforms_t;

typedef struct {
	float res[2];
	float scale;
	float pad;
} d3d_lbl_uniforms_t;

struct egfx_gpu_2d {
	egfx_d3d_shared_t *sh;
	IDXGISwapChain1 *sc;
	ID3D11RenderTargetView *sc_rtv;
	int sc_w, sc_h;

	ID3D11Texture2D *font_tex;
	ID3D11ShaderResourceView *font_srv;
	ID3D11Texture2D *atlas_tex;
	ID3D11ShaderResourceView *atlas_srv;
	ID3D11Texture2D *img_texs[EGFX_D3D_IMG_SLOTS];
	ID3D11ShaderResourceView *img_srvs[EGFX_D3D_IMG_SLOTS];

	float *shapes_cpu;
	int shapes_count, shapes_cap;
	uint64_t shapes_gen, shapes_uploaded_gen;
	ID3D11Buffer *shape_buf;
	ID3D11ShaderResourceView *shape_srv;
	size_t shape_cap_f4;

	float *groups_cpu;
	int groups_count, groups_cap;
	uint64_t groups_gen, groups_uploaded_gen;
	ID3D11Buffer *group_buf;
	ID3D11ShaderResourceView *group_srv;
	size_t group_cap_f4;

	ID3D11Buffer *label_buf;
	ID3D11ShaderResourceView *label_srv;
	size_t label_cap_f4;

	d3d_grab_t grab;
	bool in_frame;
	bool frame_offscreen;
};

static bool
d3d_create_font_tex (ID3D11Device *dev, const uint8_t font8x8[95][8],
                     ID3D11Texture2D **out_tex, ID3D11ShaderResourceView **out_srv)
{
	const int w = 95 * 8, h = 8;
	uint8_t *px = calloc((size_t) w * (size_t) h, 1);
	if (!px)
		return false;
	for (int ch = 0; ch < 95; ch++) {
		for (int row = 0; row < 8; row++) {
			uint8_t bits = font8x8[ch][row];
			for (int col = 0; col < 8; col++)
				px[row * w + ch * 8 + col] = (bits & (0x80u >> col)) ? 255 : 0;
		}
	}
	D3D11_TEXTURE2D_DESC td;
	memset(&td, 0, sizeof td);
	td.Width = (UINT) w;
	td.Height = (UINT) h;
	td.MipLevels = 1;
	td.ArraySize = 1;
	td.Format = DXGI_FORMAT_R8_UNORM;
	td.SampleDesc.Count = 1;
	td.Usage = D3D11_USAGE_IMMUTABLE;
	td.BindFlags = D3D11_BIND_SHADER_RESOURCE;
	D3D11_SUBRESOURCE_DATA init = { px, (UINT) w, 0 };
	HRESULT hr = ID3D11Device_CreateTexture2D(dev, &td, &init, out_tex);
	free(px);
	if (FAILED(hr) || !*out_tex)
		return false;
	hr = ID3D11Device_CreateShaderResourceView(dev, (ID3D11Resource *) *out_tex, NULL, out_srv);
	if (FAILED(hr) || !*out_srv) {
		ID3D11Texture2D_Release(*out_tex);
		*out_tex = NULL;
		return false;
	}
	return true;
}

static bool
d3d_ensure_atlas (egfx_gpu_2d_t *g)
{
	if (g->atlas_tex && g->atlas_srv)
		return true;
	D3D11_TEXTURE2D_DESC td;
	memset(&td, 0, sizeof td);
	td.Width = EGFX_D3D_ATLAS_SIZE;
	td.Height = EGFX_D3D_ATLAS_SIZE;
	td.MipLevels = 1;
	td.ArraySize = 1;
	td.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
	td.SampleDesc.Count = 1;
	td.Usage = D3D11_USAGE_DEFAULT;
	td.BindFlags = D3D11_BIND_SHADER_RESOURCE;
	if (FAILED(ID3D11Device_CreateTexture2D(g->sh->dev, &td, NULL, &g->atlas_tex)) || !g->atlas_tex)
		return false;
	if (FAILED(ID3D11Device_CreateShaderResourceView(
		    g->sh->dev, (ID3D11Resource *) g->atlas_tex, NULL, &g->atlas_srv)) || !g->atlas_srv) {
		ID3D11Texture2D_Release(g->atlas_tex);
		g->atlas_tex = NULL;
		return false;
	}
	return true;
}

egfx_gpu_2d_t *
egfx_gpu_2d_create (const egfx_gpu_desc_t *gpu, const uint8_t font8x8[95][8])
{
	if (!gpu || gpu->api != EGFX_GPU_D3D11
	    || !gpu->d3d11_device || !gpu->d3d11_context || !gpu->dxgi_swapchain)
		return NULL;
	egfx_d3d_shared_t *sh = d3d_get_shared(
		(ID3D11Device *) gpu->d3d11_device,
		(ID3D11DeviceContext *) gpu->d3d11_context);
	if (!sh)
		return NULL;
	egfx_gpu_2d_t *g = calloc(1, sizeof *g);
	if (!g)
		return NULL;
	g->sh = sh;
	g->sc = (IDXGISwapChain1 *) gpu->dxgi_swapchain;
	if (!d3d_create_font_tex(sh->dev, font8x8, &g->font_tex, &g->font_srv)) {
		free(g);
		return NULL;
	}
	float id_grp[8] = { 0.0f, 0.0f, 1.0f, 1.0f, 0.0f, 0.0f, 0.0f, 0.0f };
	egfx_gpu_2d_upload_groups(g, id_grp, 1);
	return g;
}

void
egfx_gpu_2d_resize (egfx_gpu_2d_t *g, int phys_w, int phys_h)
{
	(void) phys_w; (void) phys_h;
	if (!g)
		return;
	EnterCriticalSection(&g->sh->ctx_mu);
	if (g->sc_rtv) {
		ID3D11RenderTargetView_Release(g->sc_rtv);
		g->sc_rtv = NULL;
		g->sc_w = g->sc_h = 0;
	}
	LeaveCriticalSection(&g->sh->ctx_mu);
}

void
egfx_gpu_2d_upload_shapes (egfx_gpu_2d_t *g, const float *packed, int count)
{
	if (!g)
		return;
	if (count <= 0 || !packed) {
		g->shapes_count = 0;
		g->shapes_gen++;
		return;
	}
	if (count > g->shapes_cap) {
		int ncap = g->shapes_cap ? g->shapes_cap * 2 : 64;
		while (ncap < count) ncap *= 2;
		float *nb = realloc(g->shapes_cpu, (size_t) ncap * 36u * sizeof(float));
		if (!nb)
			return;
		g->shapes_cpu = nb;
		g->shapes_cap = ncap;
	}
	memcpy(g->shapes_cpu, packed, (size_t) count * 36u * sizeof(float));
	g->shapes_count = count;
	g->shapes_gen++;
}

void
egfx_gpu_2d_patch_shape_row (egfx_gpu_2d_t *g, int idx, const float row36[36])
{
	if (!g || !g->shapes_cpu || idx < 0 || idx >= g->shapes_count || !row36)
		return;
	memcpy(g->shapes_cpu + (size_t) idx * 36u, row36, 36u * sizeof(float));
	g->shapes_gen++;
}

void
egfx_gpu_2d_upload_groups (egfx_gpu_2d_t *g, const float *buf8, int count)
{
	if (!g || count <= 0 || !buf8)
		return;
	if (count > g->groups_cap) {
		int ncap = g->groups_cap ? g->groups_cap * 2 : 32;
		while (ncap < count) ncap *= 2;
		float *nb = realloc(g->groups_cpu, (size_t) ncap * 8u * sizeof(float));
		if (!nb)
			return;
		g->groups_cpu = nb;
		g->groups_cap = ncap;
	}
	memcpy(g->groups_cpu, buf8, (size_t) count * 8u * sizeof(float));
	g->groups_count = count;
	g->groups_gen++;
}

void
egfx_gpu_2d_atlas_reset (egfx_gpu_2d_t *g)
{
	if (!g)
		return;
	EnterCriticalSection(&g->sh->ctx_mu);
	if (g->atlas_srv) { ID3D11ShaderResourceView_Release(g->atlas_srv); g->atlas_srv = NULL; }
	if (g->atlas_tex) { ID3D11Texture2D_Release(g->atlas_tex); g->atlas_tex = NULL; }
	LeaveCriticalSection(&g->sh->ctx_mu);
}

void
egfx_gpu_2d_atlas_upload (egfx_gpu_2d_t *g, int x, int y, int w, int h,
                          const uint8_t *rgba)
{
	if (!g || !rgba || w <= 0 || h <= 0)
		return;
	EnterCriticalSection(&g->sh->ctx_mu);
	if (d3d_ensure_atlas(g)) {
		D3D11_BOX box = {
			(UINT) x, (UINT) y, 0,
			(UINT) (x + w), (UINT) (y + h), 1
		};
		ID3D11DeviceContext_UpdateSubresource(
			g->sh->ctx, (ID3D11Resource *) g->atlas_tex,
			0, &box, rgba, (UINT) w * 4u, 0);
	}
	LeaveCriticalSection(&g->sh->ctx_mu);
}

uint32_t
egfx_gpu_2d_img_create (egfx_gpu_2d_t *g, int w, int h, const uint8_t *rgba)
{
	if (!g || !rgba || w <= 0 || h <= 0)
		return 0;
	int slot = -1;
	for (int i = 0; i < EGFX_D3D_IMG_SLOTS; i++) {
		if (!g->img_texs[i]) {
			slot = i;
			break;
		}
	}
	if (slot < 0)
		return 0;
	D3D11_TEXTURE2D_DESC td;
	memset(&td, 0, sizeof td);
	td.Width = (UINT) w;
	td.Height = (UINT) h;
	td.MipLevels = 1;
	td.ArraySize = 1;
	td.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
	td.SampleDesc.Count = 1;
	td.Usage = D3D11_USAGE_IMMUTABLE;
	td.BindFlags = D3D11_BIND_SHADER_RESOURCE;
	D3D11_SUBRESOURCE_DATA init = { rgba, (UINT) w * 4u, 0 };
	ID3D11Texture2D *tex = NULL;
	ID3D11ShaderResourceView *srv = NULL;
	if (FAILED(ID3D11Device_CreateTexture2D(g->sh->dev, &td, &init, &tex)) || !tex)
		return 0;
	if (FAILED(ID3D11Device_CreateShaderResourceView(
		    g->sh->dev, (ID3D11Resource *) tex, NULL, &srv)) || !srv) {
		ID3D11Texture2D_Release(tex);
		return 0;
	}
	g->img_texs[slot] = tex;
	g->img_srvs[slot] = srv;
	return (uint32_t) (slot + 1);
}

void
egfx_gpu_2d_img_destroy (egfx_gpu_2d_t *g, uint32_t handle)
{
	if (!g || handle == 0 || handle > EGFX_D3D_IMG_SLOTS)
		return;
	int slot = (int) handle - 1;
	if (g->img_srvs[slot]) { ID3D11ShaderResourceView_Release(g->img_srvs[slot]); g->img_srvs[slot] = NULL; }
	if (g->img_texs[slot]) { ID3D11Texture2D_Release(g->img_texs[slot]); g->img_texs[slot] = NULL; }
}

bool
egfx_gpu_2d_begin_frame (egfx_gpu_2d_t *g, int phys_w, int phys_h,
                         const float clear_rgba[4], bool offscreen)
{
	if (!g || phys_w <= 0 || phys_h <= 0 || g->in_frame)
		return false;

	EnterCriticalSection(&g->sh->ctx_mu);
	ID3D11RenderTargetView *rtv = NULL;
	if (offscreen) {
		if (!d3d_grab_ensure(g->sh->dev, &g->grab, phys_w, phys_h)) {
			LeaveCriticalSection(&g->sh->ctx_mu);
			return false;
		}
		rtv = g->grab.rtv;
	} else {
		if (!g->sc || !d3d_ensure_sc_rtv(g->sh, g->sc, &g->sc_rtv, &g->sc_w, &g->sc_h,
		                                 phys_w, phys_h)) {
			LeaveCriticalSection(&g->sh->ctx_mu);
			return false;
		}
		rtv = g->sc_rtv;
	}

	/* Sync shape and group structured buffers if dirty. */
	if (g->shapes_count > 0 && g->shapes_cpu) {
		size_t need = (size_t) g->shapes_count * 9u;
		if (d3d_ensure_sbuf(g->sh->dev, &g->shape_buf, &g->shape_srv, &g->shape_cap_f4, need)
		    && g->shapes_uploaded_gen != g->shapes_gen) {
			d3d_upload_sbuf(g->sh->ctx, g->shape_buf, g->shapes_cpu,
			                (size_t) g->shapes_count * 36u * sizeof(float));
			g->shapes_uploaded_gen = g->shapes_gen;
		}
	}
	if (g->groups_count > 0 && g->groups_cpu) {
		size_t need = (size_t) g->groups_count * 2u;
		if (d3d_ensure_sbuf(g->sh->dev, &g->group_buf, &g->group_srv, &g->group_cap_f4, need)
		    && g->groups_uploaded_gen != g->groups_gen) {
			d3d_upload_sbuf(g->sh->ctx, g->group_buf, g->groups_cpu,
			                (size_t) g->groups_count * 8u * sizeof(float));
			g->groups_uploaded_gen = g->groups_gen;
		}
	}

	d3d_setup_pass(g->sh, rtv, phys_w, phys_h, clear_rgba);
	g->in_frame = true;
	g->frame_offscreen = offscreen;
	return true;
}

void
egfx_gpu_2d_draw_shapes (egfx_gpu_2d_t *g, int phys_w, int phys_h,
                         float scale, int base_idx, int count)
{
	if (!g || !g->in_frame || count <= 0 || !g->shape_srv || !g->group_srv)
		return;
	egfx_d3d_shared_t *sh = g->sh;
	d3d_d2_uniforms_t u = { { (float) phys_w, (float) phys_h }, scale, base_idx };
	d3d_upload_cbuffer(sh->ctx, sh->cb_d2, &u, sizeof u);

	ID3D11ShaderResourceView *vs_srvs[2] = { g->shape_srv, g->group_srv };
	ID3D11ShaderResourceView *ps_srvs[3] = { g->shape_srv, NULL, g->font_srv };
	ID3D11DeviceContext_VSSetShader(sh->ctx, sh->d2_vs, NULL, 0);
	ID3D11DeviceContext_PSSetShader(sh->ctx, sh->d2_fs, NULL, 0);
	ID3D11DeviceContext_VSSetConstantBuffers(sh->ctx, 0, 1, &sh->cb_d2);
	ID3D11DeviceContext_PSSetConstantBuffers(sh->ctx, 0, 1, &sh->cb_d2);
	ID3D11DeviceContext_VSSetShaderResources(sh->ctx, 0, 2, vs_srvs);
	ID3D11DeviceContext_PSSetShaderResources(sh->ctx, 0, 3, ps_srvs);
	ID3D11DeviceContext_DrawInstanced(sh->ctx, 4, (UINT) count, 0, 0);

	ID3D11ShaderResourceView *nulls[3] = { NULL, NULL, NULL };
	ID3D11DeviceContext_VSSetShaderResources(sh->ctx, 0, 2, nulls);
	ID3D11DeviceContext_PSSetShaderResources(sh->ctx, 0, 3, nulls);
}

void
egfx_gpu_2d_draw_image (egfx_gpu_2d_t *g, uint32_t img_handle,
                        int phys_w, int phys_h, float scale,
                        const float rect[4], float radius,
                        float opacity, const float clip[4])
{
	if (!g || !g->in_frame || img_handle == 0 || img_handle > EGFX_D3D_IMG_SLOTS)
		return;
	ID3D11ShaderResourceView *srv = g->img_srvs[img_handle - 1];
	if (!srv)
		return;
	egfx_d3d_shared_t *sh = g->sh;
	d3d_img_uniforms_t u;
	memset(&u, 0, sizeof u);
	memcpy(u.rect, rect, 4u * sizeof(float));
	memcpy(u.clip, clip, 4u * sizeof(float));
	u.res[0] = (float) phys_w;
	u.res[1] = (float) phys_h;
	u.scale = scale;
	u.radius = radius;
	u.opacity = opacity;
	d3d_upload_cbuffer(sh->ctx, sh->cb_img, &u, sizeof u);

	ID3D11DeviceContext_VSSetShader(sh->ctx, sh->img_vs, NULL, 0);
	ID3D11DeviceContext_PSSetShader(sh->ctx, sh->img_fs, NULL, 0);
	ID3D11DeviceContext_VSSetConstantBuffers(sh->ctx, 0, 1, &sh->cb_img);
	ID3D11DeviceContext_PSSetConstantBuffers(sh->ctx, 0, 1, &sh->cb_img);
	ID3D11DeviceContext_PSSetShaderResources(sh->ctx, 0, 1, &srv);
	ID3D11DeviceContext_PSSetSamplers(sh->ctx, 0, 1, &sh->linear_samp);
	ID3D11DeviceContext_Draw(sh->ctx, 4, 0);

	ID3D11ShaderResourceView *null_srv = NULL;
	ID3D11DeviceContext_PSSetShaderResources(sh->ctx, 0, 1, &null_srv);
}

void
egfx_gpu_2d_draw_labels (egfx_gpu_2d_t *g, int phys_w, int phys_h,
                         float scale, const float *inst16, int count)
{
	if (!g || !g->in_frame || !g->atlas_srv || !inst16 || count <= 0)
		return;
	egfx_d3d_shared_t *sh = g->sh;
	size_t need = (size_t) count * 4u;
	if (!d3d_ensure_sbuf(sh->dev, &g->label_buf, &g->label_srv, &g->label_cap_f4, need))
		return;
	d3d_upload_sbuf(sh->ctx, g->label_buf, inst16, (size_t) count * 16u * sizeof(float));

	d3d_lbl_uniforms_t u = { { (float) phys_w, (float) phys_h }, scale, 0.0f };
	d3d_upload_cbuffer(sh->ctx, sh->cb_lbl, &u, sizeof u);

	ID3D11DeviceContext_VSSetShader(sh->ctx, sh->lbl_vs, NULL, 0);
	ID3D11DeviceContext_PSSetShader(sh->ctx, sh->lbl_fs, NULL, 0);
	ID3D11DeviceContext_VSSetConstantBuffers(sh->ctx, 0, 1, &sh->cb_lbl);
	ID3D11DeviceContext_VSSetShaderResources(sh->ctx, 0, 1, &g->label_srv);
	ID3D11DeviceContext_PSSetShaderResources(sh->ctx, 1, 1, &g->atlas_srv);
	ID3D11DeviceContext_PSSetSamplers(sh->ctx, 0, 1, &sh->linear_samp);
	ID3D11DeviceContext_DrawInstanced(sh->ctx, 4, (UINT) count, 0, 0);

	ID3D11ShaderResourceView *null_srv = NULL;
	ID3D11DeviceContext_VSSetShaderResources(sh->ctx, 0, 1, &null_srv);
	ID3D11DeviceContext_PSSetShaderResources(sh->ctx, 1, 1, &null_srv);
}

bool
egfx_gpu_2d_end_frame (egfx_gpu_2d_t *g, uint8_t *grab_dst_rgba,
                       int grab_w, int grab_h)
{
	if (!g || !g->in_frame)
		return false;
	bool offscreen = g->frame_offscreen;
	g->in_frame = false;
	ID3D11DeviceContext_OMSetRenderTargets(g->sh->ctx, 0, NULL, NULL);

	bool ok = true;
	if (offscreen && grab_dst_rgba && grab_w > 0 && grab_h > 0) {
		ok = d3d_grab_readback(g->sh->ctx, &g->grab, grab_w, grab_h, grab_dst_rgba);
	} else if (g->sc) {
		IDXGISwapChain1_Present(g->sc, 0, 0);
	}
	LeaveCriticalSection(&g->sh->ctx_mu);
	return ok;
}

void
egfx_gpu_2d_destroy (egfx_gpu_2d_t *g)
{
	if (!g)
		return;
	EnterCriticalSection(&g->sh->ctx_mu);
	d3d_grab_release(&g->grab);
	if (g->sc_rtv)    ID3D11RenderTargetView_Release(g->sc_rtv);
	if (g->font_srv)  ID3D11ShaderResourceView_Release(g->font_srv);
	if (g->font_tex)  ID3D11Texture2D_Release(g->font_tex);
	if (g->atlas_srv) ID3D11ShaderResourceView_Release(g->atlas_srv);
	if (g->atlas_tex) ID3D11Texture2D_Release(g->atlas_tex);
	for (int i = 0; i < EGFX_D3D_IMG_SLOTS; i++) {
		if (g->img_srvs[i]) ID3D11ShaderResourceView_Release(g->img_srvs[i]);
		if (g->img_texs[i]) ID3D11Texture2D_Release(g->img_texs[i]);
	}
	if (g->shape_srv) ID3D11ShaderResourceView_Release(g->shape_srv);
	if (g->shape_buf) ID3D11Buffer_Release(g->shape_buf);
	if (g->group_srv) ID3D11ShaderResourceView_Release(g->group_srv);
	if (g->group_buf) ID3D11Buffer_Release(g->group_buf);
	if (g->label_srv) ID3D11ShaderResourceView_Release(g->label_srv);
	if (g->label_buf) ID3D11Buffer_Release(g->label_buf);
	LeaveCriticalSection(&g->sh->ctx_mu);
	free(g->shapes_cpu);
	free(g->groups_cpu);
	free(g);
}
