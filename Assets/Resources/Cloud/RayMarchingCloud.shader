Shader "Hidden/Custom/RayMarchingCloud"
{
   
    HLSLINCLUDE

#include "Packages/com.unity.postprocessing/PostProcessing/Shaders/StdLib.hlsl"

            float _step;
            float _rayStep;
            float _rayOffsetStrength;
            float _ShapeMarchCount;
            float _LightMarchCount;
            float _LargeStepMultiplier;
            float _LargeStepThreshold;
            float _PowderEffect;
            float4x4 _InverseProjectionMatrix;
            float4x4 _InverseViewMatrix;
            float _shapeTiling;
            float _detailTiling;
            sampler3D _noiseTex; 
            sampler3D _noiseDetail3D;
            sampler2D _weatherMap;
            sampler2D _maskNoise;
            sampler2D _BlueNoise;
            float4 _boundsMin;
            float4 _boundsMax;
            float _densityOffset;
            float _densityMultiplier;
            float4 _shapeNoiseWeights;
            float _detailWeights;
            float _detailNoiseWeight;

            TEXTURE2D_SAMPLER2D(_CameraDepthTexture, sampler_CameraDepthTexture);
            TEXTURE2D_SAMPLER2D(_LowDepthTexture, sampler_LowDepthTexture);
            TEXTURE2D_SAMPLER2D(_DownsampleColor, sampler_DownsampleColor);
            TEXTURE2D_SAMPLER2D(_MainTex, sampler_MainTex);

            float4 _CameraDepthTexture_TexelSize;
            float4 _BlueNoiseCoords;
            float _lightAbsorptionTowardSun;
            float _lightAbsorptionThroughCloud;
            float3 _WorldSpaceLightPos0;
            float4 _LightColor0;
            float _darknessThreshold;
            float4 _colA;
            float4 _colB;
            float _colorOffset1;
            float _colorOffset2;
            float4 _phaseParams;
            float _heightWeights;
            float4x4 _TRSMatrix;
            float4 _xy_Speed_zw_Warp;

            float _GlobalCloudMode;
            float4x4 _WorldToEcef;
            float4x4 _EcefToWorld;
            float4 _WGS84Radii;
            float4 _OuterRadii;
            float4 _InnerCloudRadii;
            float _CloudMinHeight;
            float _CloudMaxHeight;

            float4 GetWorldSpacePosition(float depth, float2 uv)
            {
                float4 view_vector = mul(_InverseProjectionMatrix, float4(2.0 * uv - 1.0, depth, 1.0));
                view_vector.xyz /= view_vector.w;
                float4 world_vector = mul(_InverseViewMatrix, float4(view_vector.xyz, 1));
                return world_vector;
            }

            float3 GetViewDirection(float2 uv)
            {
                float4 view_vector = mul(_InverseProjectionMatrix, float4(2.0 * uv - 1.0, 1.0, 1.0));
                view_vector.xyz /= view_vector.w;
                return normalize(mul(_InverseViewMatrix, float4(view_vector.xyz, 0.0)).xyz);
            }

            bool IsSkyDepth(float rawDepth)
            {
                return Linear01Depth(rawDepth) >= 0.999;
            }

            float remap(float original_value, float original_min, float original_max, float new_min, float new_max)
            {
                return new_min + (((original_value - original_min) / (original_max - original_min)) * (new_max - new_min));
            }

            float hg(float a, float g) {
                float g2 = g * g;
                return (1 - g2) / (4 * 3.1415 * pow(1 + g2 - 2 * g * (a), 1.5));
            }

            float phase(float a) {
                float blend = .5;
                float hgBlend = hg(a, _phaseParams.x) * (1 - blend) + hg(a, -_phaseParams.y) * blend;
                return _phaseParams.z + hgBlend * _phaseParams.w;
            }

            float3 worldToEcef(float3 worldPos)
            {
                return mul(_WorldToEcef, float4(worldPos, 1.0)).xyz;
            }

            float3 worldDirToEcef(float3 worldDir)
            {
                return normalize(mul(_WorldToEcef, float4(worldDir, 0.0)).xyz);
            }

            float3 ecefToWorld(float3 ecefPos)
            {
                return mul(_EcefToWorld, float4(ecefPos, 1.0)).xyz;
            }

            float geodeticHeight(float3 ecefPos, float3 radii)
            {
                float3 q = normalize(ecefPos / radii);
                float3 surfacePoint = q * radii;
                return length(ecefPos - surfacePoint);
            }

            float2 ecefToGlobalUV(float3 ecefPos)
            {
                float lon = atan2(ecefPos.y, ecefPos.x);
                float lat = asin(clamp(ecefPos.z / max(length(ecefPos), 1e-4), -1.0, 1.0));
                return float2(lon * 0.159154943 + 0.5, lat * 0.318309886 + 0.5);
            }

            float2 rayEllipsoid(float3 ro, float3 rd, float3 radii)
            {
                float3 o = ro / radii;
                float3 d = rd / radii;
                float a = dot(d, d);
                float b = 2.0 * dot(o, d);
                float c = dot(o, o) - 1.0;
                float discriminant = b * b - 4.0 * a * c;
                if (discriminant < 0.0)
                    return float2(-1.0, -1.0);

                float sqrtD = sqrt(discriminant);
                float inv2a = 0.5 / a;
                return float2((-b - sqrtD) * inv2a, (-b + sqrtD) * inv2a);
            }

            float2 rayEllipsoidShell(float3 ro, float3 rd, float3 outerRadii, float3 innerRadii)
            {
                float2 outer = rayEllipsoid(ro, rd, outerRadii);
                if (outer.y < 0.0)
                    return float2(-1.0, 0.0);

                float tEnter = max(outer.x, 0.0);
                float tExit = outer.y;

                float2 inner = rayEllipsoid(ro, rd, innerRadii);
                if (inner.x > 0.0 && inner.x < tExit)
                    tExit = inner.x;
                if (inner.y > 0.0 && inner.y > tEnter && inner.y < outer.y)
                {
                    if (inner.x > 0.0)
                        tEnter = inner.y;
                }

                return float2(tEnter, max(0.0, tExit - tEnter));
            }

            float2 intersectCloudLayerShell(float3 ro, float3 rd, float3 innerRadii, float3 outerRadii, float camHeight)
            {
                float2 inner = rayEllipsoid(ro, rd, innerRadii);
                float2 outer = rayEllipsoid(ro, rd, outerRadii);

                if (camHeight < _CloudMinHeight)
                {
                    if (inner.x < 0.0)
                    {
                        if (inner.y < 0.0 || outer.y <= inner.y)
                            return float2(-1.0, 0.0);
                        return float2(inner.y, outer.y - inner.y);
                    }

                    if (inner.x < 0.0 || inner.y < 0.0 || outer.y < 0.0)
                        return float2(-1.0, 0.0);

                    float tEnter = inner.x;
                    float tLength = min(outer.y, inner.y) - tEnter;
                    return float2(tEnter, max(0.0, tLength));
                }

                if (camHeight > _CloudMaxHeight)
                {
                    if (outer.x < 0.0 || inner.x < 0.0 || inner.x <= outer.x)
                        return float2(-1.0, 0.0);
                    return float2(outer.x, inner.x - outer.x);
                }

                if (outer.y < 0.0)
                    return float2(-1.0, 0.0);

                float enter = 0.0;
                float exit = outer.y;

                if (inner.x < 0.0)
                {
                    if (inner.y > 0.0 && inner.y < exit)
                        exit = inner.y;
                }
                else
                {
                    if (inner.x < exit)
                        exit = inner.x;
                }

                return float2(enter, max(0.0, exit - enter));
            }

            float2 rayBoxDst(float3 boundsMin, float3 boundsMax, float3 rayOrigin, float3 invRaydir) 
            {
                float3 t0 = (boundsMin - rayOrigin) * invRaydir;
                float3 t1 = (boundsMax - rayOrigin) * invRaydir;
                float3 tmin = min(t0, t1);
                float3 tmax = max(t0, t1);

                float dstA = max(max(tmin.x, tmin.y), tmin.z);
                float dstB = min(tmax.x, min(tmax.y, tmax.z));

                float dstToBox = max(0, dstA);
                float dstInsideBox = max(0, dstB - dstToBox);
                return float2(dstToBox, dstInsideBox);
            }

            float sampleDensityGlobal(float3 worldPos, bool includeDetail) 
            {
                float3 radii = _WGS84Radii.xyz;
                float3 ecefPos = worldToEcef(worldPos);
                float height = geodeticHeight(ecefPos, radii);

                if (height < _CloudMinHeight || height > _CloudMaxHeight)
                    return 0.0;

                float speedShape = _Time.y * _xy_Speed_zw_Warp.x;
                float speedDetail = _Time.y * _xy_Speed_zw_Warp.y;

                float3 uvwShape = ecefPos * _shapeTiling + float3(speedShape, speedShape * 0.2, 0.0);
                float3 uvwDetail = ecefPos * _detailTiling + float3(speedDetail, speedDetail * 0.2, 0.0);

                float2 globalUV = ecefToGlobalUV(ecefPos);
                float4 maskNoise = tex2Dlod(_maskNoise, float4(globalUV + float2(speedShape * 0.5, 0.0), 0.0, 0.0));
                float4 weatherMap = tex2Dlod(_weatherMap, float4(globalUV + float2(speedShape * 0.4, 0.0), 0.0, 0.0));

                float4 shapeNoise = tex3Dlod(_noiseTex, float4(uvwShape + (maskNoise.r * _xy_Speed_zw_Warp.z * 0.1), 0.0));

                float heightPercent = (height - _CloudMinHeight) / max(_CloudMaxHeight - _CloudMinHeight, 1.0);
                float gMin = remap(weatherMap.x, 0.0, 1.0, 0.1, 0.6);
                float gMax = remap(weatherMap.x, 0.0, 1.0, gMin, 0.9);
                float heightGradient = saturate(remap(heightPercent, 0.0, gMin, 0.0, 1.0)) * saturate(remap(heightPercent, 1.0, gMax, 0.0, 1.0));
                float heightGradient2 = saturate(remap(heightPercent, 0.0, weatherMap.r, 1.0, 0.0)) * saturate(remap(heightPercent, 0.0, gMin, 0.0, 1.0));
                heightGradient = saturate(lerp(heightGradient, heightGradient2, _heightWeights));

                float4 normalizedShapeWeights = _shapeNoiseWeights / max(dot(_shapeNoiseWeights, 1.0), 0.001);
                float shapeFBM = dot(shapeNoise, normalizedShapeWeights) * heightGradient;
                float baseShapeDensity = shapeFBM + _densityOffset * 0.01;

                if (baseShapeDensity <= 0.0)
                    return 0.0;

                if (!includeDetail)
                    return saturate(baseShapeDensity * _densityMultiplier);

                float4 detailNoise = tex3Dlod(_noiseDetail3D, float4(uvwDetail + (shapeNoise.r * _xy_Speed_zw_Warp.w * 0.1), 0.0));
                float detailFBM = pow(detailNoise.r, _detailWeights);
                float oneMinusShape = 1.0 - saturate(baseShapeDensity);
                float detailErodeWeight = oneMinusShape * oneMinusShape * oneMinusShape;
                float cloudDensity = baseShapeDensity - detailFBM * detailErodeWeight * _detailNoiseWeight;
                return saturate(cloudDensity * _densityMultiplier);
            }

            float sampleDensityLocal(float3 rayPos, bool includeDetail) 
            {
                float4 boundsCentre = (_boundsMax + _boundsMin) * 0.5;
                float3 size = _boundsMax - _boundsMin;
                float speedShape = _Time.y * _xy_Speed_zw_Warp.x;
                float speedDetail = _Time.y * _xy_Speed_zw_Warp.y;

                float3 uvwShape  = rayPos * _shapeTiling + float3(speedShape, speedShape * 0.2, 0.0);
                float3 uvwDetail = rayPos * _detailTiling + float3(speedDetail, speedDetail * 0.2, 0.0);

                float2 uv = (size.xz * 0.5 + (rayPos.xz - boundsCentre.xz)) / max(size.x, size.z);
     
                float4 maskNoise = tex2Dlod(_maskNoise, float4(uv + float2(speedShape * 0.5, 0.0), 0.0, 0.0));
                float4 weatherMap = tex2Dlod(_weatherMap, float4(uv + float2(speedShape * 0.4, 0.0), 0.0, 0.0));

                float4 shapeNoise = tex3Dlod(_noiseTex, float4(uvwShape + (maskNoise.r * _xy_Speed_zw_Warp.z * 0.1), 0.0));

                const float containerEdgeFadeDst = 10.0;
                float dstFromEdgeX = min(containerEdgeFadeDst, min(rayPos.x - _boundsMin.x, _boundsMax.x - rayPos.x));
                float dstFromEdgeZ = min(containerEdgeFadeDst, min(rayPos.z - _boundsMin.z, _boundsMax.z - rayPos.z));
                float edgeWeight = min(dstFromEdgeZ, dstFromEdgeX) / containerEdgeFadeDst;

                float gMin = remap(weatherMap.x, 0.0, 1.0, 0.1, 0.6);
                float gMax = remap(weatherMap.x, 0.0, 1.0, gMin, 0.9);
                float heightPercent = (rayPos.y - _boundsMin.y) / max(size.y, 0.001);
                float heightGradient = saturate(remap(heightPercent, 0.0, gMin, 0.0, 1.0)) * saturate(remap(heightPercent, 1.0, gMax, 0.0, 1.0));
                float heightGradient2 = saturate(remap(heightPercent, 0.0, weatherMap.r, 1.0, 0.0)) * saturate(remap(heightPercent, 0.0, gMin, 0.0, 1.0));
                heightGradient = saturate(lerp(heightGradient, heightGradient2, _heightWeights));
                heightGradient *= edgeWeight;

                float4 normalizedShapeWeights = _shapeNoiseWeights / max(dot(_shapeNoiseWeights, 1.0), 0.001);
                float shapeFBM = dot(shapeNoise, normalizedShapeWeights) * heightGradient;
                float baseShapeDensity = shapeFBM + _densityOffset * 0.01;

                if (baseShapeDensity <= 0.0)
                    return 0.0;

                if (!includeDetail)
                    return saturate(baseShapeDensity * _densityMultiplier);

                float4 detailNoise = tex3Dlod(_noiseDetail3D, float4(uvwDetail + (shapeNoise.r * _xy_Speed_zw_Warp.w * 0.1), 0.0));
                float detailFBM = pow(detailNoise.r, _detailWeights);
                float oneMinusShape = 1.0 - saturate(baseShapeDensity);
                float detailErodeWeight = oneMinusShape * oneMinusShape * oneMinusShape;
                float cloudDensity = baseShapeDensity - detailFBM * detailErodeWeight * _detailNoiseWeight;
                return saturate(cloudDensity * _densityMultiplier);
            }

            float sampleDensity(float3 worldPos, bool includeDetail)
            {
                if (_GlobalCloudMode > 0.5)
                    return sampleDensityGlobal(worldPos, includeDetail);
                return sampleDensityLocal(worldPos, includeDetail);
            }

            float3 lightmarchGlobal(float3 worldPos)
            {
                float3 ecefPos = worldToEcef(worldPos);
                float3 ecefLightDir = worldDirToEcef(_WorldSpaceLightPos0.xyz);
                float3 innerRadii = _InnerCloudRadii.xyz;
                float3 outerRadii = _OuterRadii.xyz;
                float sampleHeight = geodeticHeight(ecefPos, _WGS84Radii.xyz);

                float2 shell = intersectCloudLayerShell(ecefPos, ecefLightDir, innerRadii, outerRadii, sampleHeight);
                if (shell.y <= 0.0)
                    return float3(1.0, 1.0, 1.0);

                float stepSize = max(shell.y / max(_LightMarchCount, 4.0), 1.0);
                float totalDensity = 0.0;
                int lightSteps = (int)max(_LightMarchCount, 4.0);

                for (int i = 0; i < lightSteps; i++)
                {
                    ecefPos += ecefLightDir * stepSize;
                    totalDensity += max(0.0, sampleDensityGlobal(ecefToWorld(ecefPos), true));
                }

                float transmittance = exp(-totalDensity * _lightAbsorptionTowardSun);
                float3 cloudColor = lerp(_colA.rgb, _LightColor0.rgb, saturate(transmittance * _colorOffset1));
                cloudColor = lerp(_colB.rgb, cloudColor, saturate(pow(transmittance * _colorOffset2, 3.0)));
                return _darknessThreshold + transmittance * (1.0 - _darknessThreshold) * cloudColor;
            }

            float3 lightmarchLocal(float3 position)
            {
                float3 dirToLight = _WorldSpaceLightPos0.xyz;
                float dstInsideBox = rayBoxDst(_boundsMin, _boundsMax, position, 1.0 / dirToLight).y;
                float stepSize = max(dstInsideBox / max(_LightMarchCount, 4.0), 0.001);
                float totalDensity = 0.0;
                int lightSteps = (int)max(_LightMarchCount, 4.0);

                for (int step = 0; step < lightSteps; step++) {
                    position += dirToLight * stepSize;
                    totalDensity += max(0.0, sampleDensityLocal(position, true));
                }

                float transmittance = exp(-totalDensity * _lightAbsorptionTowardSun);
                float3 cloudColor = lerp(_colA.rgb, _LightColor0.rgb, saturate(transmittance * _colorOffset1));
                cloudColor = lerp(_colB.rgb, cloudColor, saturate(pow(transmittance * _colorOffset2, 3.0)));
                return _darknessThreshold + transmittance * (1.0 - _darknessThreshold) * cloudColor;
            }

            float3 lightmarch(float3 position)
            {
                if (_GlobalCloudMode > 0.5)
                    return lightmarchGlobal(position);
                return lightmarchLocal(position);
            }

            float4 Frag(VaryingsDefault i) : SV_Target
            {
                float depth = SAMPLE_DEPTH_TEXTURE(_LowDepthTexture, sampler_LowDepthTexture, i.texcoordStereo);
                float3 rayPos = _WorldSpaceCameraPos;
                float3 worldViewDir = GetViewDirection(i.texcoord);
                float depthEyeLinear = length(GetWorldSpacePosition(depth, i.texcoord).xyz - rayPos);

                float dstToBox;
                float dstInsideBox;
                float3 entryPoint;
                bool belowCloudLayer;

                if (_GlobalCloudMode > 0.5)
                {
                    float3 ecefRo = worldToEcef(rayPos);
                    float3 ecefRd = worldDirToEcef(worldViewDir);
                    float3 innerRadii = _InnerCloudRadii.xyz;
                    float3 outerRadii = _OuterRadii.xyz;
                    float camHeight = geodeticHeight(ecefRo, _WGS84Radii.xyz);

                    belowCloudLayer = camHeight < _CloudMaxHeight;

                    float2 shell = intersectCloudLayerShell(ecefRo, ecefRd, innerRadii, outerRadii, camHeight);
                    if (shell.y <= 0.0)
                        return float4(0.0, 0.0, 0.0, 1.0);

                    dstToBox = shell.x;
                    dstInsideBox = shell.y;
                    entryPoint = rayPos + worldViewDir * dstToBox;
                }
                else
                {
                    float2 rayToContainerInfo = rayBoxDst(_boundsMin, _boundsMax, rayPos, (1.0 / worldViewDir));
                    dstToBox = rayToContainerInfo.x;
                    dstInsideBox = rayToContainerInfo.y;
                    entryPoint = rayPos + worldViewDir * dstToBox;

                    belowCloudLayer = rayPos.y <= _boundsMax.y;
                }

                float dstLimit = min(max(depthEyeLinear - dstToBox, 0.0), dstInsideBox);

                if (belowCloudLayer && IsSkyDepth(depth))
                    dstLimit = dstInsideBox;

                if (dstLimit <= 0.0)
                    return float4(0.0, 0.0, 0.0, 1.0);

                float blueNoise = tex2D(_BlueNoise, i.texcoord * _BlueNoiseCoords.xy + _BlueNoiseCoords.zw).r;
                float cosAngle = dot(worldViewDir, _WorldSpaceLightPos0.xyz);
                float3 phaseVal = phase(cosAngle);

                float stepSize = max(dstLimit / max(_ShapeMarchCount, 32.0) * max(_rayStep, 1.0), 0.5);
                float largeStepSize = stepSize * max(_LargeStepMultiplier, 1.0);
                float dstTravelled = max(0.0, (blueNoise - 0.5) * 2.0 * stepSize * _rayOffsetStrength);

                float transmittance = 1.0;
                float3 lightEnergy = 0.0;
                float preDensity = 0.0;
                int zeroDensityCount = 0;
                bool inLargeStep = false;
                int marchCount = (int)max(_ShapeMarchCount, 32.0);
                int largeStepThreshold = (int)max(_LargeStepThreshold, 1.0);

                for (int j = 0; j < marchCount; j++)
                {
                    if (dstTravelled >= dstLimit || transmittance < 0.01)
                        break;

                    if (inLargeStep || (preDensity <= 0.0 && zeroDensityCount >= largeStepThreshold))
                    {
                        float3 testPos = entryPoint + worldViewDir * dstTravelled;
                        float testDensity = sampleDensity(testPos, false);
                        if (testDensity > 0.0)
                        {
                            dstTravelled = max(0.0, dstTravelled - stepSize);
                            inLargeStep = false;
                            zeroDensityCount = 0;
                            continue;
                        }

                        dstTravelled += largeStepSize;
                        inLargeStep = true;
                        preDensity = 0.0;
                        continue;
                    }

                    float3 samplePos = entryPoint + worldViewDir * dstTravelled;
                    float density = sampleDensity(samplePos, true);
                    if (density > 0.0)
                    {
                        zeroDensityCount = 0;
                        inLargeStep = false;

                        float3 lightTransmittance = lightmarch(samplePos);
                        float powder = 1.0 - exp(-density * stepSize * max(_PowderEffect, 0.0));
                        lightEnergy += density * stepSize * transmittance * lightTransmittance * phaseVal * max(powder, 0.01);
                        transmittance *= exp(-density * stepSize * _lightAbsorptionThroughCloud);
                    }
                    else if (preDensity <= 0.0)
                    {
                        zeroDensityCount++;
                    }

                    preDensity = density;
                    dstTravelled += stepSize;
                }

                return float4(lightEnergy, transmittance);
            }

            float DownsampleDepth(VaryingsDefault i) : SV_Target
            {
                float2 texelSize = 0.5 * _CameraDepthTexture_TexelSize.xy;
                float2 taps[4] = { float2(i.texcoord + float2(-1, -1) * texelSize),
                                     float2(i.texcoord + float2(-1, 1) * texelSize),
                                     float2(i.texcoord + float2(1, -1) * texelSize),
                                     float2(i.texcoord + float2(1, 1) * texelSize)};

                float depth1 = SAMPLE_DEPTH_TEXTURE(_CameraDepthTexture, sampler_CameraDepthTexture, taps[0]);
                float depth2 = SAMPLE_DEPTH_TEXTURE(_CameraDepthTexture, sampler_CameraDepthTexture, taps[1]);
                float depth3 = SAMPLE_DEPTH_TEXTURE(_CameraDepthTexture, sampler_CameraDepthTexture, taps[2]);
                float depth4 = SAMPLE_DEPTH_TEXTURE(_CameraDepthTexture, sampler_CameraDepthTexture, taps[3]);

                return min(depth1, min(depth2, min(depth3, depth4)));
            }

            float4 FragCombine(VaryingsDefault i) : SV_Target
            {
                float4 color = SAMPLE_TEXTURE2D(_MainTex, sampler_MainTex, i.texcoord);
                float4 cloudColor = SAMPLE_TEXTURE2D(_DownsampleColor, sampler_DownsampleColor, i.texcoord);

                color.rgb *= cloudColor.a;
                color.rgb += cloudColor.rgb;
                return color;
            }

            ENDHLSL

            SubShader
            {
                Cull Off ZWrite Off ZTest Always

                Pass
                {
                    HLSLPROGRAM
                    #pragma vertex VertDefault
                    #pragma fragment Frag
                    ENDHLSL
                }

                Pass
                {
                     Cull Off ZWrite Off ZTest Always
                     HLSLPROGRAM
                     #pragma vertex VertDefault
                     #pragma fragment DownsampleDepth
                     ENDHLSL
                }

                Pass
                {
                    HLSLPROGRAM
                    #pragma vertex VertDefault
                    #pragma fragment FragCombine
                    ENDHLSL
                }
            }
}
