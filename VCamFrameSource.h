// A frame source that VCamCore can pull replacement frames from, independent of origin
// (local mp4 decode, or NDI frames arriving via shared memory). replaceInPlace: only needs
// a latest CVPixelBuffer + a monotonic frame id.

#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>

NS_ASSUME_NONNULL_BEGIN

@protocol VCamFrameSource <NSObject>
- (void)start;
- (void)stop;
- (nullable CVPixelBufferRef)latestFrameRetained CF_RETURNS_RETAINED;
- (uint64_t)latestFrameID;   // 0 means "no frame available"

// Timeline-accurate pull for the render pump: the frame for (current playhead + lead), plus its
// monotonic timeline time (seconds) and frame number, in one locked read. The render pump renders
// slightly ahead so the frame each emit needs is ready before it asks; the emit path still selects
// by its own playhead. lead<=0 gives the current-playhead frame. (Live sources ignore lead.)
- (nullable CVPixelBufferRef)copyFrameAhead:(double)lead no:(uint64_t *)outNo time:(double *)outT CF_RETURNS_RETAINED;

// The current playback playhead on the same timeline (seconds), or a negative value if the
// source has no playhead (e.g. live NDI) -> the emit path then uses the newest rendered frame.
- (double)currentPlayhead;
@end

NS_ASSUME_NONNULL_END
