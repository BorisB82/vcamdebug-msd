// Interface for the background video source: init with path, start/stop, latestFrameRetained
// (CF_RETURNS_RETAINED), and a monotonic latestFrameID used to invalidate downstream caches.

#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import "VCamFrameSource.h"

NS_ASSUME_NONNULL_BEGIN

// Per-loop content census (diagnostic). Filled once per completed loop by the decode thread, which
// content-hashes every decoded frame. Reveals whether the clip ITSELF carries duplicate-content
// frames (different frame numbers, identical pixels) and exactly where in the clip they sit -- the
// one thing the number-based counters (decodeFps/contentFps) structurally cannot see.
typedef struct {
    uint64_t seq;             // increments each completed loop; 0 = no census yet
    uint32_t frames;          // frames decoded this loop (clip length in frames)
    uint32_t distinct;        // distinct-by-CONTENT frames this loop (<= frames)
    double   durSec;          // clip-relative span of this loop (approx clip duration)
    double   maxRunSec;       // longest run of identical-content frames in this loop
    double   maxRunStartSec;  // clip-relative start of that longest static run
    double   maxRunEndSec;    // clip-relative end of that longest static run
    double   tailRunSec;      // identical-content run that reaches the clip's final frame (0 if none)
} VCamLoopCensus;

@interface LocalVideoPlayer : NSObject <VCamFrameSource>

- (instancetype)initWithPath:(NSString *)path;

- (void)start;
- (void)stop;

// Swap the source clip at runtime. If currently running, restarts the decode loop on the new path.
- (void)setPath:(NSString *)path;

- (nullable CVPixelBufferRef)latestFrameRetained CF_RETURNS_RETAINED;

- (uint64_t)latestFrameID;

// Diagnostics for the decode-ahead ring (see .m).
- (uint64_t)decodeCount;    // frames decoded + pushed since start (true decode throughput)
- (uint64_t)underrunCount;  // times the playhead outran the newest decoded frame
- (int)ringFill;            // frames currently buffered (0..ring size)
- (uint64_t)seamCount;      // loop seams crossed (EOF -> next loop); instant-swap when primed
- (VCamLoopCensus)lastLoopCensus;  // snapshot of the most recently completed loop (see struct above)

@end

NS_ASSUME_NONNULL_END
