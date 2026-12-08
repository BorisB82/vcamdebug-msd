// Interface for the background video source: init with path, start/stop, latestFrameRetained
// (CF_RETURNS_RETAINED), and a monotonic latestFrameID used to invalidate downstream caches.

#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import "VCamFrameSource.h"

NS_ASSUME_NONNULL_BEGIN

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

@end

NS_ASSUME_NONNULL_END
