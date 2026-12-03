#version 450

layout(push_constant) uniform ImgPush {
    vec4  rect;
    vec4  clip;
    vec2  res;
    float scale;
    float radius;
    float opacity;
} u;

layout(set = 0, binding = 0) uniform sampler2D u_tex;

layout(location = 0) in vec2 v_uv;
layout(location = 1) in vec2 v_px;
layout(location = 0) out vec4 o_col;

float sdRoundBox(vec2 p, vec2 b, float r) {
    vec2 q = abs(p) - b + r;
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

void main() {
    if (u.clip.z > 0.0 && u.clip.w > 0.0) {
        if (v_px.x < u.clip.x || v_px.y < u.clip.y
            || v_px.x > u.clip.x + u.clip.z || v_px.y > u.clip.y + u.clip.w) {
            o_col = vec4(0.0);
            return;
        }
    }
    vec4 texel = texture(u_tex, v_uv);
    float alpha = texel.a * u.opacity;
    if (u.radius > 0.0) {
        vec2 half_sz = u.rect.zw * 0.5;
        vec2 center = u.rect.xy + half_sz;
        float r = min(u.radius, min(half_sz.x, half_sz.y));
        float d = sdRoundBox(v_px - center, half_sz, r);
        float aa = 0.75 / max(u.scale, 1.0);
        alpha *= 1.0 - smoothstep(-aa, aa, d);
    }
    o_col = (alpha <= 0.004) ? vec4(0.0) : vec4(texel.rgb, alpha);
}
