// Interface for the cached pixel-transfer pipeline: transferFrom:srcID:into: plus VT/cache timing
// accessors.

#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>

NS_ASSUME_NONNULL_BEGIN

@interface GPUImageProcessor : NSObject

// Background thread: GPU-render a new source frame into the ready-ring for every destination
// geometry the emit path has asked for, tagging it with its timeline time `t`. Heavy (~GPU time);
// must NOT be called on the emit thread.
- (void)renderSource:(CVPixelBufferRef)src srcID:(uint64_t)srcID time:(double)t;

// Emit thread: register the destination geometry and copy the rendered frame whose timeline time
// is <= playhead (the newest if playhead < 0) into it. Selecting by the emit's own playhead -- not
// "whatever was published last" -- removes the producer/consumer phase-beat. Cheap (a memcpy);
// returns NO if nothing is rendered yet for this geometry (caller passes the real camera through).
- (BOOL)copyFrameForPlayhead:(double)playhead into:(CVPixelBufferRef)dst;

// Rotation applied during the render, in degrees clockwise: 0, 90, 180, or 270.
- (void)setRotationDegrees:(int)degrees;

// Diagnostic: per-geometry emit/render counts (which buffer sizes the pipeline emits).
- (NSString *)geometryReport;
- (nullable NSString *)liveGeometryRatesLine;  // per-geometry per-second rates for the rolling log

- (uint64_t)vtCallCount;
- (uint64_t)vtTotalNs;
- (uint64_t)vtMaxNs;
- (uint64_t)cacheHitCount;
- (uint64_t)cacheRebuildCount;
- (uint64_t)cacheRebuildTotalNs;
- (int)lastFailStatus;   // last non-noErr VTPixelTransfer status (0 = none)

- (uint64_t)vtOkTotal;   // renders via the fast VT path
- (uint64_t)ciTotal;     // renders via the slow CoreImage fallback
- (uint64_t)emitDistinctTotal;  // distinct src frames actually delivered to emits (all geometries)
- (uint64_t)srcContentDistinct; // distinct-by-CONTENT source frames (clip-duplicate detector)
- (int)rotationDegrees;  // current rotation applied to renders

@end

NS_ASSUME_NONNULL_END
