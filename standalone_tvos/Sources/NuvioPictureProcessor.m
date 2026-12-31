#import "NuvioPictureProcessor.h"
#import <CoreVideo/CoreVideo.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <os/lock.h>
#import <stdatomic.h>
#import <math.h>

// No software decoder, second media reader or changes to the audio clock.
// Only one renderer submission can be enhanced at a time. Every failure
// returns NULL, causing the caller to submit the original sample instead.
static os_unfair_lock processingLock = OS_UNFAIR_LOCK_INIT;
static os_unfair_lock stateLock = OS_UNFAIR_LOCK_INIT;
static atomic_int mode;
static atomic_uint generation;
static atomic_int status;
static atomic_uint_fast64_t count;
static atomic_int width, height, elapsedTenths;
enum { Waiting, Active, Unsupported, ResourceFailure, BudgetExceeded, Protected };
static unsigned activeGeneration;
static int slowFrames;
static BOOL disabled;
static id<MTLDevice> device;
static id<MTLCommandQueue> queue;
static id<MTLComputePipelineState> luma, chroma, rgb;
static CVMetalTextureCacheRef cache;
static CVPixelBufferPoolRef pool;
static size_t poolW, poolH;
static OSType poolFormat;

void NuvioPictureSetMode(int32_t value) {
    value = MAX(0, MIN(3, value));
    os_unfair_lock_lock(&stateLock);
    if (atomic_load(&mode) != value) {
        atomic_store(&mode, value);
        atomic_fetch_add(&generation, 1);
        atomic_store(&status, Waiting);
        atomic_store(&count, 0);
    }
    os_unfair_lock_unlock(&stateLock);
}
void NuvioPictureReset(void) { NuvioPictureSetMode(0); }

NSString *NuvioPictureStatus(void) {
    if (!atomic_load(&mode)) return @"Off · original picture";
    switch (atomic_load(&status)) {
        case Active: return [NSString stringWithFormat:@"GPU active · %d×%d · %.1f ms · %llu frames",
           atomic_load(&width), atomic_load(&height), atomic_load(&elapsedTenths)/10.0,
           (unsigned long long)atomic_load(&count)];
        case Unsupported: return @"Original · unsupported decoded frame format";
        case Protected: return @"Original · HDR / Dolby Vision / unknown transfer protected";
        case ResourceFailure: return @"Original · GPU unavailable or buffers busy";
        case BudgetExceeded: return @"Original · GPU time limit reached (select Off to retry)";
        default: return @"Waiting for decoded SDR frames…";
    }
}

// Never touch tagged HDR or Dolby Vision, even if upstream metadata was stale.
// Refuse 10-bit frames without explicit SDR transfer characteristics.
static BOOL safeTransfer(id value) {
    if (![value isKindOfClass:[NSString class]]) return NO;
    NSString *s = [value lowercaseString];
    return [s containsString:@"709"] || [s containsString:@"601"] ||
        [s containsString:@"170m"] || [s containsString:@"240m"] ||
        [s containsString:@"srgb"] || [s containsString:@"smpte_c"] ||
        [s containsString:@"1886"] || [s containsString:@"usegamma"];
}
static BOOL dangerousMetadata(NSDictionary *dict) {
    for (id key in dict) {
        NSString *s = [[key description] lowercaseString];
        if ([s containsString:@"dolby"] || [s containsString:@"dovi"] ||
            [s containsString:@"dvvc"] || [s containsString:@"dvcc"] ||
            [s containsString:@"dvwc"] || [s containsString:@"dynamicmetadata"] ||
            [s containsString:@"hdr10"] || [s containsString:@"masteringdisplay"] ||
            [s containsString:@"contentlightlevel"]) return YES;
        id value = dict[key];
        if ([value isKindOfClass:[NSDictionary class]] && dangerousMetadata(value)) return YES;
    }
    return NO;
}
static BOOL canProcess(CVPixelBufferRef input, CMFormatDescriptionRef format, BOOL ten) {
    NSDictionary *extensions = (__bridge NSDictionary *)CMFormatDescriptionGetExtensions(format);
    NSDictionary *a = (__bridge NSDictionary *)CVBufferGetAttachments(input, kCVAttachmentMode_ShouldPropagate);
    NSDictionary *b = (__bridge NSDictionary *)CVBufferGetAttachments(input, kCVAttachmentMode_ShouldNotPropagate);
    if (dangerousMetadata(extensions) || dangerousMetadata(a) || dangerousMetadata(b)) return NO;
    id transfer = (__bridge id)CVBufferGetAttachment(input, kCVImageBufferTransferFunctionKey, NULL);
    id formatTransfer = (__bridge id)CMFormatDescriptionGetExtension(format, kCMFormatDescriptionExtension_TransferFunction);
    if (transfer && !safeTransfer(transfer)) return NO;
    if (formatTransfer && !safeTransfer(formatTransfer)) return NO;
    return !ten || transfer || formatTransfer;
}
static BOOL initializeGPU(void) {
    if (luma && chroma && rgb && cache && queue) return YES;
    device = MTLCreateSystemDefaultDevice();
    if (!device) return NO;
    queue = [device newCommandQueue];
    id<MTLLibrary> lib = [device newDefaultLibrary];
    if (!lib || !queue) return NO;
    id<MTLFunction> f = [lib newFunctionWithName:@"nuvio_luma"];
    id<MTLFunction> c = [lib newFunctionWithName:@"nuvio_chroma"];
    id<MTLFunction> r = [lib newFunctionWithName:@"nuvio_rgb"];
    if (!f || !c || !r) return NO;
    luma = [device newComputePipelineStateWithFunction:f error:nil];
    chroma = [device newComputePipelineStateWithFunction:c error:nil];
    rgb = [device newComputePipelineStateWithFunction:r error:nil];
    if (!cache && CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, device, NULL, &cache) != kCVReturnSuccess) return NO;
    return luma && chroma && rgb && cache;
}
static CVPixelBufferRef newOutput(size_t w, size_t h, OSType fmt) {
    if (!pool || w != poolW || h != poolH || fmt != poolFormat) {
        if (pool) { CVPixelBufferPoolRelease(pool); pool = NULL; }
        CVMetalTextureCacheFlush(cache, 0);
        NSDictionary *attrs = @{
            (__bridge NSString *)kCVPixelBufferWidthKey: @(w),
            (__bridge NSString *)kCVPixelBufferHeightKey: @(h),
            (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(fmt),
            (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey: @YES,
            (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{}
        };
        if (CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)attrs, &pool) != kCVReturnSuccess) return NULL;
        poolW = w; poolH = h; poolFormat = fmt;
    }
    CVPixelBufferRef out = NULL;
    NSDictionary *limit = @{(__bridge NSString *)kCVPixelBufferPoolAllocationThresholdKey: @10};
    CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(kCFAllocatorDefault, pool, (__bridge CFDictionaryRef)limit, &out);
    return out;
}
static CVMetalTextureRef texture(CVPixelBufferRef buffer, size_t plane, MTLPixelFormat fmt, BOOL destination) {
    size_t w = CVPixelBufferIsPlanar(buffer) ? CVPixelBufferGetWidthOfPlane(buffer, plane) : CVPixelBufferGetWidth(buffer);
    size_t h = CVPixelBufferIsPlanar(buffer) ? CVPixelBufferGetHeightOfPlane(buffer, plane) : CVPixelBufferGetHeight(buffer);
    CVMetalTextureRef tex = NULL;
    NSDictionary *attrs = @{(__bridge NSString *)kCVMetalTextureUsage:
         @(destination ? MTLTextureUsageShaderWrite : MTLTextureUsageShaderRead)};
    if (CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, buffer,
            (__bridge CFDictionaryRef)attrs, fmt, w, h, plane, &tex) != kCVReturnSuccess) return NULL;
    return tex;
}
typedef struct { uint32_t mode, ten, full, reserved; } Params;
static void encode(id<MTLComputeCommandEncoder> encoder, id<MTLComputePipelineState> pipeline,
                   CVMetalTextureRef src, CVMetalTextureRef dst, Params p) {
    id<MTLTexture> output = CVMetalTextureGetTexture(dst);
    [encoder setComputePipelineState:pipeline];
    [encoder setTexture:CVMetalTextureGetTexture(src) atIndex:0];
    [encoder setTexture:output atIndex:1];
    [encoder setBytes:&p length:sizeof(p) atIndex:0];
    NSUInteger x = pipeline.threadExecutionWidth;
    NSUInteger y = MAX(1, MIN(8, pipeline.maxTotalThreadsPerThreadgroup/x));
    [encoder dispatchThreads:MTLSizeMake(output.width, output.height, 1)
              threadsPerThreadgroup:MTLSizeMake(x,y,1)];
}
static void copySampleAttachments(CMSampleBufferRef source, CMSampleBufferRef output) {
    for (int m = 0; m <= 1; m++) {
        CMAttachmentMode attachmentMode = (CMAttachmentMode)m;
        CFDictionaryRef attachments = CMCopyDictionaryOfAttachments(kCFAllocatorDefault, source, attachmentMode);
        if (attachments) { CMSetAttachments(output, attachments, attachmentMode); CFRelease(attachments); }
    }
    CFArrayRef src = CMSampleBufferGetSampleAttachmentsArray(source, false);
    CFArrayRef dst = CMSampleBufferGetSampleAttachmentsArray(output, true);
    if (src && dst && CFArrayGetCount(src) && CFArrayGetCount(dst)) {
        NSDictionary *from = (__bridge NSDictionary *)CFArrayGetValueAtIndex(src, 0);
        NSMutableDictionary *to = (__bridge NSMutableDictionary *)CFArrayGetValueAtIndex(dst, 0);
        [to addEntriesFromDictionary:from];
    }
}
static CMSampleBufferRef process(CMSampleBufferRef sample, int selected, unsigned gen) {
    CVPixelBufferRef input = CMSampleBufferGetImageBuffer(sample);
    CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sample);
    if (!input || !format || CMSampleBufferGetNumSamples(sample) != 1) { atomic_store(&status, Unsupported); return NULL; }
    OSType fmt = CVPixelBufferGetPixelFormatType(input);
    BOOL ten = fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange;
    BOOL planar = ten || fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
    BOOL full = fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange || !planar;
    if ((!planar && fmt != kCVPixelFormatType_32BGRA) || (planar && CVPixelBufferGetPlaneCount(input) != 2)) {
        atomic_store(&status, Unsupported); return NULL;
    }
    if (!canProcess(input, format, ten)) { atomic_store(&status, Protected); return NULL; }
    size_t w = CVPixelBufferGetWidth(input), h = CVPixelBufferGetHeight(input), outW = w, outH = h;
    if (w < 16 || h < 16 || w > 4096 || h > 2160 || (planar && (w%2 || h%2))) { atomic_store(&status, Unsupported); return NULL; }
    CMSampleTimingInfo timing;
    if (CMSampleBufferGetSampleTimingInfo(sample, 0, &timing) != noErr) return NULL;
    double dt = CMTIME_IS_NUMERIC(timing.duration) ? CMTimeGetSeconds(timing.duration) : 0;
    CGRect aperture = CMVideoFormatDescriptionGetCleanAperture(format, false);
    BOOL fullAperture = fabs(aperture.size.width - w) < 0.5 && fabs(aperture.size.height - h) < 0.5;
    if (selected == 3 && w <= 1920 && h <= 1080 && fullAperture) {
        BOOL highRate = dt > 0 && dt < 1.0/31.0;
        double scale = MIN(2.0, MIN((highRate || !planar ? 2560.0 : 3840.0)/w,
                                    (highRate || !planar ? 1440.0 : 2160.0)/h));
        outW = (size_t)floor(w * scale / 2) * 2; outH = (size_t)floor(h * scale / 2) * 2;
    }
    if (!initializeGPU()) { disabled = YES; atomic_store(&status, ResourceFailure); return NULL; }
    CVPixelBufferRef out = newOutput(outW, outH, fmt);
    if (!out) { disabled = YES; atomic_store(&status, ResourceFailure); return NULL; }
    CVMetalTextureRef src0 = NULL, dst0 = NULL, src1 = NULL, dst1 = NULL;
    CMSampleBufferRef rendered = NULL;
    CMVideoFormatDescriptionRef newFormat = NULL;
    id<MTLCommandBuffer> command = nil;
    id<MTLComputeCommandEncoder> encoder = nil;
    Params p = {(uint32_t)selected, ten, full, 0};
    double start = CACurrentMediaTime(), ms = 0;
    MTLPixelFormat primary = planar ? (ten ? MTLPixelFormatR16Unorm : MTLPixelFormatR8Unorm) : MTLPixelFormatBGRA8Unorm;
    src0 = texture(input, 0, primary, NO); dst0 = texture(out, 0, primary, YES);
    if (planar) {
        MTLPixelFormat secondary = ten ? MTLPixelFormatRG16Unorm : MTLPixelFormatRG8Unorm;
        src1 = texture(input, 1, secondary, NO); dst1 = texture(out, 1, secondary, YES);
    }
    if (!src0 || !dst0 || (planar && (!src1 || !dst1))) goto failed;
    command = [queue commandBuffer];
    encoder = [command computeCommandEncoder];
    if (!encoder) goto failed;
    encode(encoder, planar ? luma : rgb, src0, dst0, p);
    if (planar) encode(encoder, chroma, src1, dst1, p);
    [encoder endEncoding];
    [command commit];
    [command waitUntilCompleted];
    if (command.status != MTLCommandBufferStatusCompleted) goto failed;
    ms = (CACurrentMediaTime()-start)*1000;
    // A sustained expensive GPU path is worse than the original picture.
    // Do not reinitialize MPV or the audio renderer; stop this effect instead.
    if (ms > MIN(13.0, dt > 0 ? dt * 420 : 13.0)) slowFrames++;
    else slowFrames = 0;
    if (ms > 65 || slowFrames >= 4) {
        disabled = YES; atomic_store(&status, BudgetExceeded); goto done;
    }
    if (gen != atomic_load(&generation)) goto done;
    CVBufferRemoveAllAttachments(out);
    CVBufferPropagateAttachments(input, out);
    CFDictionaryRef localAttachments = CVBufferGetAttachments(input, kCVAttachmentMode_ShouldNotPropagate);
    if (localAttachments) CVBufferSetAttachments(out, localAttachments, kCVAttachmentMode_ShouldNotPropagate);
    // Sometimes the source carries these only on the format description,
    // rather than the pixel buffer. Preserve color and pixel aspect ratio.
    const CFStringRef keys[] = { kCVImageBufferColorPrimariesKey,
        kCVImageBufferTransferFunctionKey, kCVImageBufferYCbCrMatrixKey,
        kCVImageBufferPixelAspectRatioKey, kCVImageBufferGammaLevelKey };
    for (size_t i = 0; i < sizeof(keys)/sizeof(keys[0]); i++) {
        if (!CVBufferGetAttachment(out, keys[i], NULL)) {
            CFTypeRef v = CMFormatDescriptionGetExtension(format, keys[i]);
            if (v) CVBufferSetAttachment(out, keys[i], v, kCVAttachmentMode_ShouldPropagate);
        }
    }
    if (outW != w || outH != h) {
        CVBufferRemoveAttachment(out, kCVImageBufferCleanApertureKey);
        CVBufferRemoveAttachment(out, kCVImageBufferDisplayDimensionsKey);
    }
    if (outW == w && outH == h && CMVideoFormatDescriptionMatchesImageBuffer(format, out)) {
        newFormat = (CMVideoFormatDescriptionRef)CFRetain(format);
    } else if (CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, out, &newFormat) != noErr) goto failed;
    if (CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault, out, newFormat, &timing, &rendered) != noErr) goto failed;
    copySampleAttachments(sample, rendered);
    if (gen != atomic_load(&generation)) { CFRelease(rendered); rendered = NULL; goto done; }
    atomic_store(&width, (int)outW); atomic_store(&height, (int)outH);
    atomic_store(&elapsedTenths, (int)(ms*10));
    atomic_fetch_add(&count, 1);
    atomic_store(&status, Active);
    goto done;
failed:
    disabled = YES;
    atomic_store(&status, ResourceFailure);
    if (rendered) { CFRelease(rendered); rendered = NULL; }
done:
    if (newFormat) CFRelease(newFormat);
    if (src0) CFRelease(src0); if (dst0) CFRelease(dst0);
    if (src1) CFRelease(src1); if (dst1) CFRelease(dst1);
    CVPixelBufferRelease(out);
    return rendered;
}
CMSampleBufferRef NuvioPictureCopyProcessedSample(CMSampleBufferRef sample) {
    if (!sample || !atomic_load(&mode) || !os_unfair_lock_trylock(&processingLock)) return NULL;
    unsigned gen = atomic_load(&generation);
    int selected = atomic_load(&mode);
    if (gen != activeGeneration) { activeGeneration = gen; slowFrames = 0; disabled = NO; }
    CMSampleBufferRef result = NULL;
    @autoreleasepool {
        if (selected && !disabled) result = process(sample, selected, gen);
    }
    os_unfair_lock_unlock(&processingLock);
    return result;
}
