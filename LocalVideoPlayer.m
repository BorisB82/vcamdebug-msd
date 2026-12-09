// Background video source with a time-based decode-ahead ring.
//
// A decode thread reads the clip to 420f (full-range biplanar YUV) and fills a ring of frames, each
// tagged with a presentation time on a MONOTONIC timeline that continues across loops. 420f is far
// cheaper to produce than 32BGRA and ~2.7x smaller per frame (so the ring pins ~50MB, not ~130MB,
// inside mediaserverd); the GPU (VTPixelTransfer) does the final conversion downstream anyway. Loop
// N's frames follow
// loop N-1's with no gap). The decoder paces itself to realtime so it stays a small, bounded lead
// ahead of playback.
//
// The consumer (VCamCore's render pump) doesn't take "the latest frame" — it asks for the frame
// whose timeline interval contains the current playhead (wall clock since playback anchored). So a
// given source frame is presented for a consistent span regardless of how the decode, render-pump
// and camera clocks drift against each other. That removes the phase-beat stutter you get from
// "show whatever was published last", and because the next loop's frames are already in the ring
// before the playhead reaches them, looping is seamless (no reopen freeze at the seam).
//
// Does not apply the track preferredTransform, so frames are produced in stored pixel orientation.

#import "LocalVideoPlayer.h"
#import <AVFoundation/AVFoundation.h>
#import <os/lock.h>
#import <stdatomic.h>

static const NSTimeInterval kFrameInterval = 1.0 / 30.0;
static const NSTimeInterval kLeadSeconds   = 0.12;   // how far ahead of the playhead to decode
#define VP_RING 16                                   // frames buffered; must exceed the lead

typedef struct {
    CVPixelBufferRef pb;   // retained
    double t;              // timeline presentation time (seconds, monotonic across loops)
    uint64_t no;          // monotonic frame number (used as the downstream cache id)
} VPFrame;

// Cheap sparse FNV-1a content fingerprint of a decoded frame (luma plane), used only to census how
// many decoded frames actually CHANGE content vs repeat identical pixels. ~1024 sampled bytes, a
// few microseconds; runs on the decode thread, which leads the playhead so the cost is hidden.
static uint64_t vp_cheapFrameHash(CVPixelBufferRef pb) {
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
        size_t rowStep = rows > 64 ? rows / 64 : 1;
        size_t colStep = rowBytes > 16 ? rowBytes / 16 : 1;
        for (size_t y = 0; y < rows; y += rowStep) {
            const uint8_t *row = base + y * rowBytes;
            for (size_t x = 0; x < rowBytes; x += colStep) { h ^= row[x]; h *= 1099511628211ULL; }
        }
    }
    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    return h;
}

@implementation LocalVideoPlayer {
    NSString *_path;
    dispatch_queue_t _queue;
    os_unfair_lock _lock;            // guards the ring + anchor + selection

    VPFrame _ring[VP_RING];
    int _head;                       // index of next slot to write
    int _count;                      // valid frames in the ring (<= VP_RING)
    uint64_t _frameCounter;          // assigns VPFrame.no

    _Atomic uint64_t _decodeCount;   // frames actually decoded + pushed (true decode throughput)
    _Atomic uint64_t _underrunCount; // times the playhead outran the newest decoded frame

    BOOL _running;
    AVAssetReader *_reader;
    AVAssetReaderTrackOutput *_output;
    AVAssetReader *_nextReader;       // next loop's reader, pre-started so the EOF swap is instant
    AVAssetReaderTrackOutput *_nextOutput;
    dispatch_queue_t _primeQueue;     // builds the next reader OFF the decode thread
    os_unfair_lock _readerLock;       // guards _nextReader/_nextOutput/_priming
    BOOL _priming;                    // a background build is in flight
    AVURLAsset *_asset;              // cached + reused across loops (no re-parse per loop)
    AVAssetTrack *_track;
    double _frameInterval;           // 1/source-fps; used only to bridge the loop seam
    _Atomic uint64_t _seamCount;      // loop seams crossed (diagnostic)

    // Decode-thread timeline state.
    double _loopBase;                // timeline offset for the current loop
    CMTime _clipFirstPTS;            // first sample PTS of the current reader session
    double _lastTimelinePTS;         // most recent frame's timeline time

    // Per-loop content census (decode thread accumulates; snapshot published at each seam).
    uint64_t _lastDecHash;           // content hash of the previous decoded frame
    uint32_t _loopFrames;            // frames decoded in the current loop
    uint32_t _loopDistinct;          // distinct-content frames in the current loop
    double _loopFirstClipSec;        // clip-relative time of this loop's first frame
    double _loopLastClipSec;         // clip-relative time of the most recent frame
    double _runStartClipSec;         // clip-relative start of the current identical-content run
    double _loopMaxRunSec, _loopMaxRunStartSec, _loopMaxRunEndSec;  // longest static run this loop
    os_unfair_lock _censusLock;      // guards the published snapshot below
    VCamLoopCensus _census;          // last completed loop (read by VCamCore for the rolling log)

    // Playback anchor (shared): playhead = (now - _startUptime) + _startPTS.
    BOOL _anchored;
    double _startUptime;
    double _startPTS;
}

- (instancetype)initWithPath:(NSString *)path {
    if ((self = [super init])) {
        _path = [path copy];
        _queue = dispatch_queue_create("com.vcamplus.msd.decoder", DISPATCH_QUEUE_SERIAL);
        _primeQueue = dispatch_queue_create("com.vcamplus.msd.prime", DISPATCH_QUEUE_SERIAL);
        _lock = OS_UNFAIR_LOCK_INIT;
        _readerLock = OS_UNFAIR_LOCK_INIT;
        _censusLock = OS_UNFAIR_LOCK_INIT;
        _frameInterval = kFrameInterval;
        _clipFirstPTS = kCMTimeInvalid;
    }
    return self;
}

- (void)dealloc { [self stop]; }

- (void)start {
    @synchronized(self) {
        if (_running) return;
        _running = YES;
    }
    dispatch_async(_queue, ^{ [self decodeLoop]; });
}

- (void)stop {
    @synchronized(self) {
        if (!_running) return;
        _running = NO;
    }
    [_reader cancelReading];
    _reader = nil; _output = nil;
    dispatch_sync(_primeQueue, ^{});   // let any in-flight background build finish touching _asset
    os_unfair_lock_lock(&_readerLock);
    [_nextReader cancelReading];
    _nextReader = nil; _nextOutput = nil; _priming = NO;
    os_unfair_lock_unlock(&_readerLock);
    _asset = nil; _track = nil;      // reload on next start (handles same-path replacement)
    _clipFirstPTS = kCMTimeInvalid;
    _loopBase = 0; _lastTimelinePTS = 0;
    _loopFrames = 0; _loopDistinct = 0; _loopMaxRunSec = 0; _lastDecHash = 0;

    os_unfair_lock_lock(&_lock);
    for (int i = 0; i < VP_RING; i++) {
        if (_ring[i].pb) { CFRelease(_ring[i].pb); _ring[i].pb = NULL; }
        _ring[i].t = 0; _ring[i].no = 0;
    }
    _head = 0; _count = 0; _frameCounter = 0;
    _anchored = NO; _startUptime = 0; _startPTS = 0;
    os_unfair_lock_unlock(&_lock);
}

- (void)setPath:(NSString *)path {
    BOOL wasRunning;
    @synchronized(self) { wasRunning = _running; }
    if (wasRunning) [self stop];
    @synchronized(self) { _path = [path copy]; }
    if (wasRunning) [self start];
}

// Build a fresh reader+output for the (cached) asset, already startReading from frame 0. An
// AVAssetReader is one-shot, so each loop needs a new one, but reusing the parsed asset + track
// keeps it cheap. Does NOT touch the timeline/clip origin -- the caller decides how to splice.
- (BOOL)buildReader:(AVAssetReader **)outReader output:(AVAssetReaderTrackOutput **)outOutput {
    if (!_asset) {
        _asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:_path]
                                     options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @NO}];
        NSArray *tracks = [_asset tracksWithMediaType:AVMediaTypeVideo];
        if (tracks.count == 0) { _asset = nil; return NO; }
        _track = tracks[0];
        float fps = _track.nominalFrameRate;
        _frameInterval = (fps > 1.0f && fps <= 120.0f) ? (1.0 / fps) : kFrameInterval;
    }

    NSError *err = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:_asset error:&err];
    if (!reader || err) { NSLog(@"[vcam-msd] AVAssetReader create failed: %@", err); return NO; }
    NSDictionary *settings = @{
        (NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
        (NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };
    AVAssetReaderTrackOutput *output = [[AVAssetReaderTrackOutput alloc] initWithTrack:_track outputSettings:settings];
    output.alwaysCopiesSampleData = NO;
    if (![reader canAddOutput:output]) return NO;
    [reader addOutput:output];
    if (![reader startReading]) {
        NSLog(@"[vcam-msd] AVAssetReader startReading failed: %@", reader.error);
        return NO;
    }
    *outReader = reader; *outOutput = output;
    return YES;
}

// Cold open of the active reader; its first sample (re)defines the clip origin for the timeline.
- (BOOL)openReader {
    AVAssetReader *r = nil; AVAssetReaderTrackOutput *o = nil;
    if (![self buildReader:&r output:&o]) return NO;
    _reader = r; _output = o;
    _clipFirstPTS = kCMTimeInvalid;   // first frame of this reader session defines the clip origin
    return YES;
}

// Pre-build the next loop's reader on a BACKGROUND queue so the EOF swap is instant AND nothing
// blocks the decode thread. The expensive part -- alloc + startReading + the decoder warming its
// internal output queue -- is what used to stall the decode thread (whether at reopen-after-EOF or
// at prime-after-swap); either way the ring (~0.5s) and lead (0.12s) are smaller than that
// ~0.1-0.4s build, so the playhead caught the newest frame and the render pump repeated it for a
// burst. Building off-thread, well before the seam, removes that entirely: by EOF the reader is
// alloc'd, started, and its first sample already decoded, so swap + first copyNextSampleBuffer are
// both instant and the decode thread never pauses producing frames.
- (void)primeNextReader {
    os_unfair_lock_lock(&_readerLock);
    BOOL skip = (_nextReader != nil) || _priming;
    if (!skip) _priming = YES;
    os_unfair_lock_unlock(&_readerLock);
    if (skip) return;

    dispatch_async(_primeQueue, ^{
        BOOL running; @synchronized(self) { running = self->_running; }
        AVAssetReader *r = nil; AVAssetReaderTrackOutput *o = nil;
        BOOL ok = running ? [self buildReader:&r output:&o] : NO;
        os_unfair_lock_lock(&self->_readerLock);
        if (ok && self->_running) { self->_nextReader = r; self->_nextOutput = o; }
        else if (r) { [r cancelReading]; }     // stopped mid-build -> discard
        self->_priming = NO;
        os_unfair_lock_unlock(&self->_readerLock);
    });
}

// Append a decoded frame (retained) to the ring, releasing whatever old frame it overwrites.
- (void)pushFrame:(CVPixelBufferRef)pb time:(double)t {
    os_unfair_lock_lock(&_lock);
    VPFrame *slot = &_ring[_head];
    if (slot->pb) CFRelease(slot->pb);
    CFRetain(pb);
    slot->pb = pb; slot->t = t; slot->no = ++_frameCounter;
    _head = (_head + 1) % VP_RING;
    if (_count < VP_RING) _count++;
    os_unfair_lock_unlock(&_lock);
    atomic_fetch_add_explicit(&_decodeCount, 1, memory_order_relaxed);
}

// Caller holds _lock. Returns the ring index whose frame should be shown at `now`, or -1 if empty.
// Anchors playback on first use, and re-anchors if the decoder has fallen far behind (underrun).
- (int)selectIndexLocked:(double)now {
    if (_count == 0) return -1;
    int tail = (_head - _count + VP_RING) % VP_RING;

    if (!_anchored) { _anchored = YES; _startUptime = now; _startPTS = _ring[tail].t; }
    double playhead = (now - _startUptime) + _startPTS;

    int newest = (_head - 1 + VP_RING) % VP_RING;
    if (playhead > _ring[newest].t + 0.5) {          // decoder underran badly -> resync to newest
        _startUptime = now; _startPTS = _ring[newest].t;
        atomic_fetch_add_explicit(&_underrunCount, 1, memory_order_relaxed);
        return newest;
    }
    // Frames are in increasing time order from tail..newest; pick the latest with t <= playhead.
    int best = tail;
    for (int i = 0; i < _count; i++) {
        int idx = (tail + i) % VP_RING;
        if (_ring[idx].t <= playhead) best = idx; else break;
    }
    return best;
}

- (CVPixelBufferRef)latestFrameRetained {
    double now = NSProcessInfo.processInfo.systemUptime;
    os_unfair_lock_lock(&_lock);
    int idx = [self selectIndexLocked:now];
    CVPixelBufferRef pb = (idx >= 0) ? _ring[idx].pb : NULL;
    if (pb) CFRetain(pb);
    os_unfair_lock_unlock(&_lock);
    return pb;
}

- (uint64_t)latestFrameID {
    double now = NSProcessInfo.processInfo.systemUptime;
    os_unfair_lock_lock(&_lock);
    int idx = [self selectIndexLocked:now];
    uint64_t no = (idx >= 0) ? _ring[idx].no : 0;
    os_unfair_lock_unlock(&_lock);
    return no;
}

// Caller holds _lock. Pure selection for an absolute target time: the latest frame with t <=
// playhead, clamped to the newest decoded frame. Unlike selectIndexLocked it neither anchors nor
// resyncs -- used to look a little ahead of the real playhead without disturbing the anchor.
- (int)indexForPlayheadLocked:(double)playhead {
    if (_count == 0) return -1;
    int tail = (_head - _count + VP_RING) % VP_RING;
    int newest = (_head - 1 + VP_RING) % VP_RING;
    if (playhead >= _ring[newest].t) return newest;   // target beyond what's decoded -> newest
    int best = tail;
    for (int i = 0; i < _count; i++) {
        int idx = (tail + i) % VP_RING;
        if (_ring[idx].t <= playhead) best = idx; else break;
    }
    return best;
}

// Timeline-accurate pull for the render pump: the frame for (playhead + lead), plus its timeline
// time + number, atomically. Rendering a little AHEAD of the real playhead means the frame each
// camera emit will ask for is already in the downstream ready-ring before the emit arrives -- so
// an early (jittered) emit no longer has to repeat the previous frame. `lead` adds no display
// latency: the emit still selects by its own playhead, this only changes readiness. lead<=0 gives
// exactly the current-playhead frame.
- (CVPixelBufferRef)copyFrameAhead:(double)lead no:(uint64_t *)outNo time:(double *)outT {
    double now = NSProcessInfo.processInfo.systemUptime;
    os_unfair_lock_lock(&_lock);
    int idx = [self selectIndexLocked:now];              // anchors + resyncs on the true playhead
    if (idx >= 0 && lead > 0.0) {
        double target = (now - _startUptime) + _startPTS + lead;
        int ahead = [self indexForPlayheadLocked:target];
        if (ahead >= 0) idx = ahead;
    }
    CVPixelBufferRef pb = NULL; uint64_t no = 0; double t = 0.0;
    if (idx >= 0) { pb = _ring[idx].pb; no = _ring[idx].no; t = _ring[idx].t; if (pb) CFRetain(pb); }
    os_unfair_lock_unlock(&_lock);
    if (outNo) *outNo = no;
    if (outT)  *outT  = t;
    return pb;
}

// The playhead on the same monotonic timeline the ring frames are tagged with. Negative until
// playback has anchored (first selection), so the emit path falls back to the newest frame.
- (double)currentPlayhead {
    double now = NSProcessInfo.processInfo.systemUptime;
    os_unfair_lock_lock(&_lock);
    double ph = _anchored ? (now - _startUptime) + _startPTS : -1.0;
    os_unfair_lock_unlock(&_lock);
    return ph;
}

// Diagnostics: true decode throughput, ring occupancy, and underrun count. These separate "decoder
// can't fill the ring" (decodeCount/sec < source fps) from "content not advancing for another reason".
- (uint64_t)decodeCount   { return atomic_load_explicit(&_decodeCount, memory_order_relaxed); }
- (uint64_t)underrunCount { return atomic_load_explicit(&_underrunCount, memory_order_relaxed); }
- (uint64_t)seamCount     { return atomic_load_explicit(&_seamCount, memory_order_relaxed); }
- (int)ringFill { os_unfair_lock_lock(&_lock); int c = _count; os_unfair_lock_unlock(&_lock); return c; }

- (VCamLoopCensus)lastLoopCensus {
    os_unfair_lock_lock(&_censusLock);
    VCamLoopCensus c = _census;
    os_unfair_lock_unlock(&_censusLock);
    return c;
}

// Fold one decoded frame into the current loop's content census (decode thread only). Tracks how
// many frames carry NEW content vs repeat the previous frame's pixels, and the span of the longest
// identical-content run -- so a clip whose tail (or any segment) holds still shows up precisely.
- (void)censusFrame:(CVPixelBufferRef)pb clipSec:(double)clipSec {
    uint64_t hsh = vp_cheapFrameHash(pb);
    if (_loopFrames == 0) {                   // first frame of a fresh loop
        _loopFirstClipSec = clipSec;
        _runStartClipSec = clipSec;
        _loopDistinct = 1;
        _loopMaxRunSec = 0; _loopMaxRunStartSec = clipSec; _loopMaxRunEndSec = clipSec;
    } else if (hsh != _lastDecHash) {         // content changed -> the previous identical run ended
        double runLen = _loopLastClipSec - _runStartClipSec;
        if (runLen > _loopMaxRunSec) {
            _loopMaxRunSec = runLen; _loopMaxRunStartSec = _runStartClipSec; _loopMaxRunEndSec = _loopLastClipSec;
        }
        _runStartClipSec = clipSec;
        _loopDistinct++;
    }
    _lastDecHash = hsh;
    _loopLastClipSec = clipSec;
    _loopFrames++;
}

// Close out the loop that just hit EOF and publish its census for the rolling log. The run that
// reaches the final frame is the clip's TAIL run -- the loop-restart dupe source.
- (void)finalizeLoopCensus {
    if (_loopFrames == 0) return;
    double tailRun = _loopLastClipSec - _runStartClipSec;   // run that includes the clip's last frame
    if (tailRun > _loopMaxRunSec) {
        _loopMaxRunSec = tailRun; _loopMaxRunStartSec = _runStartClipSec; _loopMaxRunEndSec = _loopLastClipSec;
    }
    VCamLoopCensus c;
    c.frames         = _loopFrames;
    c.distinct       = _loopDistinct;
    c.durSec         = (_loopLastClipSec - _loopFirstClipSec) + _frameInterval;
    c.maxRunSec      = _loopMaxRunSec;
    c.maxRunStartSec = _loopMaxRunStartSec;
    c.maxRunEndSec   = _loopMaxRunEndSec;
    c.tailRunSec     = tailRun;
    os_unfair_lock_lock(&_censusLock);
    c.seq = _census.seq + 1;
    _census = c;
    os_unfair_lock_unlock(&_censusLock);
    _loopFrames = 0; _loopDistinct = 0; _loopMaxRunSec = 0;  // reset accumulators for the next loop
}

// Read the shared anchor (set by the consumer on first use). Returns NO until playback has started.
- (BOOL)anchorUptime:(double *)u pts:(double *)p {
    os_unfair_lock_lock(&_lock);
    BOOL a = _anchored; double uu = _startUptime, pp = _startPTS;
    os_unfair_lock_unlock(&_lock);
    if (a) { *u = uu; *p = pp; }
    return a;
}

- (void)decodeLoop {
    NSLog(@"[vcam-msd] decoder loop starting (path=%@)", _path);
    while (1) {
        BOOL running; @synchronized(self) { running = _running; }
        if (!running) break;

        @autoreleasepool {
            if (!_reader || _reader.status != AVAssetReaderStatusReading) {
                _reader = nil; _output = nil;
                if (![self openReader]) { [NSThread sleepForTimeInterval:0.5]; continue; }
            }
            [self primeNextReader];   // keep the following loop's reader ready before this one ends

            // Don't race through the file before playback has anchored: once the ring is full,
            // wait for the consumer to start (which sets the anchor) so we decode in step with it.
            double au, ap;
            if (![self anchorUptime:&au pts:&ap]) {
                BOOL full; os_unfair_lock_lock(&_lock); full = (_count >= VP_RING); os_unfair_lock_unlock(&_lock);
                if (full) { [NSThread sleepForTimeInterval:0.005]; continue; }
            }

            CMSampleBufferRef sb = [_output copyNextSampleBuffer];
            if (!sb) {                                   // EOF: continue the timeline into next loop
                [self finalizeLoopCensus];               // publish this loop's content census
                _loopBase = _lastTimelinePTS + _frameInterval;
                [_reader cancelReading]; _reader = nil; _output = nil;
                atomic_fetch_add_explicit(&_seamCount, 1, memory_order_relaxed);
                os_unfair_lock_lock(&_readerLock);
                AVAssetReader *nr = _nextReader; AVAssetReaderTrackOutput *nout = _nextOutput;
                _nextReader = nil; _nextOutput = nil;
                os_unfair_lock_unlock(&_readerLock);
                if (nr) {                                // instant swap -> no decode stall at the seam
                    _reader = nr; _output = nout;
                    _clipFirstPTS = kCMTimeInvalid;      // its first sample re-defines the clip origin
                }
                [self primeNextReader];                  // (async) prepare the loop after this one
                continue;                                // no primed reader -> top of loop cold-opens
            }

            CMTime pts = CMSampleBufferGetPresentationTimeStamp(sb);
            double framePTS = CMTIME_IS_VALID(pts) ? CMTimeGetSeconds(pts) : _lastTimelinePTS + _frameInterval;
            if (!CMTIME_IS_VALID(_clipFirstPTS)) _clipFirstPTS = CMTIME_IS_VALID(pts) ? pts : kCMTimeZero;
            double clipOrigin = CMTimeGetSeconds(_clipFirstPTS);
            double timeline = _loopBase + (framePTS - clipOrigin);
            if (timeline < _lastTimelinePTS) timeline = _lastTimelinePTS + _frameInterval;  // guard
            _lastTimelinePTS = timeline;

            CVImageBufferRef pb = CMSampleBufferGetImageBuffer(sb);
            if (pb) {
                [self pushFrame:pb time:timeline];
                [self censusFrame:pb clipSec:(framePTS - clipOrigin)];
            }
            CFRelease(sb);

            // Pace production to stay ~kLeadSeconds ahead of the playhead (once anchored). Keeps the
            // ring populated around the playhead without reading the whole file at once.
            if ([self anchorUptime:&au pts:&ap]) {
                double target = au + (timeline - ap) - kLeadSeconds;
                double now = NSProcessInfo.processInfo.systemUptime;
                double delay = target - now;
                if (delay > 0) [NSThread sleepForTimeInterval:delay];
            }
        }
    }
    NSLog(@"[vcam-msd] decoder loop exiting");
}

@end
