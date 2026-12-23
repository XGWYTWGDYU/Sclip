#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

/// A single wave that runs outward from `origin` while `progress` goes from 0 to 1. A pixel starts to swing when the
/// front reaches it, and the swing dies away exponentially. Crests are slightly brighter, troughs slightly darker.
[[ stitchable ]] half4 lensRipple(float2 position, SwiftUI::Layer layer, float2 origin, float progress,
                                  float amplitude, float frequency, float decay) {
    // The front would cover this many points in the full duration.
    constexpr float speed = 2400.0;

    float2 offset = position - origin;
    float distance = length(offset);
    float age = progress - distance / speed;
    if (progress <= 0.0 || progress >= 1.0 || age <= 0.0) { return layer.sample(position); }

    float swing = sin(frequency * age) * exp(-decay * age);
    float2 direction = distance > 0.001 ? offset / distance : float2(0.0);
    half4 color = layer.sample(position + direction * amplitude * swing);
    color.rgb = clamp(color.rgb + half(0.18 * swing) * color.a, half3(0.0), half3(color.a));
    return color;
}

struct LensLight {
    float3 color;
    float2 center;  // fraction of the screen
    float2 drift;   // fraction of the screen
    float2 speed;
    float2 phase;
};

constant LensLight lensLights[4] = {
    { float3(0.259, 0.522, 0.957), float2(0.28, 0.30), float2(0.21, 0.19), float2(0.42, 0.31), float2(0.0, 1.7) },
    { float3(0.918, 0.263, 0.208), float2(0.74, 0.26), float2(0.18, 0.17), float2(0.33, 0.47), float2(2.1, 0.4) },
    { float3(0.984, 0.737, 0.020), float2(0.30, 0.74), float2(0.19, 0.18), float2(0.51, 0.37), float2(4.2, 2.6) },
    { float3(0.204, 0.659, 0.325), float2(0.72, 0.72), float2(0.20, 0.16), float2(0.29, 0.53), float2(1.0, 3.9) }
};

/// Four colored lights that drift over the screen. `tracking` (0...1) gathers them into small lights circling `tip`.
/// The result is premultiplied and meant to be added to what is below.
[[ stitchable ]] half4 lensShimmer(float2 position, half4 color, float2 size, float time, float tracking,
                                   float2 tip, float saturation, float opacity) {
    if (size.x < 1.0 || size.y < 1.0) { return half4(0.0); }

    // Measured in units of the short side, so the lights are round on every display.
    float unit = min(size.x, size.y);
    float2 point = position / unit;
    float gather = saturate(tracking);
    float t = time * 1.7;
    float radius = mix(0.15, 0.06, gather);

    float3 sum = float3(0.0);
    float weight = 0.0;
    float3 average = float3(0.0);
    for (int i = 0; i < 4; i++) {
        LensLight light = lensLights[i];
        float n = float(i);
        float2 path = light.center + light.drift * float2(sin(t * light.speed.x + light.phase.x),
                                                          cos(t * light.speed.y + light.phase.y));
        float2 wobble = float2(sin(t * 1.9 + n * 2.1) + 0.5 * sin(t * 3.1 + n),
                               cos(t * 2.3 + n * 1.3) + 0.5 * cos(t * 2.9 + n * 0.7));
        float2 free = (path + 0.028 * wobble) * size / unit;

        float angle = t * 2.6 + n * M_PI_2_F;
        float2 gathered = tip / unit + 0.045 * float2(sin(angle), cos(angle));

        float2 delta = point - mix(free, gathered, gather);
        float strength = exp(-0.5 * dot(delta, delta) / (radius * radius));
        sum += strength * light.color;
        weight += strength;
        average += 0.25 * light.color;
    }

    // Weighted mean of the colors; far from every light it falls back to their plain average.
    float3 tint = (sum + 1e-4 * average) / (weight + 1e-4);
    float gray = dot(tint, float3(0.2126, 0.7152, 0.0722));
    tint = saturate(mix(float3(gray), tint, saturate(saturation) * mix(1.35, 1.0, gather)));

    // While drifting, a base level keeps the whole screen lit.
    float base = mix(0.32, 0.0, gather);
    float coverage = base + (1.0 - base) * (1.0 - exp(-mix(2.2, 1.2, gather) * weight));
    float alpha = saturate(coverage * max(opacity, 0.0)) * float(color.a);
    return half4(half3(tint * alpha), half(alpha));
}
