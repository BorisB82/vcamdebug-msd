// GPU scale+convert+rotate (Metal-backed CIContext), rendered OFF the emit thread.
//
// The render (~GPU time, several ms) must never block mediaserverd's emit thread or the camera
// pipeline stutters. So: a background caller (VCamCore's render timer) hands each NEW source frame
// to -renderSource:, which GPU-renders it into a timeline-tagged ready-ring for every destination
// geometry the emit path has registered. The emit path calls -copyFrameForPlayhead:into:, which
// only does a CPU memcpy of the ring slot matching its playhead into the camera buffer —
// microseconds, never blocks.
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

// Per-geometry ready-ring depth. The render pump writes each new source frame into the next slot
// (tagged with its timeline time); the emit path selects the slot matching its own playhead. Must
// span a few source-frame intervals so a frame survives from render until the emit that needs it,
// but small enough to bound pinned memory inside mediaserverd. 6 frames ~= 200ms at 30fps.
#define VCAM_READY_RING 6
// A geometry whose emit path has gone quiet this long has its ring buffers freed to reclaim memory
// (its counters are kept so the diagnostic report survives). Re-allocated lazily if it returns.
static const double kVCamGeomIdleFreeSec = 3.0;

// Per-source-frame GPU render budget. The primary (most-emitted) geometry is always rendered;
// secondary geometries are refreshed only while this budget lasts, rotated for fairness. At
// ~9ms/render on A11, rendering every live geometry (up to 6) per frame overran the 33ms source
// interval and the pump fell behind. ~22ms leaves headroom for the camera pipeline + the copy.
static const double kVCamRenderBudgetSec = 0.022;

// Cheap content fingerprint of a source frame: FNV-1a over a sparse sample (~1KB) of the luma
// (or packed) plane. Diagnostic only: lets us separate "distinct source NUMBER" (frameCounter,
// which our pipeline counts everywhere) from "distinct source CONTENT" (pixels actually changed).
// If the clip holds a run of identical frames, these diverge -- the consumer's pixel-hash counts
// those as repeats that our number-based counters never see. Runs on the render queue, read-only.
static uint64_t vcam_cheapFrameHash(CVPixelBufferRef pb) {
    if (CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return 0;
    uint64_t h = 1469598103934665603ULL;   // FNV-1a offset basis
    const uint8_t *base; size_t rowBytes, rows;
    if (CVPixelBufferIsPlanar(pb)) {
        base = CVPixelBufferGetBaseAddressOfPlane(pb, 0);
        rowBytes = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
        rows = CVPixelBufferGetHeightOfPlane(pb, 0);
    } else {
        base = CVPixelBufferGetBaseAddress(pb);
        rowBytes = CVPixelBufferGetBytesPerRow(pb);
        rows = CVPixelBufferGetHeight(pb);
    }
    if (base && rowBytes && rows) {
        size_t rowStep = rows > 64 ? rows / 64 : 1;          // ~64 rows x ~16 cols = ~1KB sampled
        size_t colStep = rowBytes > 16 ? rowBytes / 16 : 1;
        for (size_t y = 0; y < rows; y += rowStep) {
            const uint8_t *row = base + y * rowBytes;
            for (size_t x = 0; x < rowBytes; x += colStep) { h ^= row[x]; h *= 1099511628211ULL; }
        }
    }
    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    return h;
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

// One destination geometry: a ring of rendered frames, each tagged with the timeline time of the
// source frame it holds. The emit path selects by playhead rather than taking "the latest", so a
// given source frame is presented for its correct span no matter how the render-pump and camera
// clocks drift -- that is what kills the phase-beat stutter.
@interface VCamGeom : NSObject {
@public
    size_t w, h; OSType fmt;
    CVPixelBufferRef rbuf[VCAM_READY_RING];   // rendered frames (retained)
    double   rt[VCAM_READY_RING];             // timeline time (s) of the frame in each slot
    uint64_t rno[VCAM_READY_RING];            // source frame number in each slot
    int rhead;                                // next slot to write
    int rcount;                               // valid slots (<= VCAM_READY_RING)
    double lastSeen;            // uptime of last emit touch (to free idle rings / retire)
    uint64_t emits;             // how many times the emit path asked for this geometry
    uint64_t lastEmitNo;        // source frame number the last emit delivered (distinct detector)
    uint64_t emitDistinct;      // distinct source frames actually delivered (emit-side contentFps)
    uint64_t renders;           // how many times we GPU-rendered it
    uint64_t vtOk;              // renders via the fast VT path
    uint64_t ciFb;              // renders via the slow CoreImage fallback (VT couldn't do it)
    int vtState;                // 0=unknown, 1=VT-capable (fast ~1-2ms), 2=CI-only (slow ~14ms)
    // Snapshots for per-second rate reporting (read once/sec from the stats timer thread).
    uint64_t snapEmits, snapEmitDistinct, snapRenders;
    double   snapTime;
}
@end
@implementation VCamGeom
- (void)dealloc { for (int i = 0; i < VCAM_READY_RING; i++) if (rbuf[i]) CFRelease(rbuf[i]); }
@end

@implementation GPUImageProcessor {
    id<MTLDevice> _device;
    CIContext *_ci;
    CGColorSpaceRef _cs;
    VTPixelTransferSessionRef _vt;   // hw scale+convert; created lazily, used only on _renderQueue
    os_unfair_lock _lock;
    NSMutableDictionary<NSString *, VCamGeom *> *_geoms;
    mach_timebase_info_data_t _tb;

    _Atomic int _rotation;
    // Media transform (scaled ints so they're lock-free: milli-units). zoom*1000 (1000 = fill),
    // pan*1000 in [-1000,1000]. Read on the render queue, written from the control queue.
    _Atomic int _zoomMilli;          // 0 is treated as the 1000 default (so a zeroed struct = identity)
    _Atomic int _panXMilli, _panYMilli;
    CIImage *_bgImage;               // background fill (zoomed-out margins); nil = black. Guarded by _lock.
    NSString *_bgPath;               // path _bgImage was loaded from (so we only reload on change).
    _Atomic uint64_t _vtOkTotal, _ciTotal;   // fast-path vs CoreImage-fallback render totals
    _Atomic uint64_t _renderCount, _renderTotalNs, _renderMaxNs, _hitCount, _failCount;
    _Atomic uint64_t _renderPasses;     // source frames that rendered >=1 geometry
    _Atomic uint64_t _emitDistinctTotal; // distinct src frames actually delivered (all geometries)
    _Atomic uint64_t _srcContentDistinct; // distinct-by-CONTENT source frames (clip-duplicate detector)
    uint64_t _lastSrcHash;              // last source content hash (render-queue only, no lock)
    _Atomic uint64_t _maxGeomsPerPass;  // peak geometries rendered in one source frame
    NSUInteger _rrCursor;               // round-robin cursor over secondary geometries

    // Rotate-once intermediate: when rotating, the source is rotated ONE time into this shared 420f
    // buffer per source frame, then every geometry does the fast VT scale+convert from it -- instead
    // of each geometry rotating independently via CoreImage (which starved large 1080p geometries
    // under the per-frame render budget). Only touched on _renderQueue. See -rotatedSource:rot:.
    CVPixelBufferRef _rotSrc;
    size_t _rotSrcW, _rotSrcH;
}

- (instancetype)init {
    if ((self = [super init])) {
        mach_timebase_info(&_tb);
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
    if (_rotSrc) CFRelease(_rotSrc);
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

// --- Media transform (zoom / pan / background) ---

static inline int vp_clampi(int v, int lo, int hi) { return v < lo ? lo : (v > hi ? hi : v); }

- (double)zoom {
    int z = atomic_load_explicit(&_zoomMilli, memory_order_relaxed);
    return (z == 0 ? 1000 : z) / 1000.0;   // 0 == uninitialized == identity
}
- (double)panX { return atomic_load_explicit(&_panXMilli, memory_order_relaxed) / 1000.0; }
- (double)panY { return atomic_load_explicit(&_panYMilli, memory_order_relaxed) / 1000.0; }

// True when the transform is anything other than identity — then rendering must go through the
// CoreImage path (VT can't zoom/pan/letterbox), exactly like rotation.
- (BOOL)transformActive {
    int z = atomic_load_explicit(&_zoomMilli, memory_order_relaxed);
    if (z != 0 && z != 1000) return YES;
    return atomic_load_explicit(&_panXMilli, memory_order_relaxed) != 0 ||
           atomic_load_explicit(&_panYMilli, memory_order_relaxed) != 0;
}

- (void)setTransformZoom:(double)zoom panX:(double)panX panY:(double)panY {
    atomic_store_explicit(&_zoomMilli, vp_clampi((int)lround(zoom * 1000.0), 200, 4000), memory_order_relaxed);
    atomic_store_explicit(&_panXMilli, vp_clampi((int)lround(panX * 1000.0), -1000, 1000), memory_order_relaxed);
    atomic_store_explicit(&_panYMilli, vp_clampi((int)lround(panY * 1000.0), -1000, 1000), memory_order_relaxed);
}
- (void)nudgeZoom:(double)delta {
    [self setTransformZoom:[self zoom] + delta panX:[self panX] panY:[self panY]];
}
- (void)nudgePanX:(double)dx panY:(double)dy {
    [self setTransformZoom:[self zoom] panX:[self panX] + dx panY:[self panY] + dy];
}
- (void)resetTransform {
    atomic_store_explicit(&_zoomMilli, 1000, memory_order_relaxed);
    atomic_store_explicit(&_panXMilli, 0, memory_order_relaxed);
    atomic_store_explicit(&_panYMilli, 0, memory_order_relaxed);
}

- (void)setBackgroundImagePath:(NSString *)path {
    os_unfair_lock_lock(&_lock);
    if ((path.length == 0 && _bgPath == nil) || (path.length && [path isEqualToString:_bgPath])) {
        os_unfair_lock_unlock(&_lock); return;   // unchanged
    }
    _bgImage = nil; _bgPath = nil;
    if (path.length) {
        CIImage *img = [CIImage imageWithContentsOfURL:[NSURL fileURLWithPath:path]];
        if (img) { _bgImage = img; _bgPath = [path copy]; }
    }
    os_unfair_lock_unlock(&_lock);
}

- (double)nowSec {
    return (double)(mach_absolute_time() * _tb.numer / _tb.denom) / 1.0e9;
}

- (BOOL)renderImage:(CIImage *)srcImg into:(CVPixelBufferRef)buf w:(size_t)w h:(size_t)h rot:(int)rot {
    @try {
        CIImage *img = srcImg;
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

        if (![self transformActive]) {
            // Identity transform: exact scale-to-fill (unchanged legacy behavior).
            img = [img imageByApplyingTransform:CGAffineTransformMakeScale((CGFloat)w/e.size.width,
                                                                           (CGFloat)h/e.size.height)];
            [_ci render:img toCVPixelBuffer:buf bounds:CGRectMake(0,0,w,h) colorSpace:_cs];
            return YES;
        }

        // Zoom/pan transform: aspect-preserving cover fit x zoom, centered then panned, composited
        // over a background (black or the configured image) so zoomed-out margins are filled.
        double sw = e.size.width, sh = e.size.height;
        double zoom = [self zoom], panX = [self panX], panY = [self panY];
        double s = fmax((double)w / sw, (double)h / sh) * zoom;   // cover-fit, then zoom
        double dw = sw * s, dh = sh * s;
        double cx = w * 0.5 + panX * (w * 0.5);                  // +x right
        double cy = h * 0.5 + panY * (h * 0.5);                  // +y up (CI origin bottom-left)
        CGAffineTransform t = CGAffineTransformMakeTranslation(cx - dw * 0.5, cy - dh * 0.5);
        t = CGAffineTransformScale(t, s, s);
        img = [img imageByApplyingTransform:t];
        img = [img imageByCroppingToRect:CGRectMake(0, 0, w, h)];

        CIImage *bg;
        os_unfair_lock_lock(&_lock);
        CIImage *bgSrc = _bgImage;
        os_unfair_lock_unlock(&_lock);
        if (bgSrc) {
            CGRect be = bgSrc.extent;
            if (be.size.width >= 1 && be.size.height >= 1) {
                double bs = fmax((double)w / be.size.width, (double)h / be.size.height);
                bg = [bgSrc imageByApplyingTransform:CGAffineTransformMakeScale(bs, bs)];
                bg = [bg imageByCroppingToRect:CGRectMake(0, 0, w, h)];
            }
        }
        if (!bg) {   // black fill
            bg = [[CIImage imageWithColor:[CIColor colorWithRed:0 green:0 blue:0 alpha:1]]
                  imageByCroppingToRect:CGRectMake(0, 0, w, h)];
        }
        img = [img imageByCompositingOverImage:bg];
        [_ci render:img toCVPixelBuffer:buf bounds:CGRectMake(0,0,w,h) colorSpace:_cs];
        return YES;
    } @catch (id ex) { NSLog(@"[vcam-msd] render exception: %@", ex); return NO; }
}

// Rotate the source frame ONCE into a shared 420f intermediate at the rotated dimensions (no scale).
// Returns the intermediate (owned by us, valid until the next call) or NULL on failure. One CoreImage
// op per source frame, replacing N per-geometry rotations; downstream geometries then VT-transfer
// from it on the fast path. Called only on _renderQueue, so the buffer needs no lock.
- (CVPixelBufferRef)rotatedSource:(CVPixelBufferRef)src rot:(int)rot {
    size_t sw = CVPixelBufferGetWidth(src), sh = CVPixelBufferGetHeight(src);
    BOOL swap = (rot == 90 || rot == 270);
    size_t rw = swap ? sh : sw, rh = swap ? sw : sh;
    if (!_rotSrc || _rotSrcW != rw || _rotSrcH != rh) {
        if (_rotSrc) { CFRelease(_rotSrc); _rotSrc = NULL; }
        NSDictionary *attrs = @{ (NSString *)kCVPixelBufferIOSurfacePropertiesKey : @{} };
        if (CVPixelBufferCreate(kCFAllocatorDefault, rw, rh,
                                kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                (__bridge CFDictionaryRef)attrs, &_rotSrc) != kCVReturnSuccess) {
            _rotSrc = NULL; return NULL;
        }
        _rotSrcW = rw; _rotSrcH = rh;
    }
    @try {
        CIImage *img = [CIImage imageWithCVPixelBuffer:src];
        if (!img) return NULL;
        CGImagePropertyOrientation o = kCGImagePropertyOrientationUp;
        if      (rot == 90)  o = kCGImagePropertyOrientationRight;
        else if (rot == 180) o = kCGImagePropertyOrientationDown;
        else if (rot == 270) o = kCGImagePropertyOrientationLeft;
        if (o != kCGImagePropertyOrientationUp) img = [img imageByApplyingCGOrientation:o];
        CGRect e = img.extent;
        if (e.origin.x != 0 || e.origin.y != 0)
            img = [img imageByApplyingTransform:CGAffineTransformMakeTranslation(-e.origin.x, -e.origin.y)];
        [_ci render:img toCVPixelBuffer:_rotSrc bounds:CGRectMake(0, 0, rw, rh) colorSpace:_cs];
        return _rotSrc;
    } @catch (id ex) { NSLog(@"[vcam-msd] rotate exception: %@", ex); return NULL; }
}

// Render the source frame into one geometry's next ring slot, tagged with its timeline time, and
// advance the ring head. Returns YES if a frame was rendered. Called only from renderSource:.
// Fast path: VTPixelTransferSession (dedicated hw, ~1-2ms) for scale+convert, crop-to-fill. Falls
// back to the CoreImage path only for rotation, or if VT can't handle a format/transfer.
- (BOOL)renderGeom:(VCamGeom *)g src:(CVPixelBufferRef)src srcID:(uint64_t)srcID time:(double)t rotApplied:(BOOL)rotApplied {
    os_unfair_lock_lock(&_lock);
    int idx = g->rhead;
    CVPixelBufferRef buf = g->rbuf[idx];
    if (!buf) {
        NSDictionary *attrs = @{ (NSString *)kCVPixelBufferIOSurfacePropertiesKey : @{} };
        if (CVPixelBufferCreate(kCFAllocatorDefault, g->w, g->h, g->fmt,
                                (__bridge CFDictionaryRef)attrs, &buf) == kCVReturnSuccess) {
            g->rbuf[idx] = buf;
        } else buf = NULL;
    }
    size_t w = g->w, h = g->h;
    os_unfair_lock_unlock(&_lock);
    if (!buf) return NO;

    uint64_t r0 = mach_absolute_time();
    BOOL ok = NO, usedVT = NO;
    int rot = atomic_load_explicit(&_rotation, memory_order_relaxed);
    BOOL xform = [self transformActive];
    // VT does scale+convert (fast) but not rotation and not zoom/pan. Usable only when there's no
    // zoom/pan transform AND (no rotation, or the caller pre-rotated the source for us).
    if (!xform && (rot == 0 || rotApplied)) {
        VTPixelTransferSessionRef s = [self vtSession];
        if (s) { ok = (VTPixelTransferSessionTransferImage(s, src, buf) == noErr); usedVT = ok; }
    }
    if (!ok) {         // a dst format VT rejected (e.g. private pf20/p420) -> CoreImage path. The
                       // source is already rotated when rotApplied, so don't rotate again (rot=0).
        CIImage *srcImg = [CIImage imageWithCVPixelBuffer:src];
        if (srcImg) ok = [self renderImage:srcImg into:buf w:w h:h rot:(rotApplied ? 0 : rot)];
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
    g->rt[idx] = t; g->rno[idx] = srcID;        // publish this slot on the timeline
    g->rhead = (idx + 1) % VCAM_READY_RING;
    if (g->rcount < VCAM_READY_RING) g->rcount++;
    g->renders++;
    if (usedVT) g->vtOk++; else g->ciFb++;
    // Classify fast vs slow for the scheduler. Only meaningful when we actually attempted the VT
    // path this render (no zoom/pan transform, and source in final orientation). A transform forces
    // CoreImage regardless of the geometry's own capability, so don't let it mislabel the geometry.
    if (!xform && (rot == 0 || rotApplied)) g->vtState = usedVT ? 1 : 2;
    os_unfair_lock_unlock(&_lock);
    return YES;
}

- (void)renderSource:(CVPixelBufferRef)src srcID:(uint64_t)srcID time:(double)t {
    if (!src) return;

    // Distinct-by-CONTENT counter (diagnostic): does the source actually change frame-to-frame, or
    // does the clip hold identical frames? Compared against the number-based counters downstream.
    uint64_t sh = vcam_cheapFrameHash(src);
    if (sh != _lastSrcHash) {
        _lastSrcHash = sh;
        atomic_fetch_add_explicit(&_srcContentDistinct, 1, memory_order_relaxed);
    }

    // Render only geometries emitted-to recently, but KEEP all entries so the diagnostic report
    // survives the camera app being backgrounded (retiring entries erased the report). A
    // backgrounded app stops emitting, so its surfaces age out of this set within 2s and the
    // app you are actually using gets the GPU. Rings idle longer than kVCamGeomIdleFreeSec have
    // their buffers freed here (counters kept) so dead geometries don't pin memory in mediaserverd.
    double now = [self nowSec];
    os_unfair_lock_lock(&_lock);
    NSMutableArray<VCamGeom *> *live = [NSMutableArray array];
    [_geoms enumerateKeysAndObjectsUsingBlock:^(NSString *k, VCamGeom *g, BOOL *s) {
        double idle = now - g->lastSeen;
        if (idle <= 2.0) {
            [live addObject:g];
        } else if (idle > kVCamGeomIdleFreeSec && g->rcount > 0) {
            for (int i = 0; i < VCAM_READY_RING; i++) if (g->rbuf[i]) { CFRelease(g->rbuf[i]); g->rbuf[i] = NULL; }
            g->rhead = 0; g->rcount = 0;
        }
    }];
    os_unfair_lock_unlock(&_lock);
    if (live.count == 0) return;

    // Partition by render cost. VT-capable geometries (and not-yet-probed ones) are cheap
    // (~1-2ms hw scale+convert); CI-only geometries are ~14ms each (a format VT rejects, e.g.
    // the private pf20/p420 preview surfaces -- or EVERY geometry while rotating). The old
    // "most-emitted is primary, budget-gate the rest" scheme let a single slow CoreImage
    // surface eat the whole 22ms budget and starve the fast ones, so a VT-friendly consumer
    // (the probe, a data output) would miss distinct frames and its content fps collapsed to
    // ~15 even though its own transfer was cheap. Now: render ALL fast geometries every source
    // frame unconditionally, then let the slow ones share the leftover budget round-robin.
    int rotNow = atomic_load_explicit(&_rotation, memory_order_relaxed);
    BOOL xform = [self transformActive];   // zoom/pan need per-geometry CoreImage (VT can't do them)

    // Rotate-once: when rotating (and NOT doing a zoom/pan transform), rotate the source a single
    // time into a shared 420f intermediate, then every geometry VT-transfers from it on the fast
    // path. This is the whole reason large 1080p geometries were starved under rotation -- each used
    // to rotate independently via CoreImage, and three of those couldn't fit the per-frame budget.
    // If the rotate fails, fall back to per-geometry CoreImage (src unrotated, preRot=NO). With a
    // zoom/pan transform active, VT can't help at all, so skip the intermediate and go full CoreImage.
    CVPixelBufferRef effSrc = src;
    BOOL preRot = NO;
    if (rotNow != 0 && !xform) {
        CVPixelBufferRef r = [self rotatedSource:src rot:rotNow];
        if (r) { effSrc = r; preRot = YES; }
    }

    NSMutableArray<VCamGeom *> *fast = [NSMutableArray array];
    NSMutableArray<VCamGeom *> *slow = [NSMutableArray array];
    for (VCamGeom *g in live) {
        // CI-only (slow) if the format itself is VT-incapable, if a zoom/pan transform is active, or
        // if we're rotating per-geometry (preRot failed). With preRot, rotation alone isn't slow.
        BOOL ci = (g->vtState == 2) || xform || (rotNow != 0 && !preRot);
        if (ci) [slow addObject:g]; else [fast addObject:g];
    }

    uint64_t renderedThisPass = 0;
    // 1) Every fast geometry, unconditionally -- they're cheap and must stay at full rate.
    for (VCamGeom *g in fast)
        if ([self renderGeom:g src:effSrc srcID:srcID time:t rotApplied:preRot]) renderedThisPass++;

    // 2) Slow geometries under the remaining budget, round-robin. At least one renders per
    //    pass (so none starves forever); the rest only while the budget lasts.
    NSUInteger ns = slow.count;
    if (ns > 0) {
        double budgetEnd = now + kVCamRenderBudgetSec;
        NSUInteger start = _rrCursor % ns;
        for (NSUInteger i = 0; i < ns; i++) {
            if (i > 0 && [self nowSec] >= budgetEnd) break;   // always do at least slow[start]
            if ([self renderGeom:slow[(start + i) % ns] src:effSrc srcID:srcID time:t rotApplied:preRot]) renderedThisPass++;
        }
        _rrCursor = (start + 1) % ns;   // advance one slow geometry per pass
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
        @"--- dst geometries (delivered(distinct)=distinct src frames the emit actually showed; "
        @"vt=fast path, ci=slow CoreImage) ---\n",
        atomic_load_explicit(&_rotation, memory_order_relaxed),
        passes, perFrame, atomic_load_explicit(&_maxGeomsPerPass, memory_order_relaxed),
        atomic_load_explicit(&_vtOkTotal, memory_order_relaxed),
        atomic_load_explicit(&_ciTotal, memory_order_relaxed)];
    os_unfair_lock_lock(&_lock);
    [_geoms enumerateKeysAndObjectsUsingBlock:^(NSString *k, VCamGeom *g, BOOL *stop) {
        char fcc[5] = {0};
        fcc[0]=(g->fmt>>24)&0xff; fcc[1]=(g->fmt>>16)&0xff; fcc[2]=(g->fmt>>8)&0xff; fcc[3]=g->fmt&0xff;
        [s appendFormat:@"%zux%zu '%s': emits=%llu delivered(distinct)=%llu renders=%llu  vt=%llu ci=%llu\n",
            g->w, g->h, fcc, g->emits, g->emitDistinct, g->renders, g->vtOk, g->ciFb];
    }];
    os_unfair_lock_unlock(&_lock);
    return s;
}

// Compact per-geometry per-second rates for the rolling log -- the decisive view of WHERE distinct
// frames are lost. deliv = distinct source frames this geometry's EMIT actually showed (its own
// consumer content-fps); rend = GPU renders; emit = hook calls. A geometry whose deliv sits below
// cDist/s is dropping distinct frames on its own render/copy path (e.g. the slow rotated CoreImage
// path), which aggregate counters can't localize. Called ~1/sec; computes deltas since last call.
- (NSString *)liveGeometryRatesLine {
    double now = [self nowSec];
    int rotNow = atomic_load_explicit(&_rotation, memory_order_relaxed);
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    os_unfair_lock_lock(&_lock);
    [_geoms enumerateKeysAndObjectsUsingBlock:^(NSString *k, VCamGeom *g, BOOL *stop) {
        if (now - g->lastSeen > 2.0) return;                 // only geometries currently emitting
        double dt  = g->snapTime > 0 ? (now - g->snapTime) : 0.0;
        double dlv = dt > 0 ? (double)(g->emitDistinct - g->snapEmitDistinct) / dt : 0.0;
        double rnd = dt > 0 ? (double)(g->renders      - g->snapRenders)      / dt : 0.0;
        double emt = dt > 0 ? (double)(g->emits        - g->snapEmits)        / dt : 0.0;
        g->snapEmits = g->emits; g->snapEmitDistinct = g->emitDistinct; g->snapRenders = g->renders; g->snapTime = now;
        char fcc[5] = {0};
        fcc[0]=(g->fmt>>24)&0xff; fcc[1]=(g->fmt>>16)&0xff; fcc[2]=(g->fmt>>8)&0xff; fcc[3]=g->fmt&0xff;
        const char *path = (rotNow != 0 || g->vtState == 2) ? "ci" : (g->vtState == 1 ? "vt" : "??");
        [parts addObject:[NSString stringWithFormat:@"%zux%zu'%s'%s deliv=%.0f rend=%.0f emit=%.0f",
            g->w, g->h, fcc, path, dlv, rnd, emt]];
    }];
    os_unfair_lock_unlock(&_lock);
    if (parts.count == 0) return nil;
    return [@"    GEOM " stringByAppendingString:[parts componentsJoinedByString:@" | "]];
}

- (uint64_t)vtOkTotal     { return atomic_load_explicit(&_vtOkTotal, memory_order_relaxed); }
- (uint64_t)ciTotal       { return atomic_load_explicit(&_ciTotal, memory_order_relaxed); }
- (uint64_t)emitDistinctTotal { return atomic_load_explicit(&_emitDistinctTotal, memory_order_relaxed); }
- (uint64_t)srcContentDistinct { return atomic_load_explicit(&_srcContentDistinct, memory_order_relaxed); }
- (int)rotationDegrees    { return atomic_load_explicit(&_rotation, memory_order_relaxed); }

- (BOOL)copyFrameForPlayhead:(double)playhead into:(CVPixelBufferRef)dst {
    if (!dst) return NO;
    size_t w = CVPixelBufferGetWidth(dst), h = CVPixelBufferGetHeight(dst);
    OSType fmt = CVPixelBufferGetPixelFormatType(dst);
    NSString *key = [NSString stringWithFormat:@"%zu_%zu_%u", w, h, (unsigned)fmt];

    os_unfair_lock_lock(&_lock);
    VCamGeom *g = _geoms[key];
    if (!g) { g = [VCamGeom new]; g->w = w; g->h = h; g->fmt = fmt; _geoms[key] = g; }
    g->lastSeen = [self nowSec];
    g->emits++;

    // Select the rendered frame for this emit's playhead. Timeline times increase with render
    // order, so scanning newest-first, the first slot with rt <= playhead is the right one (the
    // frame that should be on screen now). playhead < 0 (live/NDI, or not yet anchored) -> newest.
    // playhead before everything we hold (startup/after an idle-free) -> the oldest we have.
    CVPixelBufferRef sel = NULL;
    if (g->rcount > 0) {
        int newest = (g->rhead - 1 + VCAM_READY_RING) % VCAM_READY_RING;
        int pick = newest;
        if (playhead >= 0.0) {
            int found = -1;
            for (int i = 0; i < g->rcount; i++) {
                int idx = (newest - i + VCAM_READY_RING) % VCAM_READY_RING;
                if (g->rt[idx] <= playhead) { found = idx; break; }
            }
            pick = (found >= 0) ? found : (g->rhead - g->rcount + VCAM_READY_RING) % VCAM_READY_RING;
        }
        sel = g->rbuf[pick];
        if (sel) CFRetain(sel);
        uint64_t pno = g->rno[pick];     // emit-side contentFps: count only when the frame changed
        if (pno != g->lastEmitNo) {
            g->emitDistinct++; g->lastEmitNo = pno;
            atomic_fetch_add_explicit(&_emitDistinctTotal, 1, memory_order_relaxed);
        }
    }
    os_unfair_lock_unlock(&_lock);

    if (!sel) return NO;                    // nothing rendered yet -> passthrough
    BOOL ok = vcam_cpuCopyPixelBuffer(sel, dst);
    CFRelease(sel);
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
