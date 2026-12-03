#version 450

layout(set = 0, binding = 1) uniform sampler2D u_tex;

layout(location = 0)      in vec2  v_uv;
layout(location = 1)      in vec2  v_px;
layout(location = 2) flat in vec4  v_col;
layout(location = 3) flat in vec4  v_clip;
layout(location = 4) flat in float v_is_color;
layout(location = 0) out vec4 o_col;

void main() {
    if (v_clip.z > 0.0 && v_clip.w > 0.0) {
        if (v_px.x < v_clip.x || v_px.y < v_clip.y
            || v_px.x > v_clip.x + v_clip.z || v_px.y > v_clip.y + v_clip.w) {
            o_col = vec4(0.0);
            return;
        }
    }
    vec4 t = texture(u_tex, v_uv);
    float a = t.a * v_col.a;
    if (a <= 0.004) {
        o_col = vec4(0.0);
        return;
    }
    vec3 rgb = (v_is_color > 0.5) ? t.rgb : v_col.rgb;
    o_col = vec4(rgb, a);
}
