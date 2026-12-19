#include <metal_stdlib>
using namespace metal;

struct VertexUniforms {
    float2 uvScale;   // AspectFill 精准裁切缩放因子，彻底消除全面屏画面拉伸变形
};

struct FilterUniforms {
    float intensity;  // 3D LUT 干湿混合强度 (0.0 ~ 1.0)
    float vignette;   // 柔和镜头暗角强度 (0.0 ~ 0.5)
    float grain;      // 动态银盐颗粒强度 (0.0 ~ 0.15)
    float time;       // 帧时间种子 (驱动微妙胶片颗粒)
};

struct VertexOut {
    float4 position [[position]];
    float2 texCoords;
    float2 screenUV;
};

// 顶点着色器：全屏四边形 + AspectFill 中心等比裁切
vertex VertexOut passThroughVertex(
    uint vertexID [[vertex_id]],
    constant VertexUniforms &uniforms [[buffer(0)]]
) {
    const float4 positions[6] = {
        float4(-1.0, -1.0, 0.0, 1.0),
        float4( 1.0, -1.0, 0.0, 1.0),
        float4(-1.0,  1.0, 0.0, 1.0),
        float4(-1.0,  1.0, 0.0, 1.0),
        float4( 1.0, -1.0, 0.0, 1.0),
        float4( 1.0,  1.0, 0.0, 1.0)
    };
    
    const float2 rawUVs[6] = {
        float2(0.0, 1.0),
        float2(1.0, 1.0),
        float2(0.0, 0.0),
        float2(0.0, 0.0),
        float2(1.0, 1.0),
        float2(1.0, 0.0)
    };
    
    VertexOut out;
    out.position = positions[vertexID];
    out.screenUV = rawUVs[vertexID];
    // 围绕画面中心缩放采样坐标，与 AVCaptureVideoPreviewLayer(.resizeAspectFill) 严格对齐
    out.texCoords = (rawUVs[vertexID] - float2(0.5, 0.5)) * uniforms.uvScale + float2(0.5, 0.5);
    return out;
}

// 轻量高频伪随机噪点 (用于细腻胶片颗粒)
static inline float filmNoise(float2 uv, float seed) {
    float2 p = uv * float2(1280.0, 1920.0) + float2(seed * 17.3, seed * 31.7);
    return fract(sin(dot(p, float2(12.9898, 78.233))) * 43758.5453) - 0.5;
}

// 片元着色器：512x512 3D LUT + 柔和镜头暗角 + 动态银盐胶片颗粒
fragment float4 lutFragmentShader(
    VertexOut in [[stage_in]],
    texture2d<float> cameraTexture [[texture(0)]],
    texture2d<float> lutTexture [[texture(1)]],
    constant FilterUniforms &params [[buffer(0)]]
) {
    constexpr sampler linearSampler(coord::normalized, filter::linear, address::clamp_to_edge);
    
    float4 rawColor = cameraTexture.sample(linearSampler, in.texCoords);
    float3 rgb = clamp(rawColor.rgb, 0.0, 1.0);
    
    // 1. 64x64x64 3D LUT 切片定位与三线性插值
    float blueSlice = rgb.b * 63.0;
    float sliceLower = floor(blueSlice);
    float sliceUpper = min(sliceLower + 1.0, 63.0);
    float blueWeight = blueSlice - sliceLower;
    
    float colLower = fmod(sliceLower, 8.0);
    float rowLower = floor(sliceLower / 8.0);
    float colUpper = fmod(sliceUpper, 8.0);
    float rowUpper = floor(sliceUpper / 8.0);
    
    float2 uvLower = float2(
        (colLower * 64.0 + 0.5 + rgb.r * 63.0) / 512.0,
        (rowLower * 64.0 + 0.5 + rgb.g * 63.0) / 512.0
    );
    float2 uvUpper = float2(
        (colUpper * 64.0 + 0.5 + rgb.r * 63.0) / 512.0,
        (rowUpper * 64.0 + 0.5 + rgb.g * 63.0) / 512.0
    );
    
    float3 colorLower = lutTexture.sample(linearSampler, uvLower).rgb;
    float3 colorUpper = lutTexture.sample(linearSampler, uvUpper).rgb;
    float3 gradedRGB = mix(colorLower, colorUpper, blueWeight);
    
    // 2. 干湿强度平滑混合
    float3 finalRGB = mix(rgb, gradedRGB, clamp(params.intensity, 0.0, 1.0));
    
    // 3. 柔和光学暗角 (随强度同步按比例施加)
    if (params.vignette > 0.001 && params.intensity > 0.01) {
        float2 centered = (in.screenUV - float2(0.5, 0.5)) * float2(1.0, 1.35);
        float distSq = dot(centered, centered);
        float vigMask = 1.0 - smoothstep(0.18, 0.85, distSq) * params.vignette * params.intensity;
        finalRGB *= clamp(vigMask, 0.45, 1.0);
    }
    
    // 4. 细腻中灰加权胶片颗粒 (不脏纯黑和纯白)
    if (params.grain > 0.001 && params.intensity > 0.01) {
        float lum = dot(finalRGB, float3(0.2126, 0.7152, 0.0722));
        float midWeight = 4.0 * lum * (1.0 - lum);
        float n = filmNoise(in.screenUV, params.time);
        finalRGB += n * params.grain * params.intensity * (0.35 + 0.65 * midWeight);
    }
    
    return float4(clamp(finalRGB, 0.0, 1.0), rawColor.a);
}

// 原画直通片元着色器 (同样享受 AspectFill 等比裁切)
fragment float4 passThroughFragmentShader(
    VertexOut in [[stage_in]],
    texture2d<float> cameraTexture [[texture(0)]]
) {
    constexpr sampler linearSampler(coord::normalized, filter::linear, address::clamp_to_edge);
    return cameraTexture.sample(linearSampler, in.texCoords);
}
