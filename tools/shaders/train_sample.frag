#version 450

layout(location = 0) in vec2 v_uv;
layout(location = 0) out vec4 o_color;

layout(set = 0, binding = 0) uniform sampler2D u_tex;
layout(set = 0, binding = 1) uniform UBO {
   vec4 tint;
} ubo;

layout(constant_id = 0) const float spec_scale = 1.0;

void main()
{
   o_color = texture(u_tex, v_uv) * ubo.tint * spec_scale;
}
