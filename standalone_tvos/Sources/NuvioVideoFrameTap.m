#import "NuvioVideoFrameTap.h"
#import <CoreImage/CoreImage.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <QuartzCore/QuartzCore.h>
#import <VideoToolbox/VideoToolbox.h>
#import <objc/runtime.h>
#import <os/lock.h>
#import <stdatomic.h>

// Two known enqueue routes exist: modern AVSampleBufferVideoRenderer and the
// legacy AVSampleBufferDisplayLayer. MPVKit normally uses the modern one, but
// tvOS may replace its renderer when the HDMI/DV display is reconfigured.
// Capture at most one ALREADY-DECODED buffer per two-second slot.
// No additional demuxer, video decoder, remote request or playback seek.

static os_unfair_lock sCallbackLock = OS_UNFAIR_LOCK_INIT;
static NuvioFrameTapHandler sCallback;
static Class sRendererHookClass;
static Class sLayerHookClass;
static IMP sOriginalRendererEnqueue;
static IMP sOriginalLayerEnqueue;

static atomic_uintptr_t sTargetRenderer;
static atomic_uintptr_t sTargetLayer;
static atomic_int_fast64_t sMediaSecond;
static atomic_int_fast64_t sAnchorNs;
static atomic_int_fast64_t sLastSlot;
static atomic_int_fast64_t sLastCapturedPresentationNs;
static atomic_bool sIsPaused;
static atomic_uint_fast64_t sGeneration;
static atomic_uint_fast64_t sEnqueueCount;
static atomic_uint_fast64_t sMatchedCount;
static atomic_uint_fast64_t sMissingPixelCount;
static atomic_uint_fast64_t sImageCount;
static atomic_uint_fast64_t sCallbackCount;
static atomic_uint_fast64_t sConvertFailures;
// One coherent snapshot: OSType (upper 32 bits), width and height (16 each).
// No reads of pixel data, allocations, or additional color transformations.
static atomic_uint_fast64_t sLastSubmittedFrame;
static atomic_bool sInFlight;
static dispatch_queue_t sConvertQueue;

// Use the monotonic host clock to advance frame-index timestamps when the
// tvOS main runloop or mpv's time-pos observer is temporarily delayed.
// mpv's AVFoundation VO presents video on the HOST timebase in this app,
// so the elapsed host time advances in step with normally played frames.
// No second decoder or separate video request is involved.
static int64_t nuvio_host_ns(void)
{
    return (int64_t)(CACurrentMediaTime() * 1000000000.0);
}

static void nuvio_process_sample(id receiver, CMSampleBufferRef sample, bool viaLayer)
{
    atomic_fetch_add_explicit(&sEnqueueCount, 1, memory_order_relaxed);

    uintptr_t address = (uintptr_t)(__bridge void *)receiver;
    uintptr_t target = viaLayer
        ? atomic_load_explicit(&sTargetLayer, memory_order_acquire)
        : atomic_load_explicit(&sTargetRenderer, memory_order_acquire);
    if (!target || address != target)
        return;

    atomic_fetch_add_explicit(&sMatchedCount, 1, memory_order_relaxed);
    if (!sample)
        return;

    // MPV's AVFoundation VO emits a *host-clock* PTS on each video sample.
    // That advances continuously on the native video-output thread even
    // when the Swift playback timer, pause observer, or seek UI is stale.
    // Sample exactly once every two seconds of *video being enqueued*.
    // The presence of video frames itself is the playback signal.
    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sample);
    double ptsSeconds = CMTIME_IS_NUMERIC(pts) ? CMTimeGetSeconds(pts) : NAN;
    int64_t sampleNs = isfinite(ptsSeconds) && ptsSeconds > 0
        && ptsSeconds < (double)INT64_MAX / 1e9
        ? (int64_t)(ptsSeconds * 1000000000.0)
        : nuvio_host_ns();

    int64_t lastPresentation = atomic_load_explicit(
        &sLastCapturedPresentationNs, memory_order_relaxed);
    if (lastPresentation > 0 && sampleNs >= lastPresentation &&
        sampleNs - lastPresentation < 2000000000LL)
        return;

    bool available = false;
    if (!atomic_compare_exchange_strong_explicit(&sInFlight, &available, true,
               memory_order_acq_rel, memory_order_relaxed))
        return;

    // Use mpv's actual time-pos whenever provided; otherwise continue from
    // the native presentation timestamp. A player that starts from 0 should
    // still accumulate frames even if *no* Swift observer fires.
    int64_t second = atomic_load_explicit(&sMediaSecond,
                                           memory_order_relaxed);
    int64_t anchor = atomic_load_explicit(&sAnchorNs,
                                          memory_order_relaxed);
    if (second < 0) {
        second = 0;
        anchor = sampleNs;
        atomic_store_explicit(&sAnchorNs, anchor, memory_order_relaxed);
        atomic_store_explicit(&sMediaSecond, second, memory_order_relaxed);
    } else if (anchor <= 0) {
        anchor = sampleNs;
        atomic_store_explicit(&sAnchorNs, anchor, memory_order_relaxed);
    }
    int64_t elapsed = (sampleNs - anchor) / 1000000000LL;
    if (elapsed > 0 && elapsed < 86400)
        second += elapsed;
    int64_t slot = (MAX(0, second) / 2) * 2;
    if (atomic_load_explicit(&sLastSlot, memory_order_relaxed) == slot) {
        atomic_store_explicit(&sInFlight, false, memory_order_release);
        return;
    }

    CVImageBufferRef imageBuffer = CMSampleBufferGetImageBuffer(sample);
    if (!imageBuffer) {
        atomic_fetch_add_explicit(&sMissingPixelCount, 1, memory_order_relaxed);
        atomic_store(&sInFlight, false);
        return;
    }
    CVPixelBufferRef retained = (CVPixelBufferRef)imageBuffer;
    CVPixelBufferRetain(retained);
    uint64_t generation = atomic_load(&sGeneration);
    atomic_store(&sLastSlot, slot);
    atomic_store(&sLastCapturedPresentationNs, sampleNs);

    dispatch_async(sConvertQueue, ^{
        @autoreleasepool {
            if (generation != atomic_load(&sGeneration)) {
                CVPixelBufferRelease(retained);
                atomic_store(&sInFlight, false);
                return;
            }
            static CIContext *ci;
            static dispatch_once_t contextOnce;
            dispatch_once(&contextOnce, ^{
                ci = [CIContext contextWithOptions:@{
                    kCIContextUseSoftwareRenderer: @NO
                }];
            });
            CGImageRef cg = NULL;
            CIImage *input = [CIImage imageWithCVPixelBuffer:retained];
            if (input && !CGRectIsEmpty(input.extent)) {
                CGFloat longer = MAX(input.extent.size.width,
                                     input.extent.size.height);
                CGFloat scale = MIN(1.0, 720.0 / MAX(1.0, longer));
                CIImage *small = [input imageByApplyingTransform:
                    CGAffineTransformMakeScale(scale, scale)];
                // The AVSampleBuffer renderer can expose native PQ/HLG
                // buffers. Explicitly tone map the *thumbnail copy* to SDR;
                // the real video buffer above is never changed.
                CFTypeRef transfer = CVBufferGetAttachment(retained,
                    kCVImageBufferTransferFunctionKey, NULL);
                BOOL hdrTransfer = transfer &&
                    (CFEqual(transfer, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ) ||
                     CFEqual(transfer, kCVImageBufferTransferFunction_ITU_R_2100_HLG));
                if (hdrTransfer) {
                    CIFilter *tone = [CIFilter filterWithName:@"CIToneMapHeadroom"];
                    if (tone && [tone.inputKeys containsObject:@"inputTargetHeadroom"]) {
                        [tone setValue:small forKey:kCIInputImageKey];
                        [tone setValue:@(8.0f) forKey:@"inputSourceHeadroom"];
                        [tone setValue:@(1.0f) forKey:@"inputTargetHeadroom"];
                        if (tone.outputImage) small = tone.outputImage;
                    }
                }
                // A concrete SDR destination also converts the image's
                // tagged color primaries rather than treating PQ as DeviceRGB.
                CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
                cg = [ci createCGImage:small fromRect:small.extent
                                  format:kCIFormatRGBA8 colorSpace:srgb];
                CGColorSpaceRelease(srgb);
            }
            if (!cg) {
                // Native VideoToolbox image conversion can succeed where
                // Core Image refuses a 10-bit or unusual hardware surface.
                VTCreateCGImageFromCVPixelBuffer(retained, NULL, &cg);
            }
            CVPixelBufferRelease(retained);
            UIImage *result = cg ? [UIImage imageWithCGImage:cg] : nil;
            if (cg) CGImageRelease(cg);
            atomic_store(&sInFlight, false);

            if (!result) {
                atomic_fetch_add_explicit(&sConvertFailures, 1,
                                          memory_order_relaxed);
                return;
            }
            if (generation != atomic_load(&sGeneration))
                return;
            atomic_fetch_add_explicit(&sImageCount, 1, memory_order_relaxed);
            os_unfair_lock_lock(&sCallbackLock);
            NuvioFrameTapHandler callback = [sCallback copy];
            os_unfair_lock_unlock(&sCallbackLock);
            if (callback && generation == atomic_load(&sGeneration)) {
                // Persist the already-decoded thumbnail directly from this
                // independent serial conversion queue. Dispatching to the
                // UIKit main queue created holes whenever the player controls
                // or tvOS focus animations briefly occupied that queue.
                // The callback only calls SeekFrameService's thread-safe
                // cachePlaybackFrame; it must NEVER touch UIKit views here.
                atomic_fetch_add_explicit(&sCallbackCount, 1,
                                          memory_order_relaxed);
                callback(result, slot);
            }
        }
    });
}

// A layer may forward to its renderer on the same thread. Process only
// the outermost matching enqueue, and always observe the original sample
// for the existing thumbnail cache.
static _Thread_local unsigned sPictureEnqueueDepth;
static CMSampleBufferRef nuvio_enhanced_sample(id receiver, CMSampleBufferRef sample, BOOL viaLayer) {
    uintptr_t target = viaLayer ? atomic_load(&sTargetLayer) : atomic_load(&sTargetRenderer);
    if (sPictureEnqueueDepth || !target || target != (uintptr_t)(__bridge void *)receiver) return NULL;
    return NuvioPictureCopyProcessedSample(sample);
}
static void nuvio_record_submitted(id receiver, CMSampleBufferRef sample, BOOL viaLayer) {
    uintptr_t target = viaLayer ? atomic_load(&sTargetLayer) : atomic_load(&sTargetRenderer);
    if (!sample || !target || target != (uintptr_t)(__bridge void *)receiver) return;
    CVPixelBufferRef frame = CMSampleBufferGetImageBuffer(sample);
    if (!frame) {
        atomic_store(&sLastSubmittedFrame, 0);
        return;
    }
    size_t w = CVPixelBufferGetWidth(frame);
    size_t h = CVPixelBufferGetHeight(frame);
    if (!w || !h || w > UINT16_MAX || h > UINT16_MAX) return;
    uint64_t packed = ((uint64_t)CVPixelBufferGetPixelFormatType(frame) << 32) |
        ((uint64_t)w << 16) | (uint64_t)h;
    atomic_store_explicit(&sLastSubmittedFrame, packed, memory_order_release);
}

NSDictionary<NSString *, NSString *> *NuvioFrameTapVideoInfo(void) {
    uint64_t packed = atomic_load_explicit(&sLastSubmittedFrame, memory_order_acquire);
    if (!packed) return @{};
    uint32_t fourcc = (uint32_t)(packed >> 32);
    char str[] = {(char)(fourcc >> 24), (char)(fourcc >> 16),
                  (char)(fourcc >> 8), (char)fourcc, 0};
    NSString *format = nil;
    if ((unsigned char)str[0] >= 32 && (unsigned char)str[0] <= 126 &&
        (unsigned char)str[1] >= 32 && (unsigned char)str[1] <= 126 &&
        (unsigned char)str[2] >= 32 && (unsigned char)str[2] <= 126 &&
        (unsigned char)str[3] >= 32 && (unsigned char)str[3] <= 126) {
        format = [NSString stringWithUTF8String:str];
    }
    if (!format) format = [NSString stringWithFormat:@"0x%08x", fourcc];
    return @{
        @"width": [NSString stringWithFormat:@"%llu", (unsigned long long)((packed >> 16) & 0xffff)],
        @"height": [NSString stringWithFormat:@"%llu", (unsigned long long)(packed & 0xffff)],
        @"format": format
    };
}

static void nuvio_renderer_enqueue(id receiver, SEL selector, CMSampleBufferRef sample)
{
    CMSampleBufferRef processed = nuvio_enhanced_sample(receiver, sample, NO);
    nuvio_record_submitted(receiver, processed ?: sample, NO);
    sPictureEnqueueDepth++;
    ((void (*)(id, SEL, CMSampleBufferRef))sOriginalRendererEnqueue)(
        receiver, selector, processed ?: sample);
    sPictureEnqueueDepth--;
    if (processed) CFRelease(processed);
    nuvio_process_sample(receiver, sample, false);
}

static void nuvio_layer_enqueue(id receiver, SEL selector, CMSampleBufferRef sample)
{
    CMSampleBufferRef processed = nuvio_enhanced_sample(receiver, sample, YES);
    nuvio_record_submitted(receiver, processed ?: sample, YES);
    sPictureEnqueueDepth++;
    ((void (*)(id, SEL, CMSampleBufferRef))sOriginalLayerEnqueue)(
        receiver, selector, processed ?: sample);
    sPictureEnqueueDepth--;
    if (processed) CFRelease(processed);
    nuvio_process_sample(receiver, sample, true);
}

static bool nuvio_install_hook(Class cls, IMP replacement,
                               Class *installedClass, IMP *original)
{
    if (!cls)
        return false;
    if (*installedClass)
        return cls == *installedClass;

    SEL selector = @selector(enqueueSampleBuffer:);
    Method method = class_getInstanceMethod(cls, selector);
    if (!method)
        return false;

    IMP existing = method_getImplementation(method);
    const char *encoding = method_getTypeEncoding(method);
    if (!existing || !encoding || existing == replacement)
        return false;

    *original = existing;
    // class_replaceMethod installs on this concrete class, including when
    // enqueueSampleBuffer: is inherited from an Apple AVFoundation superclass.
    class_replaceMethod(cls, selector, replacement, encoding);
    *installedClass = cls;
    return true;
}

BOOL NuvioFrameTapStart(AVSampleBufferDisplayLayer *layer,
                        AVSampleBufferVideoRenderer *renderer,
                        NuvioFrameTapHandler callback)
{
    if (!layer || !callback)
        return NO;
    static dispatch_once_t queueOnce;
    dispatch_once(&queueOnce, ^{
        sConvertQueue = dispatch_queue_create("com.cb541.nuvio.frame-tap",
                                              DISPATCH_QUEUE_SERIAL);
    });

    // Hook the app's MpvVideoLayer (a subclass of AVSampleBufferDisplayLayer)
    // as well as Apple's video renderer. One can be unused without affecting
    // playback; both report independent enqueue counters.
    BOOL layerOK = nuvio_install_hook(object_getClass(layer),
        (IMP)nuvio_layer_enqueue, &sLayerHookClass, &sOriginalLayerEnqueue);
    BOOL rendererOK = renderer && nuvio_install_hook(object_getClass(renderer),
        (IMP)nuvio_renderer_enqueue, &sRendererHookClass,
        &sOriginalRendererEnqueue);
    if (!layerOK && !rendererOK)
        return NO;

    NuvioFrameTapStop();
    os_unfair_lock_lock(&sCallbackLock);
    sCallback = [callback copy];
    os_unfair_lock_unlock(&sCallbackLock);
    atomic_store(&sEnqueueCount, 0);
    atomic_store(&sMatchedCount, 0);
    atomic_store(&sMissingPixelCount, 0);
    atomic_store(&sImageCount, 0);
    atomic_store(&sCallbackCount, 0);
    atomic_store(&sConvertFailures, 0);
    atomic_store(&sIsPaused, true);
    atomic_store(&sMediaSecond, -1);
    atomic_store(&sAnchorNs, 0);
    atomic_store(&sLastSlot, -1);
    atomic_store(&sLastCapturedPresentationNs, 0);
    NuvioFrameTapRefreshTargets(layer, renderer);
    NSLog(@"[NuvioCache] Frame tap: layer=%d renderer=%d",
          layerOK, rendererOK);
    return YES;
}

void NuvioFrameTapRefreshTargets(AVSampleBufferDisplayLayer *layer,
                                 AVSampleBufferVideoRenderer *renderer)
{
    // Apple's video renderer can change after flush, reconfiguration or
    // HDMI display-mode matching. Keep the actual receiver pointer current.
    if (layer && (!sLayerHookClass ||
                  object_getClass(layer) == sLayerHookClass))
        atomic_store_explicit(&sTargetLayer,
            (uintptr_t)(__bridge void *)layer, memory_order_release);
    if (renderer && (!sRendererHookClass ||
                     object_getClass(renderer) == sRendererHookClass))
        atomic_store_explicit(&sTargetRenderer,
            (uintptr_t)(__bridge void *)renderer, memory_order_release);
}

void NuvioFrameTapSetPlaybackSecond(int64_t second)
{
    if (second < 0) {
        // -1 from a UI update is NOT evidence that native playback has
        // stopped. Never disarm an active stream of video samples.
        return;
    }
    int64_t previous = atomic_load_explicit(&sMediaSecond,
                                            memory_order_relaxed);
    if (previous != second) {
        atomic_store_explicit(&sAnchorNs, nuvio_host_ns(),
                              memory_order_relaxed);
        atomic_store_explicit(&sMediaSecond, second,
                              memory_order_release);
    }
}

void NuvioFrameTapSetPaused(BOOL paused)
{
    bool old = atomic_exchange_explicit(&sIsPaused, !!paused,
                                         memory_order_acq_rel);
    if (old == !!paused)
        return;
    // The native renderer is authoritative. Do not suppress any video sample
    // on the basis of a cached pause flag; mpv's VO stops enqueuing when
    // paused. Reanchor to the next video sample after an actual resume.
    if (!paused) {
        atomic_store(&sAnchorNs, 0);
        atomic_store(&sLastCapturedPresentationNs, 0);
    }
}

void NuvioFrameTapStop(void)
{
    NuvioPictureReset();
    atomic_store_explicit(&sTargetRenderer, 0, memory_order_release);
    atomic_store_explicit(&sTargetLayer, 0, memory_order_release);
    atomic_store(&sLastSubmittedFrame, 0);
    atomic_store(&sIsPaused, true);
    atomic_store(&sMediaSecond, -1);
    atomic_store(&sAnchorNs, 0);
    atomic_store(&sLastSlot, -1);
    atomic_store(&sLastCapturedPresentationNs, 0);
    atomic_fetch_add(&sGeneration, 1);
    os_unfair_lock_lock(&sCallbackLock);
    sCallback = nil;
    os_unfair_lock_unlock(&sCallbackLock);
}

uint64_t NuvioFrameTapEnqueueCount(void) { return atomic_load(&sEnqueueCount); }
uint64_t NuvioFrameTapMatchedCount(void) { return atomic_load(&sMatchedCount); }
uint64_t NuvioFrameTapImageCount(void) { return atomic_load(&sImageCount); }
uint64_t NuvioFrameTapCallbackCount(void) { return atomic_load(&sCallbackCount); }
uint64_t NuvioFrameTapMissingPixelCount(void) { return atomic_load(&sMissingPixelCount); }
uint64_t NuvioFrameTapConvertFailureCount(void) { return atomic_load(&sConvertFailures); }
