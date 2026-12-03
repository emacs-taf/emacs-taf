#version 450

layout(push_constant) uniform D2Push {
    vec2  res;
    float scale;
    int   base_idx;
} u;

layout(std430, set = 0, binding = 0) readonly buffer CmdBuf {
    vec4 cmds[];
};

layout(std430, set = 0, binding = 1) readonly buffer GrpBuf {
    vec4 groups[];
};

layout(location = 0)  flat out int  v_idx;
layout(location = 1)  flat out vec4 v_c0;
layout(location = 2)  flat out vec4 v_c1;
layout(location = 3)  flat out vec4 v_c2;
layout(location = 4)  flat out vec4 v_fill;
layout(location = 5)  flat out vec4 v_stroke;
layout(location = 6)  flat out vec4 v_clip;
layout(location = 7)  flat out vec4 v_gxf;
layout(location = 8)  flat out vec4 v_gclip;
layout(location = 9)       out vec2 v_px;
layout(location = 10)      out vec2 v_wpx;

void main() {
    int idx = u.base_idx + gl_InstanceIndex;
    v_idx = idx;
    uint base = uint(idx) * 9u;
    vec4 c0     = cmds[base + 0u];
    vec4 c1     = cmds[base + 1u];
    vec4 c2     = cmds[base + 2u];
    vec4 fill   = cmds[base + 3u];
    vec4 stroke = cmds[base + 4u];
    vec4 clip   = cmds[base + 5u];
    vec4 c8     = cmds[base + 8u];
    uint gslot  = uint(max(int(c8.x + 0.5), 0));
    vec4 gxf    = groups[gslot * 2u + 0u];
    vec4 gclip  = groups[gslot * 2u + 1u];

    v_c0     = c0;
    v_c1     = c1;
    v_c2     = c2;
    v_fill   = fill;
    v_stroke = stroke;
    v_clip   = clip;
    v_gxf    = gxf;
    v_gclip  = gclip;

    if (gxf.w <= 0.001) {
        gl_Position = vec4(2.0, 2.0, 0.0, 1.0);
        v_px = vec2(0.0);
        v_wpx = vec2(0.0);
        return;
    }

    float gsc = max(gxf.z, 0.001);
    int kind = int(c0.x + 0.5);
    float pad = max(c2.z * 0.5, 0.0) + 3.0 / gsc;
    vec2 log_res = u.res / max(u.scale, 0.001);
    vec2 bmin = vec2(0.0);
    vec2 bmax = log_res;

    if (kind == 1 || kind == 2 || kind == 8) {
        bmin = vec2(c0.y, c0.z) - pad;
        bmax = vec2(c0.y + c0.w, c0.z + c1.x) + pad;
    } else if (kind == 9) {
        float margin = max(c1.y, 0.5 / gsc) * 2.5 + max(c1.z, 0.0) + 3.0 / gsc;
        bmin = vec2(c0.y, c0.z) - margin;
        bmax = vec2(c0.y + c0.w, c0.z + c1.x) + margin;
    } else if (kind == 3 || kind == 7) {
        float r = c0.w + pad;
        bmin = vec2(c0.y - r, c0.z - r);
        bmax = vec2(c0.y + r, c0.z + r);
    } else if (kind == 4) {
        bmin = min(vec2(c0.y, c0.z), vec2(c0.w, c1.x)) - pad;
        bmax = max(vec2(c0.y, c0.z), vec2(c0.w, c1.x)) + pad;
    } else if (kind == 5) {
        vec2 p0 = vec2(c0.y, c0.z), p1 = vec2(c0.w, c1.x);
        vec2 p2 = vec2(c1.y, c1.z), p3 = vec2(c1.w, c2.x);
        bmin = min(min(p0, p1), min(p2, p3)) - pad;
        bmax = max(max(p0, p1), max(p2, p3)) + pad;
    } else if (kind == 6) {
        vec2 a = vec2(c0.y, c0.z), b = vec2(c0.w, c1.x), c = vec2(c1.y, c1.z);
        bmin = min(a, min(b, c)) - pad;
        bmax = max(a, max(b, c)) + pad;
    }

    vec2 wmin = bmin * gxf.z + gxf.xy;
    vec2 wmax = bmax * gxf.z + gxf.xy;
    if (wmax.x < 0.0 || wmax.y < 0.0 || wmin.x > log_res.x || wmin.y > log_res.y) {
        gl_Position = vec4(2.0, 2.0, 0.0, 1.0);
        v_px = vec2(0.0);
        v_wpx = vec2(0.0);
        return;
    }
    if (gclip.z > 0.0 && gclip.w > 0.0) {
        if (wmax.x < gclip.x || wmax.y < gclip.y
            || wmin.x > gclip.x + gclip.z || wmin.y > gclip.y + gclip.w) {
            gl_Position = vec4(2.0, 2.0, 0.0, 1.0);
            v_px = vec2(0.0);
            v_wpx = vec2(0.0);
            return;
        }
    }

    vec2 corner = vec2((gl_VertexIndex & 1) != 0 ? 1.0 : 0.0,
                       (gl_VertexIndex & 2) != 0 ? 1.0 : 0.0);
    vec2 lp = mix(bmin, bmax, corner);
    vec2 wp = lp * gxf.z + gxf.xy;
    v_px = lp;
    v_wpx = wp;
    vec2 ndc = (wp * u.scale / max(u.res, vec2(1.0))) * 2.0 - 1.0;
    gl_Position = vec4(ndc, 0.0, 1.0);
}
