// Shared Metal shaders for the Finder preview, thumbnails and the standalone viewer.
// Embedding the source also allows building with just Swift and the macOS SDK.
enum Shader {
    static let source = #"""
    #include <metal_stdlib>
    using namespace metal;
    struct Vertex {
        float3 position, normal;
        float4 tangent, color;
        float2 uv, uv1;
    };
    struct Camera {
        float4 right, up, back, center;
        float4 scalePan;  // scale X/Y, normalized pan X/Y
        float4 style;     // display mode, background, aspect, lighting preset
        float4 key;       // camera-space key direction and shadow texel size
        float4 shadowX, shadowY, shadowZ;
    };
    struct Surface {
        float4 color, emission;
        float4 parameters;   // metallic, roughness, normal strength, occlusion strength
        float4 alpha;        // cutoff, blend, unlit, artist lighting
        int4 uvSets;
    };
    struct Varyings {
        float4 position [[position]];
        float3 shadow;
        float3 normal;
        float4 tangent;
        float4 color;
        float2 uv, uv1;
    };
    struct Screen { float4 position [[position]]; float2 xy; };

    vertex Screen screenVertex(uint id [[vertex_id]]) {
        float2 p = float2(id == 1 ? 3 : -1, id == 2 ? 3 : -1);
        return {float4(p, 1, 1), p};
    }

    fragment float4 screenColor(Screen v [[stage_in]], constant Camera &c [[buffer(0)]]) {
        float2 offset = (v.xy - float2(0, 0.23)) * float2(c.style.z, 0.91);
        float light = exp(-1.24 * dot(offset, offset));
        float3 rgb = c.style.y == 0 ? mix(float3(0.012,0.016,0.025), float3(0.063,0.080,0.107), light)
                                   : mix(float3(0.70,0.75,0.82),float3(0.98,0.985,1.0),light);
        // A tiny, static dither keeps the low-contrast backdrop free of color bands.
        float noise = fract(52.982 * fract(dot(v.position.xy, float2(0.06711,0.00584)))) - 0.5;
        return float4(rgb + noise * (c.style.y == 0 ? 0.0014 : 0.005), 1);
    }

    // Project both the casting mesh and receiving surface through the same light.
    float3 lightSpace(float3 p, constant Camera &c) {
        float4 pos = float4(p,1);
        return float3(dot(c.shadowX,pos), dot(c.shadowY,pos), 0.5 - 0.5 * dot(c.shadowZ,pos));
    }
    struct Caster {
        float4 position [[position]];
        float2 uv, uv1;
        float alpha;
    };
    vertex Caster shadowVertex(const device Vertex *verts [[buffer(0)]],
                               constant Camera &c [[buffer(1)]], uint id [[vertex_id]]) {
        Vertex v = verts[id];
        return {float4(lightSpace(v.position,c),1), v.uv, v.uv1, v.color.a};
    }
    fragment void shadowCutout(Caster v [[stage_in]], constant Surface &s [[buffer(1)]],
                               texture2d<float> baseMap [[texture(0)]], sampler baseS [[sampler(0)]]) {
        if (s.alpha.x >= 0) {
            float opacity = baseMap.sample(baseS, s.uvSets.x == 1 ? v.uv1 : v.uv).a;
            if (opacity * s.color.a * v.alpha < s.alpha.x) discard_fragment();
        }
    }

    float visibility(depth2d<float> depth, float3 projected, float texel, float cosine) {
        constexpr sampler compare(coord::normalized, filter::linear, address::clamp_to_edge,
                                  compare_func::less_equal);
        float2 uv = projected.xy * float2(0.5,-0.5) + 0.5;
        // Widen the bias towards grazing angles to prevent self-shadow speckles.
        float z = projected.z - texel * (0.38 + 0.68 * (1.0 - saturate(cosine)));
        float sum = 0;
        for (int y = -1; y <= 1; ++y) {
            for (int x = -1; x <= 1; ++x) {
                float weight = (x == 0 ? 2.0 : 1.0) * (y == 0 ? 2.0 : 1.0);
                sum += weight * depth.sample_compare(compare, uv + float2(x,y) * (texel * 1.35), z);
            }
        }
        return sum / 16.0;
    }

    vertex Varyings modelVertex(const device Vertex *verts [[buffer(0)]],
                                constant Camera &c [[buffer(1)]], uint id [[vertex_id]]) {
        Vertex v = verts[id];
        float3x3 basis(c.right.xyz, c.up.xyz, c.back.xyz);
        float3 p = (v.position - c.center.xyz) * basis;
        float4 clip = float4(p.xy * c.scalePan.xy + c.scalePan.zw, 0.5 - p.z * c.center.w, 1);
        return {clip, lightSpace(v.position,c), v.normal * basis, float4(v.tangent.xyz * basis, v.tangent.w),
                v.color, v.uv, v.uv1};
    }

    float2 coords(Varyings v, int i) { return i == 1 ? v.uv1 : v.uv; }

    fragment float4 modelColor(Varyings v [[stage_in]], constant Camera &c [[buffer(0)]],
                               constant Surface &s [[buffer(1)]],
                               texture2d<float> baseMap [[texture(0)]], sampler baseS [[sampler(0)]],
                               texture2d<float> normalMap [[texture(1)]], sampler normalS [[sampler(1)]],
                               texture2d<float> mrMap [[texture(2)]], sampler mrS [[sampler(2)]],
                               texture2d<float> glowMap [[texture(3)]], sampler glowS [[sampler(3)]],
                               texture2d<float> aoMap [[texture(4)]], sampler aoS [[sampler(4)]],
                               depth2d<float> shadowMap [[texture(5)]]) {
        float4 base = s.color * v.color * baseMap.sample(baseS, coords(v, s.uvSets.x));
        if (base.a < s.alpha.x) discard_fragment();
        float alpha = s.alpha.y > 0 ? base.a : 1.0;
        if (alpha <= 0.002) discard_fragment();

        int mode = int(c.style.x);
        if (mode == 4) return float4(c.style.y == 0 ? float3(0.008,0.025,0.045) : float3(0.87,0.95,1.0), 1);
        if (mode == 3) {
            float t = 0.44 + 0.56 * saturate(abs(v.normal.z));
            return float4(c.style.y == 0 ? float3(0.17,0.64,0.84) * t : float3(0.025,0.16,0.22) * t, alpha);
        }
        if (mode == 1 || (mode == 0 && s.alpha.z > 0)) return float4(base.rgb, alpha);
        float3 geom = dot(v.normal,v.normal) > 1e-8 ? normalize(v.normal) : float3(0,0,1);
        float3 n = geom;
        if (s.parameters.z != 0 && dot(v.tangent.xyz,v.tangent.xyz) > 0.001) {
            float3 t = normalize(v.tangent.xyz - n * dot(n,v.tangent.xyz));
            float3 b = cross(n,t) * v.tangent.w;
            float3 m = normalMap.sample(normalS, coords(v, s.uvSets.y)).rgb * 2 - 1;
            n = normalize(float3x3(t,b,n) * float3(m.xy * s.parameters.z, m.z));
        }
        if (n.z < 0) n = -n;
        float3 mr = mrMap.sample(mrS, coords(v, s.uvSets.z)).rgb;
        float metal = saturate(s.parameters.x * mr.b);
        float rough = clamp(s.parameters.y * mr.g, 0.04, 1.0);
        float ao = mix(1.0, aoMap.sample(aoS, coords(v, int(s.emission.w))).r, s.parameters.w);
        float3 glow = s.emission.xyz * glowMap.sample(glowS, coords(v, s.uvSets.w)).rgb;
        if (mode == 2) {
            metal = 0.05; rough = 0.56;
            base.rgb = float3(0.61, 0.66, 0.74);
            glow = 0;
        }
        // A neutral portrait rig, sunset key from the opposite side, and cool backlight.
        bool warm = c.style.w == 1, edge = c.style.w == 2;
        bool illustrated = s.alpha.w > 0 && mode != 2;
        float3 key = c.key.xyz;
        float3 fill = normalize(float3(warm ? -0.88 : 0.88, 0.06, 0.62));
        float3 rim = normalize(float3(warm ? -0.94 : 0.94, 0.49, -0.48));
        float3 keyColor = warm ? float3(1.40,0.91,0.57) : edge ? float3(1.06,0.91,0.85) : float3(1.03,1.0,0.96);
        float3 fillColor = warm ? float3(0.70,0.83,1.15) : float3(0.78,0.89,1.0);
        float3 rimColor = warm ? float3(1.0,0.67,0.33) : edge ? float3(0.29,0.70,1.0) : float3(0.69,0.84,1.0);
        float facing = saturate(n.z);
        float exposed = visibility(shadowMap, v.shadow, c.key.w, abs(dot(geom,key)));
        float lit = mix(illustrated ? 0.57 : 0.36, 1.0, exposed);
        float ndl = saturate((dot(n,key) + 0.18) / 1.18);
        float fillLight = saturate(dot(n,fill) * 0.80 + 0.20);
        float3 sky = mix(float3(0.24,0.22,0.23),float3(0.42,0.48,0.57), n.y * 0.5 + 0.5);
        float3 light = sky * saturate(ao) * (edge ? 0.62 : 0.91);
        light += keyColor * ndl * lit * (edge ? 1.15 : 0.96);
        light += fillColor * fillLight * (edge ? 0.15 : 0.235);
        if (illustrated) light = mix(light, float3(1.0), edge ? 0.13 : 0.23);

        // Broader softbox reflections for rough fabric, tighter reflections on metal.
        float3 halfVector = normalize(key + float3(0,0,1));
        float width = rough * rough;
        float glint = pow(saturate(dot(n,halfVector)), 3.0 + 16.0 / (0.045 + width));
        float grazing = pow(1.0 - facing, 3.0);
        float3 f0 = mix(float3(0.04), base.rgb, metal);
        float3 reflection = f0 + (1.0 - f0) * (grazing * (1.0 - rough) * 0.35);
        float3 rgb = base.rgb * light * (1.0 - metal * 0.67);
        rgb += reflection * keyColor * lit * glint * (0.35 + 2.55 * (1.0 - rough));
        rgb += f0 * metal * (0.13 + 0.76 * smoothstep(-0.23,0.63,n.y)) * ao;
        float side = pow(saturate(dot(n,rim)), 2.0);
        float crown = pow(saturate(dot(n,normalize(float3(-0.35,0.93,-0.24)))),3.0);
        float rimLight = (side + 0.52 * crown) * (edge ? 0.67 : warm ? 0.28 : 0.16);
        rimLight += grazing * (edge ? 0.085 : 0.018);
        rgb += rimColor * rimLight * (0.66 + metal * 0.40 + base.rgb * 0.34);

        // Preserve midtones and smoothly compress bright highlights in the sRGB preview.
        float3 excess = max(rgb - 0.8, float3(0.0));
        rgb = min(rgb, float3(0.8)) + excess / (1.0 + 5.0 * excess);
        return float4(rgb + glow, alpha);
    }
    """#
}
