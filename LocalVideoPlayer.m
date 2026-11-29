// Background AVAssetReader loop decoding the source mp4 to 32BGRA; publishes the latest
// CVPixelBuffer (retained) and a monotonic frame id under an os_unfair_lock. Each frame is paced to
// its own presentation timestamp (so constant, variable and fractional frame rates all play at the
// media's true timing). The AVURLAsset is cached and reused across loops; only the one-shot
// AVAssetReader is recreated at EOF, so re-looping doesn't re-parse the file (no per-loop hitch).
// Does not apply the track preferredTransform, so frames are produced in stored pixel orientation.

#import "LocalVideoPlayer.h"
#import <AVFoundation/AVFoundation.h>
#import <os/lock.h>
#import <stdatomic.h>

static const NSTimeInterval kFrameInterval = 1.0 / 30.0;

@implementation LocalVideoPlayer {
    NSString *_path;
    dispatch_queue_t _queue;
    os_unfair_lock _frameLock;
    CVPixelBufferRef _latestFrame;
    _Atomic uint64_t _frameID;
    BOOL _running;
    AVAssetReader *_reader;
    AVAssetReaderTrackOutput *_output;
    AVURLAsset *_asset;              // cached across loops so re-looping doesn't re-parse the file
    AVAssetTrack *_track;            // the video track of _asset
    NSTimeInterval _frameInterval;   // fixed-cadence fallback = 1/source-fps (used only w/o PTS)
    CMTime _firstPTS;                // presentation time of this reader session's first frame
    NSTimeInterval _anchorUptime;    // wall-clock uptime that _firstPTS maps to
}

- (instancetype)initWithPath:(NSString *)path {
    if ((self = [super init])) {
        _path = [path copy];
        _queue = dispatch_queue_create("com.vcamplus.msd.decoder", DISPATCH_QUEUE_SERIAL);
        _frameLock = OS_UNFAIR_LOCK_INIT;
        _frameInterval = kFrameInterval;
        _firstPTS = kCMTimeInvalid;
    }
    return self;
}

- (void)dealloc {
    [self stop];
}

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
    _reader = nil;
    _output = nil;
    _asset = nil;                 // reload the asset on next start (handles same-path replacement)
    _track = nil;
    _firstPTS = kCMTimeInvalid;
    os_unfair_lock_lock(&_frameLock);
    if (_latestFrame) { CFRelease(_latestFrame); _latestFrame = NULL; }
    os_unfair_lock_unlock(&_frameLock);
}

- (void)setPath:(NSString *)path {
    BOOL wasRunning;
    @synchronized(self) { wasRunning = _running; }
    if (wasRunning) [self stop];
    @synchronized(self) { _path = [path copy]; }
    if (wasRunning) [self start];
}

- (CVPixelBufferRef)latestFrameRetained {
    os_unfair_lock_lock(&_frameLock);
    CVPixelBufferRef pb = _latestFrame;
    if (pb) CFRetain(pb);
    os_unfair_lock_unlock(&_frameLock);
    return pb;
}

- (uint64_t)latestFrameID {
    return atomic_load_explicit(&_frameID, memory_order_relaxed);
}

- (BOOL)openReader {
    // Parse the container only once; reuse the asset + track across loops. An AVAssetReader is
    // one-shot (can't seek back), so looping still needs a fresh reader — but recreating only the
    // reader is far cheaper than rebuilding the AVURLAsset, which is what caused the per-loop hitch.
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
    _reader = [[AVAssetReader alloc] initWithAsset:_asset error:&err];
    if (!_reader || err) {
        NSLog(@"[vcam-msd] AVAssetReader create failed: %@", err);
        return NO;
    }
    NSDictionary *settings = @{
        (NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };
    _output = [[AVAssetReaderTrackOutput alloc] initWithTrack:_track outputSettings:settings];
    _output.alwaysCopiesSampleData = NO;
    if (![_reader canAddOutput:_output]) return NO;
    [_reader addOutput:_output];
    if (![_reader startReading]) {
        NSLog(@"[vcam-msd] AVAssetReader startReading failed: %@", _reader.error);
        return NO;
    }
    // New reader session: re-anchor PTS-based pacing. The first decoded frame presents now and
    // every later frame is paced to its own presentation time relative to it.
    _firstPTS = kCMTimeInvalid;
    _anchorUptime = NSProcessInfo.processInfo.systemUptime;
    return YES;
}

- (void)decodeLoop {
    NSLog(@"[vcam-msd] decoder loop starting (path=%@)", _path);
    while (1) {
        BOOL running;
        @synchronized(self) { running = _running; }
        if (!running) break;

        @autoreleasepool {
            if (!_reader || _reader.status != AVAssetReaderStatusReading) {
                _reader = nil; _output = nil;
                if (![self openReader]) { [NSThread sleepForTimeInterval:0.5]; continue; }
            }

            CMSampleBufferRef sb = [_output copyNextSampleBuffer];
            if (!sb) {                       // EOF (or error): loop. openReader reuses the asset.
                [_reader cancelReading];
                _reader = nil; _output = nil;
                continue;
            }

            // Pace each frame to its own presentation timestamp, so playback matches the media's
            // real timing — constant, variable, or fractional frame rate alike. Sleep BEFORE
            // publishing so the frame becomes visible at its presentation time.
            CMTime pts = CMSampleBufferGetPresentationTimeStamp(sb);
            if (CMTIME_IS_VALID(pts)) {
                if (!CMTIME_IS_VALID(_firstPTS)) {
                    _firstPTS = pts;                                     // first frame: present now
                    _anchorUptime = NSProcessInfo.processInfo.systemUptime;
                }
                NSTimeInterval mediaElapsed = CMTimeGetSeconds(CMTimeSubtract(pts, _firstPTS));
                if (mediaElapsed < 0) mediaElapsed = 0;
                NSTimeInterval now   = NSProcessInfo.processInfo.systemUptime;
                NSTimeInterval delay = (_anchorUptime + mediaElapsed) - now;
                if (delay > 0)         [NSThread sleepForTimeInterval:delay];
                else if (delay < -0.5) _anchorUptime = now - mediaElapsed;  // fell behind: re-anchor
            } else {
                [NSThread sleepForTimeInterval:_frameInterval];          // no PTS: fixed fallback
            }

            CVImageBufferRef pb = CMSampleBufferGetImageBuffer(sb);
            if (pb) {
                CFRetain(pb);
                os_unfair_lock_lock(&_frameLock);
                CVPixelBufferRef old = _latestFrame;
                _latestFrame = pb;
                atomic_fetch_add_explicit(&_frameID, 1, memory_order_relaxed);
                os_unfair_lock_unlock(&_frameLock);
                if (old) CFRelease(old);
            }
            CFRelease(sb);
        }
    }
    NSLog(@"[vcam-msd] decoder loop exiting");
}

@end
