#version 450

layout(location = 0) in vec2 v_uv;
layout(location = 0) out vec4 o_color;

layout(set = 0, binding = 0) uniform sampler2D u_tex;

layout(constant_id = 0) const float spec_scale = 1.0;

void main()
{
   uint acc = uint(v_uv.x * 255.0);
   for (uint i = 0u; i < 32u; i++)
      acc = acc * 1664525u + 1013904223u + uint(v_uv.y * 255.0);
   vec4 t = texture(u_tex, v_uv);
   o_color = vec4(t.rgb * (float(acc & 0xFFu) / 255.0) * spec_scale, 1.0);
}
