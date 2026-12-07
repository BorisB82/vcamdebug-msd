// GPU scale+convert+rotate (Metal-backed CIContext), rendered OFF the emit thread.
//
// The render (~GPU time, several ms) must never block mediaserverd's emit thread or the camera
// pipeline stutters. So: a background caller (VCamCore's render timer) hands each NEW source frame
// to -renderSource:, which GPU-renders it into a triple-buffered "ready" slot for every destination
// geometry the emit path has registered. The emit path calls -copyLatestInto:, which only does a
// CPU memcpy of the latest ready slot into the camera buffer — microseconds, never blocks.
//
// Source is BGRA (mp4 decoder, or NDIShmSource's UYVY->BGRA); destination is the camera buffer
// (e.g. 420v). CIContext does RGB->YUV + scale; rotation is a free orientation transform.

#import "GPUImageProcessor.h"
#import <CoreImage/CoreImage.h>
#import <Metal/Metal.h>
#import <VideoToolbox/VideoToolbox.h>
#import <mach/mach_time.h>
#import <os/lock.h>
#import <stdatomic.h>

#define VCAM_GEOM_POOL 3

// Per-source-frame GPU render budget. The primary (most-emitted) geometry is always rendered;
// secondary geometries are refreshed only while this budget lasts, rotated for fairness. At
// ~9ms/render on A11, rendering every live geometry (up to 6) per frame overran the 33ms source
// interval and the pump fell behind. ~22ms leaves headroom for the camera pipeline + the copy.
static const double kVCamRenderBudgetSec = 0.022;

// Map degrees to a VTPixelTransfer rotation constant (iOS 16+). Lets the hardware pixel-transfer do
// the rotation, so a rotated feed stays on the fast ~1-2ms path instead of the ~14ms CoreImage one.
static CFStringRef VCamVTRotation(int deg) {
    switch (((deg % 360) + 360) % 360) {
        case 90:  return kVTRotation_90;
        case 180: return kVTRotation_180;
        case 270: return kVTRotation_270;
        default:  return kVTRotation_0;
    }
}

static BOOL vcam_cpuCopyPixelBuffer(CVPixelBufferRef src, CVPixelBufferRef dst) {
    if (CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return NO;
    if (CVPixelBufferLockBaseAddress(dst, 0) != kCVReturnSuccess) {
        CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly); return NO;
    }
    BOOL ok = YES;
    if (!CVPixelBufferIsPlanar(src)) {
        const uint8_t *sp = CVPixelBufferGetBaseAddress(src); uint8_t *dp = CVPixelBufferGetBaseAddress(dst);
        size_t ss = CVPixelBufferGetBytesPerRow(src), ds = CVPixelBufferGetBytesPerRow(dst);
        size_t h = CVPixelBufferGetHeight(src), c = ss < ds ? ss : ds;
        if (sp && dp) for (size_t y = 0; y < h; y++) memcpy(dp + y*ds, sp + y*ss, c); else ok = NO;
    } else {
        for (size_t p = 0, np = CVPixelBufferGetPlaneCount(src); p < np; p++) {
            const uint8_t *sp = CVPixelBufferGetBaseAddressOfPlane(src, p);
            uint8_t *dp = CVPixelBufferGetBaseAddressOfPlane(dst, p);
            size_t ss = CVPixelBufferGetBytesPerRowOfPlane(src, p), ds = CVPixelBufferGetBytesPerRowOfPlane(dst, p);
            size_t h = CVPixelBufferGetHeightOfPlane(src, p), c = ss < ds ? ss : ds;
            if (sp && dp) for (size_t y = 0; y < h; y++) memcpy(dp + y*ds, sp + y*ss, c); else ok = NO;
        }
    }
    CVPixelBufferUnlockBaseAddress(dst, 0);
    CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    return ok;
}

// One destination geometry: a triple-buffer of rendered frames + the latest-ready pointer.
@interface VCamGeom : NSObject {
@public
    size_t w, h; OSType fmt;
    CVPixelBufferRef pool[VCAM_GEOM_POOL];
    int poolIdx;
    CVPixelBufferRef ready;     // latest fully-rendered (points into pool); not retained here
    uint64_t readySrcID;
    double lastSeen;            // uptime of last emit touch (to retire dead geometries)
    uint64_t emits;             // how many times the emit path asked for this geometry
    uint64_t renders;           // how many times we GPU-rendered it
    uint64_t vtOk;              // renders via the fast VT path
    uint64_t ciFb;              // renders via the slow CoreImage fallback (VT couldn't do it)
}
@end
@implementation VCamGeom
- (void)dealloc { for (int i = 0; i < VCAM_GEOM_POOL; i++) if (pool[i]) CFRelease(pool[i]); }
@end

@implementation GPUImageProcessor {
    id<MTLDevice> _device;
    CIContext *_ci;
    CGColorSpaceRef _cs;
    VTPixelTransferSessionRef _vt;   // hw scale+convert; created lazily, used only on _renderQueue
    int _vtRot;                      // rotation currently applied to _vt (-1 = none applied yet)
    os_unfair_lock _lock;
    NSMutableDictionary<NSString *, VCamGeom *> *_geoms;
    mach_timebase_info_data_t _tb;

    _Atomic int _rotation;
    _Atomic uint64_t _vtOkTotal, _ciTotal;   // fast-path vs CoreImage-fallback render totals
    _Atomic uint64_t _renderCount, _renderTotalNs, _renderMaxNs, _hitCount, _failCount;
    _Atomic uint64_t _renderPasses;     // source frames that rendered >=1 geometry
    _Atomic uint64_t _maxGeomsPerPass;  // peak geometries rendered in one source frame
    NSUInteger _rrCursor;               // round-robin cursor over secondary geometries
}

- (instancetype)init {
    if ((self = [super init])) {
        mach_timebase_info(&_tb);
        _vtRot = -1;
        _lock = OS_UNFAIR_LOCK_INIT;
        _geoms = [NSMutableDictionary new];
        _cs = CGColorSpaceCreateDeviceRGB();
        _device = MTLCreateSystemDefaultDevice();
        NSDictionary *opts = @{ kCIContextWorkingColorSpace : [NSNull null],
                                kCIContextOutputColorSpace  : [NSNull null] };
        _ci = _device ? [CIContext contextWithMTLDevice:_device options:opts]
                      : [CIContext contextWithOptions:opts];
        NSLog(@"[vcam-msd] CIContext ready (metal=%d ci=%d)", _device != nil, _ci != nil);
    }
    return self;
}

- (void)dealloc {
    if (_cs) CGColorSpaceRelease(_cs);
    if (_vt) { VTPixelTransferSessionInvalidate(_vt); CFRelease(_vt); }
}

// Lazily create the shared pixel-transfer session. Only ever touched on _renderQueue (serial),
// so no locking. Crop-to-fill: scale preserving aspect, fill the whole destination, trim the
// overhang. No distortion, no letterbox bars. A same-size request becomes a pure format convert.
- (VTPixelTransferSessionRef)vtSession {
    if (_vt) return _vt;
    VTPixelTransferSessionRef s = NULL;
    OSStatus st = VTPixelTransferSessionCreate(kCFAllocatorDefault, &s);
    if (st != noErr || !s) {
        NSLog(@"[vcam-msd] VTPixelTransferSessionCreate failed: %d (falling back to CIContext)", (int)st);
        return NULL;
    }
    VTSessionSetProperty(s, kVTPixelTransferPropertyKey_ScalingMode, kVTScalingMode_Trim);
    _vt = s;
    NSLog(@"[vcam-msd] VTPixelTransferSession ready (crop-to-fill)");
    return _vt;
}

- (void)setRotationDegrees:(int)degrees {
    atomic_store_explicit(&_rotation, ((degrees % 360) + 360) % 360, memory_order_relaxed);
}

- (double)nowSec {
    return (double)(mach_absolute_time() * _tb.numer / _tb.denom) / 1.0e9;
}

- (BOOL)renderImage:(CIImage *)srcImg into:(CVPixelBufferRef)buf w:(size_t)w h:(size_t)h {
    @try {
        CIImage *img = srcImg;
        int rot = atomic_load_explicit(&_rotation, memory_order_relaxed);
        CGImagePropertyOrientation o = kCGImagePropertyOrientationUp;
        if      (rot == 90)  o = kCGImagePropertyOrientationRight;
        else if (rot == 180) o = kCGImagePropertyOrientationDown;
        else if (rot == 270) o = kCGImagePropertyOrientationLeft;
        if (o != kCGImagePropertyOrientationUp) img = [img imageByApplyingCGOrientation:o];
        CGRect e = img.extent;
        if (e.origin.x != 0 || e.origin.y != 0)
            img = [img imageByApplyingTransform:CGAffineTransformMakeTranslation(-e.origin.x, -e.origin.y)];
        e = img.extent;
        if (e.size.width < 1 || e.size.height < 1) return NO;
        img = [img imageByApplyingTransform:CGAffineTransformMakeScale((CGFloat)w/e.size.width,
                                                                       (CGFloat)h/e.size.height)];
        [_ci render:img toCVPixelBuffer:buf bounds:CGRectMake(0,0,w,h) colorSpace:_cs];
        return YES;
    } @catch (id ex) { NSLog(@"[vcam-msd] render exception: %@", ex); return NO; }
}

// Render the source frame into one geometry's next pool slot and publish it as that geometry's
// ready buffer. Returns YES if a frame was rendered. Called only from renderSource: (render queue).
// Fast path: VTPixelTransferSession (dedicated hw, ~1-2ms) for scale+convert, crop-to-fill. Falls
// back to the CoreImage path only for rotation, or if VT can't handle a format/transfer.
- (BOOL)renderGeom:(VCamGeom *)g src:(CVPixelBufferRef)src srcID:(uint64_t)srcID {
    os_unfair_lock_lock(&_lock);
    int idx = g->poolIdx;
    CVPixelBufferRef buf = g->pool[idx];
    if (!buf) {
        NSDictionary *attrs = @{ (NSString *)kCVPixelBufferIOSurfacePropertiesKey : @{} };
        if (CVPixelBufferCreate(kCFAllocatorDefault, g->w, g->h, g->fmt,
                                (__bridge CFDictionaryRef)attrs, &buf) == kCVReturnSuccess) {
            g->pool[idx] = buf;
        } else buf = NULL;
    }
    size_t w = g->w, h = g->h;
    os_unfair_lock_unlock(&_lock);
    if (!buf) return NO;

    uint64_t r0 = mach_absolute_time();
    BOOL ok = NO, usedVT = NO;
    int rot = atomic_load_explicit(&_rotation, memory_order_relaxed);
    VTPixelTransferSessionRef s = [self vtSession];
    if (s) {
        // VT does scale + convert + (on iOS 16) rotation — all on the fast path. Apply the rotation
        // property when it changes; if the hardware rejects it, _vtRot stays stale and we skip VT
        // for rotated frames so CoreImage keeps orientation correct.
        if (_vtRot != rot) {
            OSStatus rs = VTSessionSetProperty(s, kVTPixelTransferPropertyKey_Rotation, VCamVTRotation(rot));
            if (rs == noErr) _vtRot = rot;
        }
        if (_vtRot == rot) { ok = (VTPixelTransferSessionTransferImage(s, src, buf) == noErr); usedVT = ok; }
    }
    if (!ok) {         // rotation VT can't do, or a dst format VT rejected -> CoreImage
        CIImage *srcImg = [CIImage imageWithCVPixelBuffer:src];
        if (srcImg) ok = [self renderImage:srcImg into:buf w:w h:h];
    }
    if (!ok) { atomic_fetch_add_explicit(&_failCount, 1, memory_order_relaxed); return NO; }
    if (usedVT) atomic_fetch_add_explicit(&_vtOkTotal, 1, memory_order_relaxed);
    else        atomic_fetch_add_explicit(&_ciTotal, 1, memory_order_relaxed);

    uint64_t dt = (mach_absolute_time() - r0) * _tb.numer / _tb.denom;
    atomic_fetch_add_explicit(&_renderCount, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&_renderTotalNs, dt, memory_order_relaxed);
    uint64_t prev = atomic_load_explicit(&_renderMaxNs, memory_order_relaxed);
    while (dt > prev && !atomic_compare_exchange_weak_explicit(&_renderMaxNs, &prev, dt,
               memory_order_relaxed, memory_order_relaxed)) {}

    os_unfair_lock_lock(&_lock);
    g->ready = buf; g->readySrcID = srcID; g->renders++;
    if (usedVT) g->vtOk++; else g->ciFb++;
    g->poolIdx = (idx + 1) % VCAM_GEOM_POOL;   // next render uses a different slot
    os_unfair_lock_unlock(&_lock);
    return YES;
}

- (void)renderSource:(CVPixelBufferRef)src srcID:(uint64_t)srcID {
    if (!src) return;

    // Render only geometries emitted-to recently, but KEEP all entries so the diagnostic report
    // survives the camera app being backgrounded (retiring entries erased the report). A
    // backgrounded app stops emitting, so its surfaces age out of this set within 2s and the
    // app you are actually using gets the GPU.
    double now = [self nowSec];
    os_unfair_lock_lock(&_lock);
    NSMutableArray<VCamGeom *> *live = [NSMutableArray array];
    [_geoms enumerateKeysAndObjectsUsingBlock:^(NSString *k, VCamGeom *g, BOOL *s) {
        if (now - g->lastSeen <= 2.0) [live addObject:g];
    }];
    os_unfair_lock_unlock(&_lock);
    if (live.count == 0) return;

    // Priority order: the most-emitted geometry is the primary feed (preview/video) and is
    // rendered every pass so it stays at full rate. Secondary geometries (snapshot/analysis
    // surfaces) are refreshed only while the render budget lasts, started at a rotating cursor
    // so none starves across passes. This caps per-frame GPU time so the pump keeps up.
    NSArray<VCamGeom *> *ordered = [live sortedArrayUsingComparator:^NSComparisonResult(VCamGeom *a, VCamGeom *b) {
        if (a->emits > b->emits) return NSOrderedAscending;   // more emits = higher priority
        if (a->emits < b->emits) return NSOrderedDescending;
        return NSOrderedSame;
    }];

    NSMutableArray<VCamGeom *> *todo = [NSMutableArray arrayWithCapacity:ordered.count];
    [todo addObject:ordered[0]];                 // primary: always
    NSUInteger sec = ordered.count - 1;          // number of secondary geometries
    if (sec > 0) {
        NSUInteger start = _rrCursor % sec;
        for (NSUInteger i = 0; i < sec; i++)
            [todo addObject:ordered[1 + ((start + i) % sec)]];
        _rrCursor = (start + 1) % sec;           // advance one secondary per pass
    }

    double budgetEnd = now + kVCamRenderBudgetSec;
    uint64_t renderedThisPass = 0;
    for (NSUInteger i = 0; i < todo.count; i++) {
        // Primary (i==0) always renders; stop pulling in secondaries once the budget is spent.
        if (i > 0 && [self nowSec] >= budgetEnd) break;
        if ([self renderGeom:todo[i] src:src srcID:srcID]) renderedThisPass++;
    }

    // Measure concurrency: how many geometries we actually render per source frame.
    if (renderedThisPass > 0) {
        atomic_fetch_add_explicit(&_renderPasses, 1, memory_order_relaxed);
        uint64_t prevMax = atomic_load_explicit(&_maxGeomsPerPass, memory_order_relaxed);
        while (renderedThisPass > prevMax &&
               !atomic_compare_exchange_weak_explicit(&_maxGeomsPerPass, &prevMax, renderedThisPass,
                   memory_order_relaxed, memory_order_relaxed)) {}
    }
}

// A one-line-per-geometry report of everything flowing through the hook, so we can see which
// buffer sizes/formats the pipeline actually emits (and how often) vs which we render.
- (NSString *)geometryReport {
    uint64_t passes = atomic_load_explicit(&_renderPasses, memory_order_relaxed);
    uint64_t renders = atomic_load_explicit(&_renderCount, memory_order_relaxed);
    double perFrame = passes ? (double)renders / passes : 0.0;
    NSMutableString *s = [NSMutableString stringWithFormat:
        @"--- render concurrency (rotation=%d°) ---\nsourceFramesRendered=%llu geomsPerFrame avg=%.2f max=%llu\n"
        @"renderPath totals: VT(fast)=%llu  CoreImage(slow)=%llu\n"
        @"--- dst geometries seen (vt=fast path, ci=slow CoreImage) ---\n",
        atomic_load_explicit(&_rotation, memory_order_relaxed),
        passes, perFrame, atomic_load_explicit(&_maxGeomsPerPass, memory_order_relaxed),
        atomic_load_explicit(&_vtOkTotal, memory_order_relaxed),
        atomic_load_explicit(&_ciTotal, memory_order_relaxed)];
    os_unfair_lock_lock(&_lock);
    [_geoms enumerateKeysAndObjectsUsingBlock:^(NSString *k, VCamGeom *g, BOOL *stop) {
        char fcc[5] = {0};
        fcc[0]=(g->fmt>>24)&0xff; fcc[1]=(g->fmt>>16)&0xff; fcc[2]=(g->fmt>>8)&0xff; fcc[3]=g->fmt&0xff;
        [s appendFormat:@"%zux%zu '%s': emits=%llu renders=%llu  vt=%llu ci=%llu\n",
            g->w, g->h, fcc, g->emits, g->renders, g->vtOk, g->ciFb];
    }];
    os_unfair_lock_unlock(&_lock);
    return s;
}

- (uint64_t)vtOkTotal     { return atomic_load_explicit(&_vtOkTotal, memory_order_relaxed); }
- (uint64_t)ciTotal       { return atomic_load_explicit(&_ciTotal, memory_order_relaxed); }
- (int)rotationDegrees    { return atomic_load_explicit(&_rotation, memory_order_relaxed); }

- (BOOL)copyLatestInto:(CVPixelBufferRef)dst {
    if (!dst) return NO;
    size_t w = CVPixelBufferGetWidth(dst), h = CVPixelBufferGetHeight(dst);
    OSType fmt = CVPixelBufferGetPixelFormatType(dst);
    NSString *key = [NSString stringWithFormat:@"%zu_%zu_%u", w, h, (unsigned)fmt];

    os_unfair_lock_lock(&_lock);
    VCamGeom *g = _geoms[key];
    if (!g) { g = [VCamGeom new]; g->w = w; g->h = h; g->fmt = fmt; _geoms[key] = g; }
    g->lastSeen = [self nowSec];
    g->emits++;
    CVPixelBufferRef ready = g->ready;
    if (ready) CFRetain(ready);
    os_unfair_lock_unlock(&_lock);

    if (!ready) return NO;                 // nothing rendered yet -> passthrough
    BOOL ok = vcam_cpuCopyPixelBuffer(ready, dst);
    CFRelease(ready);
    if (ok) atomic_fetch_add_explicit(&_hitCount, 1, memory_order_relaxed);
    return ok;
}

- (uint64_t)vtCallCount         { return atomic_load_explicit(&_renderCount, memory_order_relaxed)
                                       + atomic_load_explicit(&_hitCount,    memory_order_relaxed); }
- (uint64_t)vtTotalNs           { return atomic_load_explicit(&_renderTotalNs, memory_order_relaxed); }
- (uint64_t)vtMaxNs             { return atomic_load_explicit(&_renderMaxNs,   memory_order_relaxed); }
- (uint64_t)cacheHitCount       { return atomic_load_explicit(&_hitCount,      memory_order_relaxed); }
- (uint64_t)cacheRebuildCount   { return atomic_load_explicit(&_renderCount,   memory_order_relaxed); }
- (uint64_t)cacheRebuildTotalNs { return atomic_load_explicit(&_renderTotalNs, memory_order_relaxed); }
- (int)lastFailStatus           { return (int)atomic_load_explicit(&_failCount, memory_order_relaxed); }

@end
