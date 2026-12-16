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

// Media transform applied during the render. zoom: 1.0 = crop-to-fill (default); <1 shrinks the
// media so empty margins show the background; >1 crops in further. panX/panY in [-1,1] shift the
// media's center by up to half a frame (+x right, +y up). Identity (zoom 1, pan 0) keeps the fast
// VT path; any non-identity value routes through CoreImage (like rotation).
- (void)setTransformZoom:(double)zoom panX:(double)panX panY:(double)panY;
- (double)zoom;
- (double)panX;
- (double)panY;

// Incremental controls for the floating HUD (each button press nudges one step, clamped).
- (void)nudgeZoom:(double)delta;
- (void)nudgePanX:(double)dx panY:(double)dy;
- (void)resetTransform;

// Fill shown in the margins when zoomed out (zoom<1). nil/empty = black. Otherwise an image file
// loaded once and scaled to cover the frame.
- (void)setBackgroundImagePath:(nullable NSString *)path;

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
