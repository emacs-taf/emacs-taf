#version 450

layout(push_constant) uniform LblPush {
    vec2  res;
    float scale;
    int   base_idx;
} u;

layout(std430, set = 0, binding = 0) readonly buffer LblBuf {
    vec4 lcmds[];
};

layout(location = 0)      out vec2  v_uv;
layout(location = 1)      out vec2  v_px;
layout(location = 2) flat out vec4  v_col;
layout(location = 3) flat out vec4  v_clip;
layout(location = 4) flat out float v_is_color;

void main() {
    uint base = uint(u.base_idx + gl_InstanceIndex) * 4u;
    vec4 rect = lcmds[base + 0u];
    vec4 uvr  = lcmds[base + 1u];
    v_col      = lcmds[base + 2u];
    v_clip     = lcmds[base + 3u];
    v_is_color = (uvr.z < 0.0) ? 1.0 : 0.0;
    float du   = abs(uvr.z);
    vec2 c = vec2((gl_VertexIndex & 1) != 0 ? 1.0 : 0.0,
                  (gl_VertexIndex & 2) != 0 ? 1.0 : 0.0);
    v_uv = uvr.xy + c * vec2(du, uvr.w);
    vec2 lp = rect.xy + c * rect.zw;
    v_px = lp;
    vec2 ndc = (lp * u.scale / max(u.res, vec2(1.0))) * 2.0 - 1.0;
    gl_Position = vec4(ndc, 0.0, 1.0);
}
