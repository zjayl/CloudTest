using System;
using CesiumForUnity;
using Unity.Mathematics;
using UnityEngine;
using UnityEngine.Rendering;
using UnityEngine.Rendering.PostProcessing;

namespace UnityEngine.Rendering.PostProcessing
{
    [Serializable]
    [PostProcess(typeof(RayMarchingCloudRenderer), PostProcessEvent.BeforeStack, "Custom/RayMarchingCloud")]
    public sealed class RayMarchingCloud : PostProcessEffectSettings
    {
        public BoolParameter useGlobalCloud = new BoolParameter { value = true };

        [Min(0f)]
        public FloatParameter cloudMinHeight = new FloatParameter { value = 1500f };

        [Min(0f)]
        public FloatParameter cloudMaxHeight = new FloatParameter { value = 12000f };

        public TextureParameter noise3D = new TextureParameter { value = null };
        public TextureParameter noiseDetail3D = new TextureParameter { value = null };

        public FloatParameter shapeTiling = new FloatParameter { value = 0.01f };
        public FloatParameter detailTiling = new FloatParameter { value = 0.1f };

        public TextureParameter weatherMap = new TextureParameter { value = null };
        public TextureParameter maskNoise = new TextureParameter { value = null };
        public TextureParameter blueNoise = new TextureParameter { value = null };

        public ColorParameter colA = new ColorParameter { value = Color.white };
        public ColorParameter colB = new ColorParameter { value = Color.white };
        public FloatParameter colorOffset1 = new FloatParameter { value = 0.59f };
        public FloatParameter colorOffset2 = new FloatParameter { value = 1.02f };
        public FloatParameter lightAbsorptionTowardSun = new FloatParameter { value = 0.1f };
        public FloatParameter lightAbsorptionThroughCloud = new FloatParameter { value = 1 };

        public Vector4Parameter phaseParams = new Vector4Parameter { value = new Vector4(0.72f, 1, 0.5f, 1.58f) };

        public FloatParameter densityOffset = new FloatParameter { value = 4.02f };
        public FloatParameter densityMultiplier = new FloatParameter { value = 2.31f };
        public FloatParameter step = new FloatParameter { value = 1.2f };
        public FloatParameter rayStep = new FloatParameter { value = 1.2f };
        public FloatParameter rayOffsetStrength = new FloatParameter { value = 1.5f };

        [Range(16, 256)]
        public IntParameter shapeMarchCount = new IntParameter { value = 96 };

        [Range(4, 16)]
        public IntParameter lightMarchCount = new IntParameter { value = 8 };

        [Range(1f, 8f)]
        public FloatParameter largeStepMultiplier = new FloatParameter { value = 2f };

        [Range(1, 16)]
        public IntParameter largeStepThreshold = new IntParameter { value = 4 };

        [Range(0f, 2f)]
        public FloatParameter powderEffect = new FloatParameter { value = 0.65f };

        [Range(0f, 1f)]
        public FloatParameter darknessThreshold = new FloatParameter { value = 0.2f };

        [Range(1, 16)]
        public IntParameter Downsample = new IntParameter { value = 4 };

        [Range(0, 1)]
        public FloatParameter heightWeights = new FloatParameter { value = 1 };

        public Vector4Parameter shapeNoiseWeights = new Vector4Parameter { value = new Vector4(-0.17f, 27.17f, -3.65f, -0.08f) };
        public FloatParameter detailWeights = new FloatParameter { value = -3.76f };
        public FloatParameter detailNoiseWeight = new FloatParameter { value = 0.12f };

        public Vector4Parameter xy_Speed_zw_Warp = new Vector4Parameter { value = new Vector4(0.05f, 1, 1, 10) };
    }
}

public sealed class RayMarchingCloudRenderer : PostProcessEffectRenderer<RayMarchingCloud>
{
    static readonly int InverseProjectionMatrixId = Shader.PropertyToID("_InverseProjectionMatrix");
    static readonly int InverseViewMatrixId = Shader.PropertyToID("_InverseViewMatrix");
    static readonly int BoundsMinId = Shader.PropertyToID("_boundsMin");
    static readonly int BoundsMaxId = Shader.PropertyToID("_boundsMax");
    static readonly int TrsMatrixId = Shader.PropertyToID("_TRSMatrix");
    static readonly int GlobalCloudModeId = Shader.PropertyToID("_GlobalCloudMode");
    static readonly int WorldToEcefId = Shader.PropertyToID("_WorldToEcef");
    static readonly int EcefToWorldId = Shader.PropertyToID("_EcefToWorld");
    static readonly int Wgs84RadiiId = Shader.PropertyToID("_WGS84Radii");
    static readonly int OuterRadiiId = Shader.PropertyToID("_OuterRadii");
    static readonly int CloudMinHeightId = Shader.PropertyToID("_CloudMinHeight");
    static readonly int CloudMaxHeightId = Shader.PropertyToID("_CloudMaxHeight");
    static readonly int InnerCloudRadiiId = Shader.PropertyToID("_InnerCloudRadii");

    GameObject findCloudBox;
    Transform cloudTransform;
    CesiumGeoreference georeference;

    public override DepthTextureMode GetCameraFlags()
    {
        return DepthTextureMode.Depth;
    }

    public override void Init()
    {
        findCloudBox = GameObject.Find("CloudBox");
        if (findCloudBox != null)
            cloudTransform = findCloudBox.transform;

        georeference = UnityEngine.Object.FindObjectOfType<CesiumGeoreference>();
    }

    static Matrix4x4 DoubleToMatrix(double4x4 m)
    {
        return new Matrix4x4(
            new Vector4((float)m.c0.x, (float)m.c0.y, (float)m.c0.z, (float)m.c0.w),
            new Vector4((float)m.c1.x, (float)m.c1.y, (float)m.c1.z, (float)m.c1.w),
            new Vector4((float)m.c2.x, (float)m.c2.y, (float)m.c2.z, (float)m.c2.w),
            new Vector4((float)m.c3.x, (float)m.c3.y, (float)m.c3.z, (float)m.c3.w));
    }

    void SetGlobalCloudUniforms(PropertySheet sheet)
    {
        if (georeference == null)
            georeference = UnityEngine.Object.FindObjectOfType<CesiumGeoreference>();

        if (georeference == null)
        {
            sheet.properties.SetFloat(GlobalCloudModeId, 0f);
            return;
        }

        georeference.Initialize();

        Matrix4x4 localToEcef = DoubleToMatrix(georeference.localToEcefMatrix);
        Matrix4x4 ecefToLocal = DoubleToMatrix(georeference.ecefToLocalMatrix);
        Matrix4x4 worldToEcef = localToEcef * georeference.transform.worldToLocalMatrix;
        Matrix4x4 ecefToWorld = georeference.transform.localToWorldMatrix * ecefToLocal;
        sheet.properties.SetMatrix(WorldToEcefId, worldToEcef);
        sheet.properties.SetMatrix(EcefToWorldId, ecefToWorld);

        double3 radii = georeference.ellipsoid.GetRadii();
        float minHeight = settings.cloudMinHeight.value;
        float maxHeight = settings.cloudMaxHeight.value;

        sheet.properties.SetVector(Wgs84RadiiId, new Vector4((float)radii.x, (float)radii.y, (float)radii.z, 0f));
        sheet.properties.SetVector(OuterRadiiId, new Vector4(
            (float)(radii.x + maxHeight),
            (float)(radii.y + maxHeight),
            (float)(radii.z + maxHeight),
            0f));
        sheet.properties.SetVector(InnerCloudRadiiId, new Vector4(
            (float)(radii.x + minHeight),
            (float)(radii.y + minHeight),
            (float)(radii.z + minHeight),
            0f));
        sheet.properties.SetFloat(CloudMinHeightId, minHeight);
        sheet.properties.SetFloat(CloudMaxHeightId, maxHeight);
        sheet.properties.SetFloat(GlobalCloudModeId, 1f);
    }

    void SetLocalCloudUniforms(PropertySheet sheet)
    {
        sheet.properties.SetFloat(GlobalCloudModeId, 0f);

        if (cloudTransform == null)
            return;

        Vector3 boundsMin = cloudTransform.position - cloudTransform.localScale / 2f;
        Vector3 boundsMax = cloudTransform.position + cloudTransform.localScale / 2f;
        sheet.properties.SetVector(BoundsMinId, boundsMin);
        sheet.properties.SetVector(BoundsMaxId, boundsMax);

        Quaternion rotation = Quaternion.Euler(cloudTransform.eulerAngles);
        Vector3 scaleMatrix = cloudTransform.localScale * 0.1f;
        scaleMatrix = new Vector3(1f / scaleMatrix.x, 1f / scaleMatrix.y, 1f / scaleMatrix.z);
        Matrix4x4 trsMatrix = Matrix4x4.TRS(cloudTransform.position, rotation, scaleMatrix);
        sheet.properties.SetMatrix(TrsMatrixId, trsMatrix);
    }

    public override void Render(PostProcessRenderContext context)
    {
        var sheet = context.propertySheets.Get(Shader.Find("Hidden/Custom/RayMarchingCloud"));

        Matrix4x4 projectionMatrix = GL.GetGPUProjectionMatrix(context.camera.projectionMatrix, false);
        sheet.properties.SetMatrix(InverseProjectionMatrixId, projectionMatrix.inverse);
        sheet.properties.SetMatrix(InverseViewMatrixId, context.camera.cameraToWorldMatrix);

        if (settings.useGlobalCloud.value)
            SetGlobalCloudUniforms(sheet);
        else
            SetLocalCloudUniforms(sheet);

        if (settings.noise3D.value != null)
            sheet.properties.SetTexture(Shader.PropertyToID("_noiseTex"), settings.noise3D.value);
        if (settings.noiseDetail3D.value != null)
            sheet.properties.SetTexture(Shader.PropertyToID("_noiseDetail3D"), settings.noiseDetail3D.value);
        if (settings.weatherMap.value != null)
            sheet.properties.SetTexture(Shader.PropertyToID("_weatherMap"), settings.weatherMap.value);
        if (settings.maskNoise.value != null)
            sheet.properties.SetTexture(Shader.PropertyToID("_maskNoise"), settings.maskNoise.value);

        if (settings.blueNoise.value != null)
        {
            Vector4 screenUv = new Vector4(
                (float)context.screenWidth / settings.blueNoise.value.width,
                (float)context.screenHeight / settings.blueNoise.value.height,
                0f,
                0f);
            sheet.properties.SetVector(Shader.PropertyToID("_BlueNoiseCoords"), screenUv);
            sheet.properties.SetTexture(Shader.PropertyToID("_BlueNoise"), settings.blueNoise.value);
        }

        sheet.properties.SetFloat(Shader.PropertyToID("_shapeTiling"), settings.shapeTiling.value);
        sheet.properties.SetFloat(Shader.PropertyToID("_detailTiling"), settings.detailTiling.value);
        sheet.properties.SetFloat(Shader.PropertyToID("_step"), settings.step.value);
        sheet.properties.SetFloat(Shader.PropertyToID("_rayStep"), settings.rayStep.value);
        sheet.properties.SetFloat(Shader.PropertyToID("_densityOffset"), settings.densityOffset.value);
        sheet.properties.SetFloat(Shader.PropertyToID("_densityMultiplier"), settings.densityMultiplier.value);
        sheet.properties.SetColor(Shader.PropertyToID("_colA"), settings.colA.value);
        sheet.properties.SetColor(Shader.PropertyToID("_colB"), settings.colB.value);
        sheet.properties.SetFloat(Shader.PropertyToID("_colorOffset1"), settings.colorOffset1.value);
        sheet.properties.SetFloat(Shader.PropertyToID("_colorOffset2"), settings.colorOffset2.value);
        sheet.properties.SetFloat(Shader.PropertyToID("_lightAbsorptionTowardSun"), settings.lightAbsorptionTowardSun.value);
        sheet.properties.SetFloat(Shader.PropertyToID("_lightAbsorptionThroughCloud"), settings.lightAbsorptionThroughCloud.value);
        sheet.properties.SetFloat(Shader.PropertyToID("_rayOffsetStrength"), settings.rayOffsetStrength.value);
        sheet.properties.SetFloat(Shader.PropertyToID("_ShapeMarchCount"), Mathf.Max(settings.shapeMarchCount.value, 32));
        sheet.properties.SetFloat(Shader.PropertyToID("_LightMarchCount"), Mathf.Max(settings.lightMarchCount.value, 4));
        sheet.properties.SetFloat(Shader.PropertyToID("_LargeStepMultiplier"), Mathf.Max(settings.largeStepMultiplier.value, 1f));
        sheet.properties.SetFloat(Shader.PropertyToID("_LargeStepThreshold"), Mathf.Max(settings.largeStepThreshold.value, 1));
        sheet.properties.SetFloat(Shader.PropertyToID("_PowderEffect"), settings.powderEffect.value);
        sheet.properties.SetFloat(Shader.PropertyToID("_darknessThreshold"), settings.darknessThreshold.value);
        sheet.properties.SetVector(Shader.PropertyToID("_phaseParams"), settings.phaseParams.value);
        sheet.properties.SetVector(Shader.PropertyToID("_xy_Speed_zw_Warp"), settings.xy_Speed_zw_Warp.value);
        sheet.properties.SetVector(Shader.PropertyToID("_shapeNoiseWeights"), settings.shapeNoiseWeights.value);
        sheet.properties.SetFloat(Shader.PropertyToID("_heightWeights"), settings.heightWeights.value);
        sheet.properties.SetFloat(Shader.PropertyToID("_detailWeights"), settings.detailWeights.value);
        sheet.properties.SetFloat(Shader.PropertyToID("_detailNoiseWeight"), settings.detailNoiseWeight.value);

        var cmd = context.command;

        var downsampleDepthId = Shader.PropertyToID("_DownsampleTemp");
        context.GetScreenSpaceTemporaryRT(cmd, downsampleDepthId, 0, context.sourceFormat, RenderTextureReadWrite.Default, FilterMode.Point, context.screenWidth / settings.Downsample.value, context.screenHeight / settings.Downsample.value);
        cmd.BlitFullscreenTriangle(context.source, downsampleDepthId, sheet, 1);
        cmd.SetGlobalTexture(Shader.PropertyToID("_LowDepthTexture"), downsampleDepthId);

        var downsampleColorId = Shader.PropertyToID("_DownsampleColor");
        context.GetScreenSpaceTemporaryRT(cmd, downsampleColorId, 0, context.sourceFormat, RenderTextureReadWrite.Default, FilterMode.Trilinear, context.screenWidth / settings.Downsample.value, context.screenHeight / settings.Downsample.value);
        cmd.BlitFullscreenTriangle(context.source, downsampleColorId, sheet, 0);
        cmd.SetGlobalTexture(Shader.PropertyToID("_DownsampleColor"), downsampleColorId);

        context.command.BlitFullscreenTriangle(context.source, context.destination, sheet, 2);

        cmd.ReleaseTemporaryRT(downsampleColorId);
        cmd.ReleaseTemporaryRT(downsampleDepthId);
    }
}
