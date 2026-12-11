//
//  FSRUpscaler.m
//  Moonlight
//
//  Client-side AMD FidelityFX Super Resolution 1.0 (EASU + RCAS) upscaler.
//
//  The two shader passes are a port of ffx_fsr1.h (FsrEasuF / FsrRcasF,
//  32-bit float path) to Metal Shading Language.
//
//  FidelityFX Super Resolution 1.0
//  Copyright (c) 2021 Advanced Micro Devices, Inc. All rights reserved.
//  Permission is hereby granted, free of charge, to any person obtaining a copy
//  of this software and associated documentation files (the "Software"), to deal
//  in the Software without restriction, including without limitation the rights
//  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//  copies of the Software, and to permit persons to whom the Software is
//  furnished to do so, subject to the following conditions:
//  The above copyright notice and this permission notice shall be included in
//  all copies or substantial portions of the Software.
//  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
//  THE SOFTWARE.
//

#import "FSRUpscaler.h"

@import Metal;
@import VideoToolbox;
@import CoreVideo;

static NSString* const kFSRShaderSource =
    @"#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "\n"
    "struct VOut { float4 position [[position]]; };\n"
    "\n"
    "vertex VOut fsr_vertex(uint vid [[vertex_id]]) {\n"
    "    // One triangle that covers the whole render target\n"
    "    float2 p = float2(float((vid << 1) & 2), float(vid & 2));\n"
    "    VOut o;\n"
    "    o.position = float4(p * 2.0 - 1.0, 0.0, 1.0);\n"
    "    return o;\n"
    "}\n"
    "\n"
    "struct EasuParams {\n"
    "    float2 scale;   // input size / output size\n"
    "    int2   inMax;   // input size - 1\n"
    "};\n"
    "\n"
    "static inline float3 tapC(texture2d<float, access::read> t, int2 p, int2 mx) {\n"
    "    return t.read(uint2(clamp(p, int2(0), mx))).rgb;\n"
    "}\n"
    "\n"
    "// Approximate luma used by FSR (2 * luma, roughly)\n"
    "static inline float lumaF(float3 c) {\n"
    "    return c.b * 0.5 + (c.r * 0.5 + c.g);\n"
    "}\n"
    "\n"
    "static inline void easuSet(thread float2& dir, thread float& len, float2 pp,\n"
    "                           bool biS, bool biT, bool biU, bool biV,\n"
    "                           float lA, float lB, float lC, float lD, float lE) {\n"
    "    // Bilinear weight of this 2x2 quadrant\n"
    "    float w = 0.0;\n"
    "    if (biS) w = (1.0 - pp.x) * (1.0 - pp.y);\n"
    "    if (biT) w = pp.x * (1.0 - pp.y);\n"
    "    if (biU) w = (1.0 - pp.x) * pp.y;\n"
    "    if (biV) w = pp.x * pp.y;\n"
    "\n"
    "    // Horizontal\n"
    "    float dc = lD - lC;\n"
    "    float cb = lC - lB;\n"
    "    float lenX = 1.0 / max(max(abs(dc), abs(cb)), 1.0 / 65536.0);\n"
    "    float dirX = lD - lB;\n"
    "    dir.x += dirX * w;\n"
    "    lenX = saturate(abs(dirX) * lenX);\n"
    "    lenX *= lenX;\n"
    "    len += lenX * w;\n"
    "\n"
    "    // Vertical\n"
    "    float ec = lE - lC;\n"
    "    float ca = lC - lA;\n"
    "    float lenY = 1.0 / max(max(abs(ec), abs(ca)), 1.0 / 65536.0);\n"
    "    float dirY = lE - lA;\n"
    "    dir.y += dirY * w;\n"
    "    lenY = saturate(abs(dirY) * lenY);\n"
    "    lenY *= lenY;\n"
    "    len += lenY * w;\n"
    "}\n"
    "\n"
    "static inline void easuTap(thread float3& aC, thread float& aW,\n"
    "                           float2 off, float2 dir, float2 len2,\n"
    "                           float lob, float clp, float3 c) {\n"
    "    // Rotate offset by direction, then anisotropic scale\n"
    "    float2 v;\n"
    "    v.x = (off.x * ( dir.x)) + (off.y * dir.y);\n"
    "    v.y = (off.x * (-dir.y)) + (off.y * dir.x);\n"
    "    v *= len2;\n"
    "    float d2 = v.x * v.x + v.y * v.y;\n"
    "    d2 = min(d2, clp);\n"
    "    // Approximation of lanczos2 without sin() or rcp() or sqrt()\n"
    "    float wB = (2.0 / 5.0) * d2 - 1.0;\n"
    "    float wA = lob * d2 - 1.0;\n"
    "    wB *= wB;\n"
    "    wA *= wA;\n"
    "    wB = (25.0 / 16.0) * wB - (25.0 / 16.0 - 1.0);\n"
    "    float w = wB * wA;\n"
    "    aC += c * w;\n"
    "    aW += w;\n"
    "}\n"
    "\n"
    "fragment float4 fsr_easu(VOut in [[stage_in]],\n"
    "                         texture2d<float, access::read> src [[texture(0)]],\n"
    "                         constant EasuParams& P [[buffer(0)]]) {\n"
    "    float2 ip = floor(in.position.xy);\n"
    "\n"
    "    // Position in input texel space (texel centers at integers)\n"
    "    float2 pp = ip * P.scale + (0.5 * P.scale - 0.5);\n"
    "    float2 fp = floor(pp);\n"
    "    pp -= fp;\n"
    "    int2 f0 = int2(fp);\n"
    "    int2 mx = P.inMax;\n"
    "\n"
    "    //    b c\n"
    "    //  e f g h\n"
    "    //  i j k l\n"
    "    //    n o\n"
    "    float3 b = tapC(src, f0 + int2( 0, -1), mx);\n"
    "    float3 c = tapC(src, f0 + int2( 1, -1), mx);\n"
    "    float3 e = tapC(src, f0 + int2(-1,  0), mx);\n"
    "    float3 f = tapC(src, f0 + int2( 0,  0), mx);\n"
    "    float3 g = tapC(src, f0 + int2( 1,  0), mx);\n"
    "    float3 h = tapC(src, f0 + int2( 2,  0), mx);\n"
    "    float3 i = tapC(src, f0 + int2(-1,  1), mx);\n"
    "    float3 j = tapC(src, f0 + int2( 0,  1), mx);\n"
    "    float3 k = tapC(src, f0 + int2( 1,  1), mx);\n"
    "    float3 l = tapC(src, f0 + int2( 2,  1), mx);\n"
    "    float3 n = tapC(src, f0 + int2( 0,  2), mx);\n"
    "    float3 o = tapC(src, f0 + int2( 1,  2), mx);\n"
    "\n"
    "    float bL = lumaF(b), cL = lumaF(c), eL = lumaF(e), fL = lumaF(f);\n"
    "    float gL = lumaF(g), hL = lumaF(h), iL = lumaF(i), jL = lumaF(j);\n"
    "    float kL = lumaF(k), lL = lumaF(l), nL = lumaF(n), oL = lumaF(o);\n"
    "\n"
    "    // Direction and length\n"
    "    float2 dir = float2(0.0);\n"
    "    float len = 0.0;\n"
    "    easuSet(dir, len, pp, true,  false, false, false, bL, eL, fL, gL, jL);\n"
    "    easuSet(dir, len, pp, false, true,  false, false, cL, fL, gL, hL, kL);\n"
    "    easuSet(dir, len, pp, false, false, true,  false, fL, iL, jL, kL, nL);\n"
    "    easuSet(dir, len, pp, false, false, false, true,  gL, jL, kL, lL, oL);\n"
    "\n"
    "    // Normalize direction, handle the no-direction case\n"
    "    float2 dir2 = dir * dir;\n"
    "    float dirR = dir2.x + dir2.y;\n"
    "    bool zro = dirR < (1.0 / 32768.0);\n"
    "    dirR = zro ? 1.0 : rsqrt(dirR);\n"
    "    dir.x = zro ? 1.0 : dir.x;\n"
    "    dir *= dirR;\n"
    "\n"
    "    // Transform from {0 to 2} to {0 to 1} range, and shape with square\n"
    "    len = len * 0.5;\n"
    "    len *= len;\n"
    "\n"
    "    // Stretch kernel {1.0 vert|horz, to sqrt(2.0) on diagonal}\n"
    "    float stretch = (dir.x * dir.x + dir.y * dir.y) / max(abs(dir.x), abs(dir.y));\n"
    "    float2 len2 = float2(1.0 + (stretch - 1.0) * len, 1.0 - 0.5 * len);\n"
    "    float lob = 0.5 + ((1.0 / 4.0 - 0.04) - 0.5) * len;\n"
    "    float clp = 1.0 / lob;\n"
    "\n"
    "    // Accumulation, with deringing against the nearest 2x2\n"
    "    float3 min4 = min(min(f, g), min(j, k));\n"
    "    float3 max4 = max(max(f, g), max(j, k));\n"
    "    float3 aC = float3(0.0);\n"
    "    float aW = 0.0;\n"
    "    easuTap(aC, aW, float2( 0.0, -1.0) - pp, dir, len2, lob, clp, b);\n"
    "    easuTap(aC, aW, float2( 1.0, -1.0) - pp, dir, len2, lob, clp, c);\n"
    "    easuTap(aC, aW, float2(-1.0,  1.0) - pp, dir, len2, lob, clp, i);\n"
    "    easuTap(aC, aW, float2( 0.0,  1.0) - pp, dir, len2, lob, clp, j);\n"
    "    easuTap(aC, aW, float2( 0.0,  0.0) - pp, dir, len2, lob, clp, f);\n"
    "    easuTap(aC, aW, float2(-1.0,  0.0) - pp, dir, len2, lob, clp, e);\n"
    "    easuTap(aC, aW, float2( 1.0,  1.0) - pp, dir, len2, lob, clp, k);\n"
    "    easuTap(aC, aW, float2( 2.0,  1.0) - pp, dir, len2, lob, clp, l);\n"
    "    easuTap(aC, aW, float2( 2.0,  0.0) - pp, dir, len2, lob, clp, h);\n"
    "    easuTap(aC, aW, float2( 1.0,  0.0) - pp, dir, len2, lob, clp, g);\n"
    "    easuTap(aC, aW, float2( 1.0,  2.0) - pp, dir, len2, lob, clp, o);\n"
    "    easuTap(aC, aW, float2( 0.0,  2.0) - pp, dir, len2, lob, clp, n);\n"
    "\n"
    "    float3 pix = min(max4, max(min4, aC / aW));\n"
    "    return float4(pix, 1.0);\n"
    "}\n"
    "\n"
    "struct RcasParams {\n"
    "    float sharpness; // exp2(-stops), 1.0 = strongest\n"
    "    int2  inMax;\n"
    "};\n"
    "\n"
    "#define FSR_RCAS_LIMIT (0.25 - (1.0 / 16.0))\n"
    "\n"
    "fragment float4 fsr_rcas(VOut in [[stage_in]],\n"
    "                         texture2d<float, access::read> src [[texture(0)]],\n"
    "                         constant RcasParams& P [[buffer(0)]]) {\n"
    "    int2 sp = int2(floor(in.position.xy));\n"
    "    int2 mx = P.inMax;\n"
    "\n"
    "    //    b\n"
    "    //  d e f\n"
    "    //    h\n"
    "    float3 b = tapC(src, sp + int2( 0, -1), mx);\n"
    "    float3 d = tapC(src, sp + int2(-1,  0), mx);\n"
    "    float3 e = tapC(src, sp, mx);\n"
    "    float3 f = tapC(src, sp + int2( 1,  0), mx);\n"
    "    float3 h = tapC(src, sp + int2( 0,  1), mx);\n"
    "\n"
    "    float bL = lumaF(b), dL = lumaF(d), eL = lumaF(e), fL = lumaF(f), hL = lumaF(h);\n"
    "\n"
    "    // Noise detection (helps with video compression noise)\n"
    "    float nz = 0.25 * bL + 0.25 * dL + 0.25 * fL + 0.25 * hL - eL;\n"
    "    float lmax = max(max(max(bL, dL), max(eL, fL)), hL);\n"
    "    float lmin = min(min(min(bL, dL), min(eL, fL)), hL);\n"
    "    nz = saturate(abs(nz) / max(lmax - lmin, 1.0 / 65536.0));\n"
    "    nz = -0.5 * nz + 1.0;\n"
    "\n"
    "    // Min and max of ring\n"
    "    float3 mn4 = min(min(b, d), min(f, h));\n"
    "    float3 mx4 = max(max(b, d), max(f, h));\n"
    "\n"
    "    // Limiters, these need to be high precision RCPs\n"
    "    float3 hitMin = min(mn4, e) / max(4.0 * mx4, float3(1.0 / 65536.0));\n"
    "    float3 hitMax = (1.0 - max(mx4, e)) / min(4.0 * mn4 - 4.0, float3(-1.0 / 65536.0));\n"
    "    float3 lobeRGB = max(-hitMin, hitMax);\n"
    "    float lobe = max(-FSR_RCAS_LIMIT, min(max(max(lobeRGB.r, lobeRGB.g), lobeRGB.b), 0.0)) * P.sharpness;\n"
    "    lobe *= nz;\n"
    "\n"
    "    // Resolve, which needs the medium precision rcp approximation to avoid visible tonality changes\n"
    "    float rcpL = 1.0 / (4.0 * lobe + 1.0);\n"
    "    float3 pix = (lobe * b + lobe * d + lobe * h + lobe * f + e) * rcpL;\n"
    "    return float4(saturate(pix), 1.0);\n"
    "}\n"
    "\n";

typedef struct {
    float scale[2];
    int32_t inMax[2];
} EasuParamsC;

typedef struct {
    float sharpness;
    int32_t pad;     // match MSL alignment of int2 (8 bytes)
    int32_t inMax[2];
} RcasParamsC;

@implementation FSRUpscaler {
    id<MTLDevice> _device;
    id<MTLCommandQueue> _queue;
    id<MTLRenderPipelineState> _easuPipeline;
    id<MTLRenderPipelineState> _rcasPipeline;
    CVMetalTextureCacheRef _textureCache;
    id<MTLTexture> _intermediate;

    VTDecompressionSessionRef _session;
    CGSize _drawableSize;
    float _sharpness;

    // Newest decoded frame, drawn once per display refresh
    CVPixelBufferRef _latestFrame;
    CFTimeInterval _latestFrameDecodeStart;
    CFTimeInterval _decodeStart;
    OSStatus _decodeError;
    int _framesInFlight;

    // Stats for the performance overlay
    size_t _inWidth, _inHeight;
    double _gpuTimeTotal;
    int _gpuTimeFrames;
    double _gpuTimeAvgMs;
    double _latencyTotal;
    int _latencyFrames;
    double _latencyAvgMs;
}

+ (BOOL)isEnabled
{
    // Settings app toggle; enabled unless the user turned it off
    id value = [[NSUserDefaults standardUserDefaults] objectForKey:@"fsrEnabled"];
    return value == nil || [value boolValue];
}

- (nullable instancetype)init
{
    self = [super init];
    if (self == nil) {
        return nil;
    }

    _device = MTLCreateSystemDefaultDevice();
    if (_device == nil) {
        return nil;
    }
    _queue = [_device newCommandQueue];

    NSError* error = nil;
    MTLCompileOptions* options = [[MTLCompileOptions alloc] init];
    id<MTLLibrary> library = [_device newLibraryWithSource:kFSRShaderSource options:options error:&error];
    if (library == nil) {
        Log(LOG_E, @"FSR: shader compile failed: %@", error);
        return nil;
    }

    MTLRenderPipelineDescriptor* desc = [[MTLRenderPipelineDescriptor alloc] init];
    desc.vertexFunction = [library newFunctionWithName:@"fsr_vertex"];

    desc.fragmentFunction = [library newFunctionWithName:@"fsr_easu"];
    desc.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
    _easuPipeline = [_device newRenderPipelineStateWithDescriptor:desc error:&error];
    if (_easuPipeline == nil) {
        Log(LOG_E, @"FSR: EASU pipeline failed: %@", error);
        return nil;
    }

    desc.fragmentFunction = [library newFunctionWithName:@"fsr_rcas"];
    desc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    _rcasPipeline = [_device newRenderPipelineStateWithDescriptor:desc error:&error];
    if (_rcasPipeline == nil) {
        Log(LOG_E, @"FSR: RCAS pipeline failed: %@", error);
        return nil;
    }

    if (CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, _device, NULL, &_textureCache) != kCVReturnSuccess) {
        Log(LOG_E, @"FSR: CVMetalTextureCacheCreate failed");
        return nil;
    }

    // RCAS sharpness in "stops" (0 = strongest). Default 0.5, milder than AMD's 0.2,
    // because sharpening compressed video also sharpens its blocking and ringing.
    id stops = [[NSUserDefaults standardUserDefaults] objectForKey:@"fsrSharpness"];
    _sharpness = exp2f(-(stops != nil ? MAX([stops floatValue], 0.0f) : 0.5f));

    _layer = [CAMetalLayer layer];
    _layer.device = _device;
    _layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    _layer.framebufferOnly = YES;
    _layer.opaque = YES;
    _layer.backgroundColor = [UIColor blackColor].CGColor;
    _layer.hidden = YES;
    _layer.allowsNextDrawableTimeout = YES;
    if (@available(iOS 16.0, tvOS 16.0, *)) {
        // Tag as sRGB so iOS colour-matches it to the P3 panel like the stock video layer
        CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        _layer.colorspace = srgb;
        CGColorSpaceRelease(srgb);
    }

    Log(LOG_I, @"FSR: upscaler initialized (sharpness %.2f)", _sharpness);
    return self;
}

- (void)dealloc
{
    [self invalidate];
    if (_latestFrame != NULL) {
        CVPixelBufferRelease(_latestFrame);
        _latestFrame = NULL;
    }
    if (_textureCache != NULL) {
        CFRelease(_textureCache);
        _textureCache = NULL;
    }
}

- (void)updateDrawableSizeForBounds:(CGRect)bounds scale:(CGFloat)scale
{
    @synchronized (self) {
        _layer.contentsScale = scale;
        _drawableSize = CGSizeMake(round(bounds.size.width * scale), round(bounds.size.height * scale));
        _layer.drawableSize = _drawableSize;
        _intermediate = nil;
    }
}

static void FSRDecompressionCallback(void* decompressionOutputRefCon,
                                     void* sourceFrameRefCon,
                                     OSStatus status,
                                     VTDecodeInfoFlags infoFlags,
                                     CVImageBufferRef imageBuffer,
                                     CMTime presentationTimeStamp,
                                     CMTime presentationDuration)
{
    FSRUpscaler* me = (__bridge FSRUpscaler*)decompressionOutputRefCon;

    if (status != noErr) {
        [me setDecodeError:status];
        return;
    }
    if (imageBuffer == NULL) {
        // The decoder dropped this frame on purpose; not an error
        return;
    }

    [me storeLatestFrame:imageBuffer];
}

- (void)setDecodeError:(OSStatus)status
{
    @synchronized (self) {
        _decodeError = status;
    }
}

- (void)storeLatestFrame:(CVPixelBufferRef)pixelBuffer
{
    @synchronized (self) {
        CVPixelBufferRetain(pixelBuffer);
        if (_latestFrame != NULL) {
            CVPixelBufferRelease(_latestFrame);
        }
        _latestFrame = pixelBuffer;
        _latestFrameDecodeStart = _decodeStart;
    }
}

- (void)renderLatestFrame
{
    CVPixelBufferRef frame;
    CFTimeInterval decodeStart;
    @synchronized (self) {
        frame = _latestFrame;
        decodeStart = _latestFrameDecodeStart;
        _latestFrame = NULL;
    }
    if (frame != NULL) {
        BOOL presented = [self renderPixelBuffer:frame decodeStart:decodeStart];
        CVPixelBufferRelease(frame);

        // Show the layer only once it has a real frame, so the first IDR isn't a black flash
        if (presented && _layer.hidden) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            _layer.hidden = NO;
            [CATransaction commit];
        }
    }
}

- (NSString*)statsText
{
    @synchronized (self) {
        return [NSString stringWithFormat:@"Upscaler: FSR 1.0 %zux%zu -> %.0fx%.0f (GPU %.2f ms, decode to screen %.1f ms)",
                _inWidth, _inHeight, _drawableSize.width, _drawableSize.height, _gpuTimeAvgMs, _latencyAvgMs];
    }
}

- (BOOL)prepareForFormatDescription:(CMVideoFormatDescriptionRef)formatDesc
{
    CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(formatDesc);

    CGSize drawableSize;
    @synchronized (self) {
        drawableSize = _drawableSize;
    }

    // FSR only helps when it really upscales; below ~1.2x it mostly sharpens compression noise.
    if (dims.width <= 0 || dims.height <= 0 ||
        (drawableSize.width < dims.width * 1.2 && drawableSize.height < dims.height * 1.2)) {
        Log(LOG_I, @"FSR: stream %dx%d vs screen %.0fx%.0f, not upscaling",
            dims.width, dims.height, drawableSize.width, drawableSize.height);
        [self invalidate];
        return NO;
    }

    // Give the GPU a break when the phone is running hot
    if ([NSProcessInfo processInfo].thermalState >= NSProcessInfoThermalStateSerious) {
        Log(LOG_W, @"FSR: device is hot, not upscaling");
        [self invalidate];
        return NO;
    }

    if (_session != NULL && VTDecompressionSessionCanAcceptFormatDescription(_session, formatDesc)) {
        return YES;
    }

    [self invalidate];

    NSDictionary* pixelAttrs = @{
        (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA),
        (id)kCVPixelBufferMetalCompatibilityKey : @YES,
        (id)kCVPixelBufferIOSurfacePropertiesKey : @{},
    };

    VTDecompressionOutputCallbackRecord callback;
    callback.decompressionOutputCallback = FSRDecompressionCallback;
    callback.decompressionOutputRefCon = (__bridge void*)self;

    OSStatus status = VTDecompressionSessionCreate(kCFAllocatorDefault, formatDesc, NULL,
                                                   (__bridge CFDictionaryRef)pixelAttrs,
                                                   &callback, &_session);
    if (status != noErr) {
        Log(LOG_E, @"FSR: VTDecompressionSessionCreate failed: %d", (int)status);
        _session = NULL;
        return NO;
    }

    VTSessionSetProperty(_session, kVTDecompressionPropertyKey_RealTime, kCFBooleanTrue);

    Log(LOG_I, @"FSR: upscaling %dx%d -> %.0fx%.0f", dims.width, dims.height, drawableSize.width, drawableSize.height);
    return YES;
}

- (OSStatus)decodeAndRenderSampleBuffer:(CMSampleBufferRef)sampleBuffer
{
    if (_session == NULL) {
        return kVTInvalidSessionErr;
    }

    // Synchronous decode: the callback stores the frame before this returns.
    // The caller draws the newest one once per display refresh.
    @synchronized (self) {
        _decodeError = noErr;
        _decodeStart = CACurrentMediaTime();
    }
    VTDecodeInfoFlags infoFlags = 0;
    OSStatus status = VTDecompressionSessionDecodeFrame(_session, sampleBuffer, 0, NULL, &infoFlags);
    if (status != noErr) {
        Log(LOG_E, @"FSR: decode failed: %d", (int)status);
        if (status == kVTInvalidSessionErr) {
            // Happens after the app is backgrounded. A new session is made on the next IDR frame.
            [self invalidate];
        }
        return status;
    }
    @synchronized (self) {
        return _decodeError;
    }
}

- (BOOL)renderPixelBuffer:(CVPixelBufferRef)pixelBuffer decodeStart:(CFTimeInterval)decodeStart
{
    @synchronized (self) {
        // Never let nextDrawable block the main thread: drop this frame if the GPU is behind
        if (_framesInFlight >= 2) {
            return NO;
        }

        size_t inW = CVPixelBufferGetWidth(pixelBuffer);
        size_t inH = CVPixelBufferGetHeight(pixelBuffer);
        NSUInteger outW = (NSUInteger)_drawableSize.width;
        NSUInteger outH = (NSUInteger)_drawableSize.height;
        if (inW == 0 || inH == 0 || outW == 0 || outH == 0) {
            return NO;
        }

        _inWidth = inW;
        _inHeight = inH;

        CVMetalTextureCacheFlush(_textureCache, 0);
        CVMetalTextureRef cvTexture = NULL;
        if (CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, _textureCache, pixelBuffer, NULL,
                                                      MTLPixelFormatBGRA8Unorm, inW, inH, 0,
                                                      &cvTexture) != kCVReturnSuccess || cvTexture == NULL) {
            Log(LOG_E, @"FSR: CVMetalTextureCacheCreateTextureFromImage failed");
            return NO;
        }
        id<MTLTexture> inTexture = CVMetalTextureGetTexture(cvTexture);

        if (_intermediate == nil || _intermediate.width != outW || _intermediate.height != outH) {
            MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                                          width:outW
                                                                                         height:outH
                                                                                      mipmapped:NO];
            td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            td.storageMode = MTLStorageModePrivate;
            _intermediate = [_device newTextureWithDescriptor:td];
        }

        id<CAMetalDrawable> drawable = [_layer nextDrawable];
        if (drawable == nil) {
            CFRelease(cvTexture);
            return NO;
        }

        id<MTLCommandBuffer> cmd = [_queue commandBuffer];

        // Pass 1: EASU (edge adaptive upscale) into the intermediate texture
        {
            MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = _intermediate;
            rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;

            EasuParamsC params;
            params.scale[0] = (float)inW / (float)outW;
            params.scale[1] = (float)inH / (float)outH;
            params.inMax[0] = (int32_t)inW - 1;
            params.inMax[1] = (int32_t)inH - 1;

            id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
            [enc setRenderPipelineState:_easuPipeline];
            [enc setFragmentTexture:inTexture atIndex:0];
            [enc setFragmentBytes:&params length:sizeof(params) atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
        }

        // Pass 2: RCAS (sharpening) into the screen
        {
            MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = drawable.texture;
            rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;

            RcasParamsC params;
            params.sharpness = _sharpness;
            params.pad = 0;
            params.inMax[0] = (int32_t)outW - 1;
            params.inMax[1] = (int32_t)outH - 1;

            id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
            [enc setRenderPipelineState:_rcasPipeline];
            [enc setFragmentTexture:_intermediate atIndex:0];
            [enc setFragmentBytes:&params length:sizeof(params) atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
        }

        __weak FSRUpscaler* weakSelf = self;
        [drawable addPresentedHandler:^(id<MTLDrawable> presentedDrawable) {
            if (presentedDrawable.presentedTime > 0) {
                [weakSelf recordLatency:presentedDrawable.presentedTime - decodeStart];
            }
        }];
        [cmd presentDrawable:drawable];

        // Keep the decoded frame alive until the GPU is done with it
        _framesInFlight++;
        [cmd addCompletedHandler:^(id<MTLCommandBuffer> buffer) {
            CFRelease(cvTexture);
            [weakSelf recordGPUTime:buffer.GPUEndTime - buffer.GPUStartTime];
        }];
        [cmd commit];
        return YES;
    }
}

- (void)recordLatency:(double)seconds
{
    @synchronized (self) {
        _latencyTotal += seconds;
        if (++_latencyFrames >= 60) {
            _latencyAvgMs = _latencyTotal / _latencyFrames * 1000.0;
            _latencyTotal = 0;
            _latencyFrames = 0;
        }
    }
}

- (void)recordGPUTime:(double)seconds
{
    @synchronized (self) {
        _framesInFlight--;
        _gpuTimeTotal += seconds;
        if (++_gpuTimeFrames >= 60) {
            _gpuTimeAvgMs = _gpuTimeTotal / _gpuTimeFrames * 1000.0;
            _gpuTimeTotal = 0;
            _gpuTimeFrames = 0;
        }
    }
}

- (void)invalidate
{
    if (_session != NULL) {
        VTDecompressionSessionWaitForAsynchronousFrames(_session);
        VTDecompressionSessionInvalidate(_session);
        CFRelease(_session);
        _session = NULL;
    }
    if (_textureCache != NULL) {
        CVMetalTextureCacheFlush(_textureCache, 0);
    }
}

@end
