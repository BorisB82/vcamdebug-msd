// Singleton coordinator. Enabled only when /var/mobile/Media/DCIM/vcam.mp4 and vcam_msd_active both
// exist (stat cached ~500ms); starts/stops LocalVideoPlayer accordingly. replaceInPlace: validates
// the destination CVPixelBuffer (video media type, non-lossy format), fetches the latest decoded
// source frame, and delegates scale/format conversion to GPUImageProcessor. Maintains atomic
// hit/latency counters written to a stats file every 5s.

#import "VCamCore.h"
#import "LocalVideoPlayer.h"
#import "NDIShmSource.h"
#import "VCamFrameSource.h"
#import "GPUImageProcessor.h"
#import "VCamRecorder.h"
#import "VCamNDIShared.h"

#import <mach/mach_time.h>
#import <sys/stat.h>
#import <stdatomic.h>
#import <notify.h>
#import <fcntl.h>
#import <unistd.h>

static NSString *const kVCamDefaultVideo = @"/var/mobile/Media/DCIM/vcam.mp4";
static NSString *const kVCamConfigPlist  = @"/var/mobile/Media/DCIM/vcam_msd.plist";
static NSString *const kVCamStatsFile    = @"/var/mobile/Media/DCIM/vcam_msd_stats.txt";
static NSString *const kVCamLogFile      = @"/var/mobile/Media/DCIM/vcam_msd_log.txt";  // rolling 1s time-series

// Darwin notification names. Payload-less: post from any process (control app, CC toggle,
// Activator, or `notifyutil -p <name>`) to drive the mediaserverd-side gate. The source path
// travels out-of-band in kVCamConfigPlist and is re-read on the .reload note.
static NSString *const kVCamNoteEnable  = @"com.vcamplus.msd.enable";
static NSString *const kVCamNoteDisable = @"com.vcamplus.msd.disable";
static NSString *const kVCamNoteToggle  = @"com.vcamplus.msd.toggle";
static NSString *const kVCamNoteReload  = @"com.vcamplus.msd.reload";
// Floating-HUD controls (payload-less; each button posts one). Pan nudges the media center, zoom
// nudges the scale, freeze holds the current frame, reset returns to identity.
static NSString *const kVCamNotePanUp    = @"com.vcamplus.msd.panUp";
static NSString *const kVCamNotePanDown  = @"com.vcamplus.msd.panDown";
static NSString *const kVCamNotePanLeft  = @"com.vcamplus.msd.panLeft";
static NSString *const kVCamNotePanRight = @"com.vcamplus.msd.panRight";
static NSString *const kVCamNoteZoomIn   = @"com.vcamplus.msd.zoomIn";
static NSString *const kVCamNoteZoomOut  = @"com.vcamplus.msd.zoomOut";
static NSString *const kVCamNoteFreeze   = @"com.vcamplus.msd.freeze";
static NSString *const kVCamNoteReset    = @"com.vcamplus.msd.reset";

// HUD nudge steps.
static const double kVCamPanStep  = 0.05;   // fraction of half-frame per press
static const double kVCamZoomStep = 0.10;   // zoom multiplier delta per press

// How far ahead of the playhead the render pump renders (~1.5 frames at 30fps). Big enough to
// cover camera-emit jitter so the needed frame is always pre-rendered; small enough to stay well
// inside the decoder's ~120ms lead. Adds readiness, not display latency (emit selects by playhead).
static const double kVCamRenderLeadSec = 0.05;

static inline BOOL vcam_isLossyDestination(OSType fmt) {
    switch (fmt) {
        case 0x2D387630:
        case 0x2D386630:
        case 0x2D787630:
        case 0x2D786630:
        case 0x2D343230:
            return YES;
        default:
            return NO;
    }
}

@interface VCamCore ()
@property (nonatomic, strong, readwrite) LocalVideoPlayer *videoPlayer;
@property (nonatomic, strong, readwrite) GPUImageProcessor *gpuProcessor;
@end

@implementation VCamCore {
    _Atomic bool _enabled;          // driven by Darwin notifications, read on the emit hot path
    BOOL _playerStarted;
    NSString *_sourcePath;          // current mp4 source; swappable at runtime via .reload
    BOOL _ndiMode;                  // YES = pull frames from NDIShmSource, NO = mp4 player
    NDIShmSource *_ndiSource;
    __weak id<VCamFrameSource> _activeSource;  // -> _videoPlayer or _ndiSource
    dispatch_queue_t _ctrlQueue;    // serializes enable/disable/reload handling
    int _noteTokens[12];
    _Atomic bool _frozen;           // HUD freeze: hold the current frame (render pump stops advancing)
    mach_timebase_info_data_t _tb;

    _Atomic uint64_t _hitTotal;
    _Atomic uint64_t _hitNonVideo;
    _Atomic uint64_t _hitNoPB;
    _Atomic uint64_t _hitLossyDst;
    _Atomic uint64_t _hitNoSrc;
    _Atomic uint64_t _hitAlreadyConsumed;
    _Atomic uint64_t _hitVTAttempt;
    _Atomic uint64_t _hitVTSuccess;
    _Atomic uint64_t _hitVTFail;
    _Atomic uint32_t _lastDstFmt;
    _Atomic uint32_t _lastDstW;
    _Atomic uint32_t _lastDstH;

    _Atomic uint64_t _lastConsumedSrcID;

    // For per-interval rate reporting in dumpStats.
    double _lastDumpUptime;
    uint64_t _lastHitSnap;
    uint64_t _lastRebuildSnap;
    uint64_t _lastSrcIDSnap;       // for the selection/content rate (latestFrameID delta)
    uint64_t _lastDecodeSnap;      // for the true decode rate (LocalVideoPlayer.decodeCount)
    uint64_t _lastUnderrunSnap;    // for ring-underrun rate
    uint64_t _lastCiSnap;          // for the CoreImage-fallback render rate
    uint64_t _lastEmitDistSnap;    // for the emit-side distinct-delivery rate
    uint64_t _lastSrcContentSnap;  // for the source content-change rate
    uint64_t _lastCensusSeq;       // last loop-census seq emitted to the rolling log

    dispatch_source_t _statsTimer;
    NSMutableArray<NSString *> *_logLines;   // rolling 1s time-series written to kVCamLogFile

    // Off-emit-thread GPU render pump: pulls new source frames and renders them so the emit
    // path only has to copy. Keeps the ~GPU-time render off mediaserverd's emit thread.
    dispatch_queue_t _renderQueue;
    dispatch_source_t _renderTimer;
    uint64_t _lastRenderedID;

    double _lastNDIDemandWrite;   // throttles the NDI demand heartbeat (emit thread)
}

+ (instancetype)shared {
    static VCamCore *s; static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [VCamCore new]; });
    return s;
}

- (instancetype)init {
    if ((self = [super init])) {
        mach_timebase_info(&_tb);
        _gpuProcessor = [GPUImageProcessor new];
        _sourcePath   = [[self configuredSourcePath] copy];
        _videoPlayer  = [[LocalVideoPlayer alloc] initWithPath:_sourcePath];
        _ndiSource    = [NDIShmSource new];
        _ndiMode      = [self configuredNDIMode];
        _activeSource = _ndiMode ? (id<VCamFrameSource>)_ndiSource : (id<VCamFrameSource>)_videoPlayer;
        _ctrlQueue    = dispatch_queue_create("com.vcamplus.msd.control", DISPATCH_QUEUE_SERIAL);

        [self registerControlNotifications];

        _logLines = [NSMutableArray array];
        dispatch_queue_t q = dispatch_queue_create("com.vcamplus.msd.stats", DISPATCH_QUEUE_SERIAL);
        _statsTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
        // 1 Hz so the rolling log has fine enough granularity to see the content-fps oscillation.
        dispatch_source_set_timer(_statsTimer, dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC),
                                  1 * NSEC_PER_SEC, 100 * NSEC_PER_MSEC);
        __weak typeof(self) weakSelf = self;
        dispatch_source_set_event_handler(_statsTimer, ^{
            @autoreleasepool { [weakSelf dumpStats]; }
        });
        dispatch_resume(_statsTimer);

        // Render pump @ ~60 Hz: renders new source frames off the emit thread.
        _renderQueue = dispatch_queue_create("com.vcamplus.msd.render", DISPATCH_QUEUE_SERIAL);
        _renderTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _renderQueue);
        dispatch_source_set_timer(_renderTimer, dispatch_time(DISPATCH_TIME_NOW, 0),
                                  (uint64_t)(NSEC_PER_SEC / 60), 2 * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(_renderTimer, ^{
            @autoreleasepool { [weakSelf renderTick]; }
        });
        dispatch_resume(_renderTimer);
    }
    return self;
}

// Runs on _renderQueue (NOT the emit thread). When enabled, grab the latest source frame and
// GPU-render it into the ready buffers the emit path copies from.
- (void)renderTick {
    if (!atomic_load_explicit(&_enabled, memory_order_relaxed)) return;
    // Freeze: stop feeding new source frames to the GPU. The ready-ring's newest slot stays put, so
    // every emit keeps copying that same frame (copyFrameForPlayhead clamps to newest) -> frozen.
    if (atomic_load_explicit(&_frozen, memory_order_relaxed)) return;
    id<VCamFrameSource> source = _activeSource;
    if (!source) return;
    // Pull the frame a little AHEAD of the playhead, with its timeline time. Rendering ahead keeps
    // the ready-ring populated past the playhead so the exact frame each camera emit asks for is
    // already there -- an early (jittered) emit no longer has to repeat the previous frame. Only
    // render when the frame number advanced (we poll at 60Hz but content is ~30fps), so each
    // distinct source frame lands in the ready-ring once; the emit path re-selects by its own
    // playhead, so the lead adds readiness, not latency.
    uint64_t no = 0; double t = 0.0;
    CVPixelBufferRef src = [source copyFrameAhead:kVCamRenderLeadSec no:&no time:&t];
    if (!src) return;
    if (no != 0 && no != _lastRenderedID) {
        [_gpuProcessor renderSource:src srcID:no time:t];
        _lastRenderedID = no;
    }
    CFRelease(src);
}

// Reads the configured source path from kVCamConfigPlist ({"source": "/path/to/clip.mp4"}),
// falling back to the legacy fixed path. Container is read by content, so any extension works.
- (NSString *)configuredSourcePath {
    NSDictionary *cfg = [NSDictionary dictionaryWithContentsOfFile:kVCamConfigPlist];
    NSString *p = [cfg[@"source"] isKindOfClass:NSString.class] ? cfg[@"source"] : nil;
    if (p.length && [NSFileManager.defaultManager fileExistsAtPath:p]) return p;
    return kVCamDefaultVideo;
}

- (void)registerControlNotifications {
    NSArray<NSString *> *names = @[kVCamNoteEnable, kVCamNoteDisable, kVCamNoteToggle, kVCamNoteReload,
                                   kVCamNotePanUp, kVCamNotePanDown, kVCamNotePanLeft, kVCamNotePanRight,
                                   kVCamNoteZoomIn, kVCamNoteZoomOut, kVCamNoteFreeze, kVCamNoteReset];
    __weak typeof(self) weakSelf = self;
    [names enumerateObjectsUsingBlock:^(NSString *name, NSUInteger i, BOOL *stop) {
        notify_register_dispatch(name.UTF8String, &self->_noteTokens[i], self->_ctrlQueue, ^(int token) {
            typeof(self) s = weakSelf; if (!s) return;
            if      ([name isEqualToString:kVCamNoteEnable])   [s applyEnabled:YES];
            else if ([name isEqualToString:kVCamNoteDisable])  [s applyEnabled:NO];
            else if ([name isEqualToString:kVCamNoteToggle])   [s applyEnabled:!atomic_load(&s->_enabled)];
            else if ([name isEqualToString:kVCamNoteReload])   [s reloadSource];
            else if ([name isEqualToString:kVCamNotePanUp])    [s->_gpuProcessor nudgePanX:0 panY:+kVCamPanStep];
            else if ([name isEqualToString:kVCamNotePanDown])  [s->_gpuProcessor nudgePanX:0 panY:-kVCamPanStep];
            else if ([name isEqualToString:kVCamNotePanLeft])  [s->_gpuProcessor nudgePanX:-kVCamPanStep panY:0];
            else if ([name isEqualToString:kVCamNotePanRight]) [s->_gpuProcessor nudgePanX:+kVCamPanStep panY:0];
            else if ([name isEqualToString:kVCamNoteZoomIn])   [s->_gpuProcessor nudgeZoom:+kVCamZoomStep];
            else if ([name isEqualToString:kVCamNoteZoomOut])  [s->_gpuProcessor nudgeZoom:-kVCamZoomStep];
            else if ([name isEqualToString:kVCamNoteFreeze])   atomic_store(&s->_frozen, !atomic_load(&s->_frozen));
            else if ([name isEqualToString:kVCamNoteReset]) { [s->_gpuProcessor resetTransform]; atomic_store(&s->_frozen, false); }
        });
    }];
    NSLog(@"[vcam-msd] control notifications registered (enable/disable/toggle/reload + HUD pan/zoom/freeze/reset)");
}

// Reads the frame-source mode from kVCamConfigPlist ({"mode": "ndi"} vs file/absent).
- (BOOL)configuredNDIMode {
    NSDictionary *cfg = [NSDictionary dictionaryWithContentsOfFile:kVCamConfigPlist];
    NSString *m = [cfg[@"mode"] isKindOfClass:NSString.class] ? cfg[@"mode"] : nil;
    return [m caseInsensitiveCompare:@"ndi"] == NSOrderedSame;
}

// Runs on _ctrlQueue. Sets the gate and reconciles the active source to match.
- (void)applyEnabled:(BOOL)on {
    atomic_store(&_enabled, on);
    [self reconfigure];
    NSLog(@"[vcam-msd] enabled=%d mode=%@ source=%@", on, _ndiMode ? @"ndi" : @"file", _sourcePath);
}

// Runs on _ctrlQueue. Re-reads mode + mp4 path and reconciles.
- (void)reloadSource { [self reconfigure]; }

// Runs on _ctrlQueue. Picks the source for the current mode, swaps it in if changed, and
// starts/stops it to match the enabled gate.
- (void)reconfigure {
    // Rotation (degrees clockwise) from the shared plist, applied in the GPU transfer.
    NSDictionary *cfg = [NSDictionary dictionaryWithContentsOfFile:kVCamConfigPlist];
    [_gpuProcessor setRotationDegrees:[cfg[@"rotation"] intValue]];

    // Media transform + background. Only override an axis the plist actually specifies, so an
    // enable/disable toggle (which re-runs reconfigure) doesn't clobber live HUD pan/zoom nudges.
    double z = [_gpuProcessor zoom], px = [_gpuProcessor panX], py = [_gpuProcessor panY];
    if (cfg[@"zoom"] != nil) z = [cfg[@"zoom"] doubleValue];
    if (cfg[@"panX"] != nil) px = [cfg[@"panX"] doubleValue];
    if (cfg[@"panY"] != nil) py = [cfg[@"panY"] doubleValue];
    [_gpuProcessor setTransformZoom:z panX:px panY:py];
    [_gpuProcessor setBackgroundImagePath:[cfg[@"bgImage"] isKindOfClass:NSString.class] ? cfg[@"bgImage"] : nil];

    BOOL ndi = [self configuredNDIMode];
    _ndiMode = ndi;
    id<VCamFrameSource> desired = ndi ? (id<VCamFrameSource>)_ndiSource
                                      : (id<VCamFrameSource>)_videoPlayer;

    if (!ndi) {  // keep the mp4 player's path current
        NSString *next = [self configuredSourcePath];
        if (![next isEqualToString:_sourcePath]) {
            _sourcePath = [next copy];
            [_videoPlayer setPath:_sourcePath];
        }
    }

    if (_activeSource != desired) {             // mode changed: stop the old source
        [_activeSource stop];
        _playerStarted = NO;
        _activeSource = desired;
    }

    BOOL on = atomic_load(&_enabled);
    if (on && !_playerStarted)      { [_activeSource start]; _playerStarted = YES; }
    else if (!on && _playerStarted) { [_activeSource stop];  _playerStarted = NO; }
}

- (void)dumpStats {
    uint32_t fmt = atomic_load(&_lastDstFmt);
    uint32_t w   = atomic_load(&_lastDstW);
    uint32_t h   = atomic_load(&_lastDstH);
    char fcc[5] = {0};
    fcc[0] = (fmt >> 24) & 0xff; fcc[1] = (fmt >> 16) & 0xff;
    fcc[2] = (fmt >> 8) & 0xff;  fcc[3] = fmt & 0xff;

    uint64_t vtCount = [_gpuProcessor vtCallCount];
    uint64_t vtTotalNs = [_gpuProcessor vtTotalNs];
    uint64_t vtMaxNs = [_gpuProcessor vtMaxNs];
    double vtMeanUs = vtCount > 0 ? (double)vtTotalNs / vtCount / 1000.0 : 0.0;
    double vtMaxUs = vtMaxNs / 1000.0;
    uint64_t cacheHits = [_gpuProcessor cacheHitCount];
    uint64_t cacheRebuilds = [_gpuProcessor cacheRebuildCount];
    uint64_t cacheRebuildNs = [_gpuProcessor cacheRebuildTotalNs];
    double rebuildMeanUs = cacheRebuilds > 0 ? (double)cacheRebuildNs / cacheRebuilds / 1000.0 : 0.0;
    double cacheHitRate = (cacheHits + cacheRebuilds) > 0
        ? 100.0 * cacheHits / (cacheHits + cacheRebuilds) : 0.0;

    // Per-interval rates: emitFps = camera emits/sec through the hook; freshFps = how often
    // the replacement image actually updates (new source frames = cache rebuilds). A low
    // freshFps while enabled means the source is starving the consumer (cpu/network).
    double upNow = NSProcessInfo.processInfo.systemUptime;
    uint64_t hitNow = atomic_load(&_hitTotal);
    uint64_t srcIDNow = _activeSource ? [_activeSource latestFrameID] : 0;
    LocalVideoPlayer *lp = _ndiMode ? nil : _videoPlayer;   // file mode: decode-ring diagnostics
    uint64_t decNow = lp ? [lp decodeCount] : 0;
    uint64_t urNow  = lp ? [lp underrunCount] : 0;
    uint64_t seamNow = lp ? [lp seamCount] : 0;
    int ringFill = lp ? [lp ringFill] : 0;
    uint64_t ciNow = [_gpuProcessor ciTotal];
    uint64_t edNow = [_gpuProcessor emitDistinctTotal];
    uint64_t cdNow = [_gpuProcessor srcContentDistinct];
    int rotDeg = [_gpuProcessor rotationDegrees];
    double emitFps = 0.0, renderFps = 0.0, srcFps = 0.0, decodeFps = 0.0, underrunPerSec = 0.0, ciFps = 0.0, emitDistFps = 0.0, srcContentFps = 0.0;
    if (_lastDumpUptime > 0.0) {
        double dt = upNow - _lastDumpUptime;
        if (dt > 0.0) {
            emitFps   = (double)(hitNow - _lastHitSnap) / dt;        // emit-hook calls/sec (all surfaces)
            renderFps = (double)(cacheRebuilds - _lastRebuildSnap) / dt;  // GPU renders/sec (all geometries)
            srcFps    = (double)(srcIDNow - _lastSrcIDSnap) / dt;    // distinct frames SELECTED/sec (post-ring)
            decodeFps = (double)(decNow - _lastDecodeSnap) / dt;     // frames DECODED into the ring/sec
            underrunPerSec = (double)(urNow - _lastUnderrunSnap) / dt;
            ciFps     = (double)(ciNow - _lastCiSnap) / dt;          // slow CoreImage renders/sec
            emitDistFps = (double)(edNow - _lastEmitDistSnap) / dt;  // distinct frames DELIVERED to emits/sec
            srcContentFps = (double)(cdNow - _lastSrcContentSnap) / dt; // source frames that CHANGED content/sec
        }
    }
    _lastDumpUptime = upNow; _lastHitSnap = hitNow; _lastRebuildSnap = cacheRebuilds;
    _lastSrcIDSnap = srcIDNow; _lastDecodeSnap = decNow; _lastUnderrunSnap = urNow; _lastCiSnap = ciNow;
    _lastEmitDistSnap = edNow; _lastSrcContentSnap = cdNow;

    NSMutableString *s = [NSMutableString stringWithCapacity:1024];
    [s appendFormat:@"=== vcam-msd stats @ %@ ===\n",
        [NSDateFormatter localizedStringFromDate:NSDate.date
                                       dateStyle:NSDateFormatterShortStyle
                                       timeStyle:NSDateFormatterMediumStyle]];
    [s appendFormat:@"SUMMARY decodeFps=%.1f contentFps=%.1f emitFps=%.1f renderFps=%.1f\n"
        @"  (decodeFps = frames decoded into the ring/sec; contentFps = distinct frames selected/sec; "
        @"emitFps = hook calls/sec; renderFps = GPU renders/sec)\n",
        decodeFps, srcFps, emitFps, renderFps];
    if (!_ndiMode) {
        [s appendFormat:@"ring: fill=%d  underruns/s=%.1f\n", ringFill, underrunPerSec];
    }
    if (atomic_load(&_enabled)) {
        NSString *v;
        if (!_ndiMode && decodeFps > 0.0 && decodeFps < 25.0)
            v = @"DECODE-BOUND — the decoder can't fill the ring at source fps (cpu/memory)";
        else if (srcFps < 20.0)
            v = @"content STALLED — distinct frames not reaching consumers";
        else
            v = @"healthy — decode + selection keeping pace";
        [s appendFormat:@"VERDICT: %@\n", v];
    }
    [s appendFormat:@"playerStarted=%d enabled=%d\n", _playerStarted, atomic_load(&_enabled)];
    [s appendFormat:@"mode=%@ source=%@\n", _ndiMode ? @"ndi" : @"file", _ndiMode ? @"(ndi shm)" : _sourcePath];
    [s appendFormat:@"lastDst=%ux%u '%s' (0x%08x)\n", w, h, fcc, fmt];
    [s appendFormat:@"\n--- emit hit breakdown ---\n"];
    [s appendFormat:@"hitTotal:        %llu\n", atomic_load(&_hitTotal)];
    [s appendFormat:@"  nonVideo:      %llu\n", atomic_load(&_hitNonVideo)];
    [s appendFormat:@"  noPB:          %llu\n", atomic_load(&_hitNoPB)];
    [s appendFormat:@"  lossyDst:      %llu\n", atomic_load(&_hitLossyDst)];
    [s appendFormat:@"  alreadyDone:   %llu  (srcID throttle: src frame already consumed)\n",
        atomic_load(&_hitAlreadyConsumed)];
    [s appendFormat:@"  noSrc:         %llu\n", atomic_load(&_hitNoSrc)];
    [s appendFormat:@"  vtAttempt:     %llu\n", atomic_load(&_hitVTAttempt)];
    [s appendFormat:@"  vtSuccess:     %llu\n", atomic_load(&_hitVTSuccess)];
    [s appendFormat:@"  vtFail:        %llu (lastStatus=%d)\n",
        atomic_load(&_hitVTFail), [_gpuProcessor lastFailStatus]];
    [s appendFormat:@"\n--- transfer engine (VTPixelTransfer crop-to-fill; CIContext fallback for rotation) ---\n"];
    [s appendFormat:@"vtCount:        %llu  (renders + emit-path copies)\n", vtCount];
    [s appendFormat:@"vtMeanUs:       %.1f µs\n", vtMeanUs];
    [s appendFormat:@"vtMaxUs:        %.1f µs\n", vtMaxUs];
    [s appendFormat:@"emitCopies:     %llu  (emit path = ready → camera buffer, cpu memcpy)\n", cacheHits];
    [s appendFormat:@"renders:        %llu  (off-thread src → geometry buffer, scale+convert)\n", cacheRebuilds];
    [s appendFormat:@"copyRate:       %.1f%%\n", cacheHitRate];
    [s appendFormat:@"renderMeanUs:   %.1f µs  (per render; VT ~1500µs, CIContext ~9000-14000µs)\n", rebuildMeanUs];

    extern _Atomic int gInstallPollCount;
    extern _Atomic int gInstallState;
    extern _Atomic int gInstallHookKind;
    extern _Atomic int gInstallSubclassHits;
    extern _Atomic int gFirstClassReachedHook;
    [s appendFormat:@"\n--- hook install diagnostics ---\n"];
    [s appendFormat:@"installPollCount:    %d\n", atomic_load(&gInstallPollCount)];
    [s appendFormat:@"installState:        %d  (0=class missing, 1=class found, 2=no class owns method, 3=hooked OK)\n",
        atomic_load(&gInstallState)];
    [s appendFormat:@"installHookKind:     %d  (0=not yet, 1=MSHookMessageEx, 2=method_setImplementation)\n",
        atomic_load(&gInstallHookKind)];
    [s appendFormat:@"installSubclassHits: %d  (total emit-implementing classes hooked)\n",
        atomic_load(&gInstallSubclassHits)];
    [s appendFormat:@"emitHookEverFired:   %d  (1 if any hooked class's emit was actually called)\n",
        atomic_load(&gFirstClassReachedHook)];
    [s appendString:@"\n"];
    [s appendString:[_gpuProcessor geometryReport]];
    [s appendString:[[VCamRecorder shared] statusReport]];
    [s writeToFile:kVCamStatsFile atomically:YES encoding:NSUTF8StringEncoding error:nil];

    // Rolling 1s time-series: one compact line per tick so the oscillation is visible as a log
    // (not a point-in-time snapshot). decodeFps vs contentFps localizes decode- vs render-bound.
    if (atomic_load(&_enabled)) {
        NSString *line = [NSString stringWithFormat:
            @"%@  %@ %ux%u '%s'  decodeFps=%.1f cDist/s=%.1f contentFps=%.1f eDist/s=%.1f renderFps=%.1f emitFps=%.1f  ring=%d ur/s=%.1f seams=%llu rndUs=%.0f  rot=%d° ciFps=%.0f",
            [NSDateFormatter localizedStringFromDate:NSDate.date dateStyle:NSDateFormatterNoStyle
                                           timeStyle:NSDateFormatterMediumStyle],
            _ndiMode ? @"ndi" : @"file", w, h, fcc,
            decodeFps, srcContentFps, srcFps, emitDistFps, renderFps, emitFps, ringFill, underrunPerSec, seamNow, rebuildMeanUs, rotDeg, ciFps];
        [_logLines addObject:line];

        // Once per completed loop, emit the clip content census: how many of the clip's own frames
        // carry new content vs repeat pixels, and where the longest/tail static run sits. This is
        // the clip-vs-pipeline verdict in one line -- dupes the number-based counters can't see.
        if (lp) {
            VCamLoopCensus c = [lp lastLoopCensus];
            if (c.seq && c.seq != _lastCensusSeq) {
                _lastCensusSeq = c.seq;
                uint32_t dupes = (c.frames > c.distinct) ? (c.frames - c.distinct) : 0;
                double pct = c.frames ? (100.0 * c.distinct / c.frames) : 0.0;
                [_logLines addObject:[NSString stringWithFormat:
                    @"    CLIP loop#%llu  %u frames / %u distinct (%.0f%% unique, %u dupes)  dur=%.2fs  "
                    @"tailStatic=%.2fs  longestStatic=%.2fs @ clip[%.2f..%.2f]s",
                    c.seq, c.frames, c.distinct, pct, dupes, c.durSec,
                    c.tailRunSec, c.maxRunSec, c.maxRunStartSec, c.maxRunEndSec]];
            }
        }

        // Per-geometry per-second rates: localizes which consumer surface loses distinct frames
        // (e.g. a rotated CoreImage BGRA geometry delivering < cDist/s while a VT one stays at 30).
        NSString *geomLine = [_gpuProcessor liveGeometryRatesLine];
        if (geomLine) [_logLines addObject:geomLine];

        if (_logLines.count > 3000) [_logLines removeObjectsInRange:NSMakeRange(0, _logLines.count - 3000)];
        NSString *blob = [@"=== vcam-msd rolling log (1 line/sec; decodeFps=into ring, contentFps=distinct selected) ===\n"
                          stringByAppendingString:[_logLines componentsJoinedByString:@"\n"]];
        [blob writeToFile:kVCamLogFile atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
}

// Hot path: a single relaxed atomic load, no stat/syscall. State is driven entirely by the
// Darwin-notification handlers on _ctrlQueue.
- (BOOL)isEnabled {
    return atomic_load_explicit(&_enabled, memory_order_relaxed);
}

// Touch the NDI demand file so the daemon knows a camera is actively consuming frames and
// should keep its receiver up. Only meaningful in NDI mode; throttled to ~2/sec. Called on the
// emit hot path, so it must stay cheap — the throttle makes the actual write rare.
- (void)noteNDIDemand {
    double now = NSProcessInfo.processInfo.systemUptime;
    if (now - _lastNDIDemandWrite < 0.5) return;
    _lastNDIDemandWrite = now;
    int fd = open(VCAMNDI_DEMAND_PATH, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd >= 0) { (void)write(fd, "1", 1); close(fd); }
}

- (BOOL)replaceInPlace:(CMSampleBufferRef)sb {
    if (!sb) return NO;
    atomic_fetch_add_explicit(&_hitTotal, 1, memory_order_relaxed);
    if (_ndiMode) [self noteNDIDemand];   // signal the daemon: a camera is live in NDI mode

    CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(sb);
    if (!fmt || CMFormatDescriptionGetMediaType(fmt) != kCMMediaType_Video) {
        atomic_fetch_add_explicit(&_hitNonVideo, 1, memory_order_relaxed);
        return NO;
    }

    CVImageBufferRef dstPB = CMSampleBufferGetImageBuffer(sb);
    if (!dstPB) {
        atomic_fetch_add_explicit(&_hitNoPB, 1, memory_order_relaxed);
        return NO;
    }

    OSType dstFmt = CVPixelBufferGetPixelFormatType(dstPB);
    atomic_store_explicit(&_lastDstFmt, dstFmt, memory_order_relaxed);
    atomic_store_explicit(&_lastDstW, (uint32_t)CVPixelBufferGetWidth(dstPB), memory_order_relaxed);
    atomic_store_explicit(&_lastDstH, (uint32_t)CVPixelBufferGetHeight(dstPB), memory_order_relaxed);

    if (vcam_isLossyDestination(dstFmt)) {
        atomic_fetch_add_explicit(&_hitLossyDst, 1, memory_order_relaxed);
        return NO;
    }

    // Emit hot path: copy the rendered frame for THIS emit's playhead into the camera buffer.
    // Selecting by playhead here (not "the latest published") is what removes the phase-beat: the
    // camera's own clock drives selection, so each emit advances exactly one source frame. No
    // render here — the GPU work happens on _renderQueue (renderTick), so this stays a quick memcpy.
    atomic_fetch_add_explicit(&_hitVTAttempt, 1, memory_order_relaxed);
    id<VCamFrameSource> src = _activeSource;
    double playhead = src ? [src currentPlayhead] : -1.0;   // nil -> newest (messaging nil gives 0.0)
    if (![_gpuProcessor copyFrameForPlayhead:playhead into:dstPB]) {  // not rendered yet -> passthrough
        atomic_fetch_add_explicit(&_hitNoSrc, 1, memory_order_relaxed);
        return NO;
    }
    atomic_fetch_add_explicit(&_hitVTSuccess, 1, memory_order_relaxed);
    return YES;
}

@end
