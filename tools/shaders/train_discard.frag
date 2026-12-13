#version 450

layout(location = 0) in vec2 v_uv;
layout(location = 0) out vec4 o_color;

layout(set = 0, binding = 0) uniform sampler2D u_tex;

layout(constant_id = 0) const float spec_scale = 1.0;

void main()
{
   vec4 t = texture(u_tex, v_uv);
   if (t.a < 0.5)
      discard;
   float d = length(v_uv - 0.5);
   if (d > 0.75)
      discard;
   o_color = vec4(t.rgb * spec_scale, 1.0);
}
