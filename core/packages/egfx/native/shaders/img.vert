#version 450

layout(push_constant) uniform ImgPush {
    vec4  rect;
    vec4  clip;
    vec2  res;
    float scale;
    float radius;
    float opacity;
} u;

layout(location = 0) out vec2 v_uv;
layout(location = 1) out vec2 v_px;

void main() {
    vec2 c = vec2((gl_VertexIndex & 1) != 0 ? 1.0 : 0.0,
                  (gl_VertexIndex & 2) != 0 ? 1.0 : 0.0);
    v_uv = c;
    vec2 lp = u.rect.xy + c * u.rect.zw;
    v_px = lp;
    vec2 ndc = (lp * u.scale / max(u.res, vec2(1.0))) * 2.0 - 1.0;
    gl_Position = vec4(ndc, 0.0, 1.0);
}
