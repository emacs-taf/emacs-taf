#version 450

layout(push_constant) uniform D2Push {
    vec2  res;
    float scale;
    int   base_idx;
} u;

layout(std430, set = 0, binding = 0) readonly buffer CmdBuf {
    vec4 cmds[];
};

layout(set = 0, binding = 2) uniform sampler2D u_font;

layout(location = 0)  flat in int  v_idx;
layout(location = 1)  flat in vec4 v_c0;
layout(location = 2)  flat in vec4 v_c1;
layout(location = 3)  flat in vec4 v_c2;
layout(location = 4)  flat in vec4 v_fill;
layout(location = 5)  flat in vec4 v_stroke;
layout(location = 6)  flat in vec4 v_clip;
layout(location = 7)  flat in vec4 v_gxf;
layout(location = 8)  flat in vec4 v_gclip;
layout(location = 9)       in vec2 v_px;
layout(location = 10)      in vec2 v_wpx;

layout(location = 0) out vec4 o_col;

float sdRoundBox(vec2 p, vec2 b, float r) {
    vec2 q = abs(p) - b + r;
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

float sdSegment(vec2 p, vec2 a, vec2 b) {
    vec2 pa = p - a, ba = b - a;
    float h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-6), 0.0, 1.0);
    return length(pa - ba * h);
}

float sdCubicApprox(vec2 p, vec2 p0, vec2 p1, vec2 p2, vec2 p3) {
    float d = 1e9;
    vec2 prev = p0;
    for (int i = 1; i <= 16; i++) {
        float t = float(i) / 16.0;
        float w = 1.0 - t;
        vec2 cur = w*w*w*p0 + 3.0*w*w*t*p1 + 3.0*w*t*t*p2 + t*t*t*p3;
        d = min(d, sdSegment(p, prev, cur));
        prev = cur;
    }
    return d;
}

float sdTriangle(vec2 p, vec2 p0, vec2 p1, vec2 p2) {
    vec2 e0 = p1 - p0, e1 = p2 - p1, e2 = p0 - p2;
    vec2 v0 = p - p0, v1 = p - p1, v2 = p - p2;
    vec2 pq0 = v0 - e0 * clamp(dot(v0, e0) / max(dot(e0, e0), 1e-6), 0.0, 1.0);
    vec2 pq1 = v1 - e1 * clamp(dot(v1, e1) / max(dot(e1, e1), 1e-6), 0.0, 1.0);
    vec2 pq2 = v2 - e2 * clamp(dot(v2, e2) / max(dot(e2, e2), 1e-6), 0.0, 1.0);
    float s = sign(e0.x * e2.y - e0.y * e2.x);
    vec2 d = min(min(vec2(dot(pq0, pq0), s * (v0.x * e0.y - v0.y * e0.x)),
                     vec2(dot(pq1, pq1), s * (v1.x * e1.y - v1.y * e1.x))),
                     vec2(dot(pq2, pq2), s * (v2.x * e2.y - v2.y * e2.x)));
    return -sqrt(d.x) * sign(d.y);
}

float sdArcWedge(vec2 p, float r_out, float r_in, float a0, float sweep) {
    float sw = clamp(sweep, 0.0, 6.2831853);
    float len_p = length(p);
    float d_rad = (r_in > 0.0) ? max(len_p - r_out, r_in - len_p) : (len_p - r_out);
    if (sw >= 6.282) return d_rad;
    float mid = a0 + sw * 0.5;
    float half_sw = sw * 0.5;
    float cs = cos(-mid), sn = sin(-mid);
    vec2 q = vec2(cs * p.x - sn * p.y, abs(sn * p.x + cs * p.y));
    vec2 dir = vec2(cos(half_sw), sin(half_sw));
    float m = length(q - dir * clamp(dot(q, dir), max(r_in, 0.0), r_out));
    float side = sign(dir.x * q.y - dir.y * q.x);
    return max(d_rad, m * side);
}

void main() {
    if (v_gclip.z > 0.0 && v_gclip.w > 0.0) {
        if (v_wpx.x < v_gclip.x || v_wpx.y < v_gclip.y
            || v_wpx.x > v_gclip.x + v_gclip.z || v_wpx.y > v_gclip.y + v_gclip.w) {
            o_col = vec4(0.0);
            return;
        }
    }
    vec4 clip = v_clip;
    if (clip.z > 0.0 && clip.w > 0.0) {
        if (v_px.x < clip.x || v_px.y < clip.y
            || v_px.x > clip.x + clip.z || v_px.y > clip.y + clip.w) {
            o_col = vec4(0.0);
            return;
        }
    }

    vec4 c0 = v_c0;
    vec4 c1 = v_c1;
    vec4 c2 = v_c2;
    vec4 fill = v_fill;
    vec4 stroke = v_stroke;
    float gsc = max(v_gxf.z, 0.001);
    float gop = v_gxf.w;
    int kind = int(c0.x + 0.5);

    if (kind == 9) {
        float blur = max(c1.y, 0.5 / gsc);
        float spread = c1.z;
        vec2 half_sz = max(vec2(c0.w, c1.x) * 0.5 + vec2(spread), vec2(0.5 / gsc));
        vec2 center = vec2(c0.y, c0.z) + vec2(c0.w, c1.x) * 0.5;
        float r = min(max(c2.y + spread, 0.0), min(half_sz.x, half_sz.y));
        float d = sdRoundBox(v_px - center, half_sz, r);
        float sigma = max(blur * 0.55, 0.5 / gsc);
        float e = exp(-1.6 * clamp(d / sigma, -10.0, 10.0));
        float a = fill.a * gop * (e / (1.0 + e));
        o_col = (a <= 0.002) ? vec4(0.0) : vec4(fill.rgb, a);
        return;
    }

    int grad_mode = int(c2.w + 0.5);
    if (grad_mode != 0) {
        uint base = uint(v_idx) * 9u;
        vec4 gp = cmds[base + 6u];
        vec4 gc = cmds[base + 7u];
        if (grad_mode == 1) {
            vec2 d0 = gp.zw - gp.xy;
            float t = clamp(dot(v_px - gp.xy, d0) / max(dot(d0, d0), 1e-6), 0.0, 1.0);
            fill = mix(fill, gc, t);
        } else if (grad_mode == 2) {
            float t = clamp(length(v_px - gp.xy) / max(gp.z, 1e-6), 0.0, 1.0);
            fill = mix(fill, gc, t);
        }
    }

    fill.a *= gop;
    stroke.a *= gop;

    if (kind == 8) {
        vec2 uv = (v_px - vec2(c0.y, c0.z)) / max(vec2(c0.w, c1.x), vec2(1e-4));
        if (uv.x < 0.0 || uv.x >= 1.0 || uv.y < 0.0 || uv.y >= 1.0) {
            o_col = vec4(0.0);
            return;
        }
        int ch = clamp(int(c2.y + 0.5) - 32, 0, 94);
        int gx = clamp(int(floor(uv.x * 8.0)), 0, 7);
        int gy = clamp(int(floor(uv.y * 8.0)), 0, 7);
        float a = texelFetch(u_font, ivec2(ch * 8 + gx, gy), 0).r;
        o_col = (a <= 0.1) ? vec4(0.0) : vec4(fill.rgb, fill.a * a);
        return;
    }

    float aa = (0.75 / max(u.scale, 1.0)) / gsc;
    float lw = c2.z;
    float d = 1e6;
    bool stroked_only = false;

    if (kind == 1 || kind == 2) {
        vec2 half_sz = vec2(c0.w, c1.x) * 0.5;
        vec2 center = vec2(c0.y, c0.z) + half_sz;
        float r = (kind == 2) ? min(c2.y, min(half_sz.x, half_sz.y)) : 0.0;
        d = sdRoundBox(v_px - center, half_sz, r);
    } else if (kind == 3) {
        d = length(v_px - vec2(c0.y, c0.z)) - c0.w;
    } else if (kind == 4) {
        d = sdSegment(v_px, vec2(c0.y, c0.z), vec2(c0.w, c1.x)) - max(lw * 0.5, 0.5 / gsc);
        stroked_only = true;
    } else if (kind == 5) {
        d = sdCubicApprox(v_px, vec2(c0.y, c0.z), vec2(c0.w, c1.x),
                          vec2(c1.y, c1.z), vec2(c1.w, c2.x)) - max(lw * 0.5, 0.5 / gsc);
        stroked_only = true;
    } else if (kind == 6) {
        d = sdTriangle(v_px, vec2(c0.y, c0.z), vec2(c0.w, c1.x), vec2(c1.y, c1.z));
    } else if (kind == 7) {
        d = sdArcWedge(v_px - vec2(c0.y, c0.z), c0.w, c1.x, c1.y, c1.z);
    }

    vec4 col = vec4(0.0);
    if (stroked_only) {
        float a = 1.0 - smoothstep(-aa, aa, d);
        col = vec4(stroke.rgb, stroke.a * a);
    } else {
        float edge_lo = (kind == 6) ? 0.0 : -aa;
        float fill_a = (fill.a > 0.0) ? (1.0 - smoothstep(edge_lo, aa, d)) * fill.a : 0.0;
        col = vec4(fill.rgb, fill_a);
        if (stroke.a > 0.0 && lw > 0.0) {
            float sd = abs(d) - lw * 0.5;
            float sa = (1.0 - smoothstep(-aa, aa, sd)) * stroke.a;
            col.rgb = mix(col.rgb, stroke.rgb, sa / max(sa + col.a * (1.0 - sa), 1e-5));
            col.a = sa + col.a * (1.0 - sa);
        }
    }
    o_col = (col.a <= 0.001) ? vec4(0.0) : col;
}
