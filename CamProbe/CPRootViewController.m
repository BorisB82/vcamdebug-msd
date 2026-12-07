// Cam Probe — opens the camera as an ordinary consumer and measures the cadence of the frames it
// actually receives. When vcamdebug is injecting (at mediaserverd, below every consumer), this app
// sees the injected feed, so its numbers are the ground truth for the stutter we've been chasing.
//
// Headline is CONTENT fps — distinct images/sec, found by hashing each frame's pixels — shown next
// to DELIVERY fps (buffers/sec). When content << delivery, the camera is handing out fresh buffers
// at 30fps but the image inside only changes ~15x/sec: the stutter is in the injected content's
// advance rate, not frame delivery. Plus an inter-frame sparkline, dropped/dup counters, and
// geometry/format changes. Everything is appended ~1/sec to the app's Documents (Files → On My
// iPhone → CamProbe, and the Share button).
//
// This is a NORMAL sandboxed app on purpose: a no-container/platform app bypasses TCC, which makes
// authorizationStatus report "authorized" while mediaserverd silently refuses to stream frames to a
// client it can't attribute (symptom: the capture delegate never fires, frames stay 0). Sandboxed =
// a real camera grant = real frames.

#import "CPRootViewController.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <os/lock.h>
#import <math.h>
#import <stdlib.h>
#import <limits.h>
#import <string.h>

#define CP_RING 180   // ~6s at 30fps: feeds the sparkline + windowed fps/jitter

static NSString *FourCCStr(OSType f) {
    if (!f) return @"—";
    char c[5] = { (char)(f>>24), (char)(f>>16), (char)(f>>8), (char)f, 0 };
    for (int i = 0; i < 4; i++) if (c[i] < 32 || c[i] > 126) return [NSString stringWithFormat:@"0x%08x", f];
    return [NSString stringWithUTF8String:c];
}

// Cheap content fingerprint: FNV-1a over ~8 evenly spaced rows of plane 0 (luma for YUV, BGRA for
// BGRA), ~64 samples/row. Identical consecutive hashes = the SAME image was delivered twice, i.e.
// the content did not advance even though a fresh buffer arrived. This is what separates "delivered
// fps" (buffers/sec) from "content fps" (distinct images/sec) — the thing that actually looks like
// stutter. (A real camera's sensor noise makes every frame differ, so its content fps == delivered.)
static uint64_t HashPixelBuffer(CVPixelBufferRef pb) {
    if (!pb) return 0;
    if (CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return 0;
    const uint8_t *base; size_t bpr, hgt;
    if (CVPixelBufferIsPlanar(pb)) {
        base = CVPixelBufferGetBaseAddressOfPlane(pb, 0);
        bpr  = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
        hgt  = CVPixelBufferGetHeightOfPlane(pb, 0);
    } else {
        base = CVPixelBufferGetBaseAddress(pb);
        bpr  = CVPixelBufferGetBytesPerRow(pb);
        hgt  = CVPixelBufferGetHeight(pb);
    }
    uint64_t h = 1469598103934665603ULL;   // FNV-1a offset
    if (base && bpr && hgt) {
        const int rows = 8;
        size_t step = bpr > 64 ? bpr / 64 : 1;
        for (int r = 0; r < rows; r++) {
            size_t y = (size_t)((double)r / rows * hgt); if (y >= hgt) y = hgt - 1;
            const uint8_t *row = base + y * bpr;
            for (size_t x = 0; x < bpr; x += step) { h ^= row[x]; h *= 1099511628211ULL; }
        }
    }
    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    return h;
}

#pragma mark - preview view (its layer IS the capture preview)

@interface CPPreviewView : UIView
@property (nonatomic, readonly) AVCaptureVideoPreviewLayer *previewLayer;
@end
@implementation CPPreviewView
+ (Class)layerClass { return AVCaptureVideoPreviewLayer.class; }
- (AVCaptureVideoPreviewLayer *)previewLayer { return (AVCaptureVideoPreviewLayer *)self.layer; }
@end

#pragma mark - sparkline

@interface CPSparkline : UIView {
    double _s[CP_RING]; int _n; double _maxMs; double _expMs;
}
- (void)setSamples:(const double *)ms count:(int)n maxMs:(double)maxMs expectedMs:(double)exp;
@end
@implementation CPSparkline
- (instancetype)initWithFrame:(CGRect)f {
    if ((self = [super initWithFrame:f])) { self.backgroundColor = [UIColor.secondarySystemBackgroundColor colorWithAlphaComponent:1]; self.layer.cornerRadius = 8; }
    return self;
}
- (void)setSamples:(const double *)ms count:(int)n maxMs:(double)maxMs expectedMs:(double)exp {
    n = n > CP_RING ? CP_RING : n;
    for (int i = 0; i < n; i++) _s[i] = ms[i];
    _n = n; _maxMs = maxMs < 1 ? 1 : maxMs; _expMs = exp;
    [self setNeedsDisplay];
}
- (void)drawRect:(CGRect)rect {
    CGContextRef g = UIGraphicsGetCurrentContext();
    CGFloat w = rect.size.width, h = rect.size.height;
    double top = _maxMs * 1.1;
    // expected-interval baseline (green)
    if (_expMs > 0 && _expMs < top) {
        CGFloat y = h - (CGFloat)(_expMs / top) * h;
        CGContextSetStrokeColorWithColor(g, [UIColor.systemGreenColor colorWithAlphaComponent:0.6].CGColor);
        CGContextSetLineWidth(g, 1);
        CGContextMoveToPoint(g, 0, y); CGContextAddLineToPoint(g, w, y); CGContextStrokePath(g);
    }
    if (_n < 2) return;
    CGFloat bw = w / (CGFloat)CP_RING;
    for (int i = 0; i < _n; i++) {
        double v = _s[i]; if (v < 0) v = 0; if (v > top) v = top;
        CGFloat bh = (CGFloat)(v / top) * h;
        CGFloat x = i * bw;
        BOOL hitch = (_expMs > 0 && _s[i] > _expMs * 1.5);
        CGContextSetFillColorWithColor(g, hitch ? UIColor.systemRedColor.CGColor
                                                : [UIColor.systemBlueColor colorWithAlphaComponent:0.8].CGColor);
        CGContextFillRect(g, CGRectMake(x, h - bh, bw > 1 ? bw - 0.5 : bw, bh));
    }
}
@end

#pragma mark - metrics (guarded by _lock)

typedef struct {
    uint64_t frames, dups, drops, stutters, freezes, geomChanges;
    double lastNow, lastPTS;
    int w, h; OSType fmt;
    BOOL geomDirty;
    double expectedMs;
    double recent[CP_RING]; uint8_t recentDistinct[CP_RING]; int rHead, rCount;
    uint64_t lastHash, contentFrames;   // contentFrames = buffers whose image differed from the last
    double sessionStart;
} CPMetrics;

#pragma mark - view controller

@interface CPRootViewController () <AVCaptureVideoDataOutputSampleBufferDelegate>
@end

@implementation CPRootViewController {
    AVCaptureSession *_session;
    AVCaptureDevice *_device;
    AVCaptureDeviceInput *_input;
    AVCaptureVideoDataOutput *_output;
    dispatch_queue_t _camQueue;

    NSArray<AVCaptureDeviceFormat *> *_formats;   // sorted, selectable
    NSInteger _formatIdx;
    OSType _pixFmt;                                // BGRA / 420v / 420f
    int _targetFps;                               // 30 / 60

    os_unfair_lock _lock;
    CPMetrics _m;

    // UI
    CPPreviewView *_preview;
    CPSparkline *_spark;
    UILabel *_fpsLabel, *_statLabel, *_fmtLabel;
    UIButton *_formatButton;
    UISegmentedControl *_pixSeg, *_fpsSeg;
    UIButton *_startButton;
    NSTimer *_uiTimer;
    double _lastLogTime;
    NSMutableArray<NSString *> *_log;
    NSString *_logPath;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Cam Probe";
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    _lock = OS_UNFAIR_LOCK_INIT;
    _camQueue = dispatch_queue_create("com.borisb.camprobe.cam", DISPATCH_QUEUE_SERIAL);
    _pixFmt = kCVPixelFormatType_32BGRA;
    _targetFps = 30;
    _log = [NSMutableArray array];
    _logPath = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject
                    stringByAppendingPathComponent:@"camprobe_log.txt"];

    [self buildUI];

    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAction
                                                      target:self action:@selector(shareLog)];
    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"Reset" style:UIBarButtonItemStylePlain
                                        target:self action:@selector(resetMetrics)];

    [self requestCameraThen:^{ [self setupSession]; }];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [_session stopRunning]; [_uiTimer invalidate];
}

#pragma mark UI

- (void)buildUI {
    _preview = [CPPreviewView new];
    _preview.previewLayer.videoGravity = AVLayerVideoGravityResizeAspect;
    _preview.backgroundColor = UIColor.blackColor;
    _preview.layer.cornerRadius = 8; _preview.clipsToBounds = YES;

    _fpsLabel = [UILabel new];
    _fpsLabel.font = [UIFont monospacedDigitSystemFontOfSize:44 weight:UIFontWeightBold];
    _fpsLabel.textAlignment = NSTextAlignmentCenter;
    _fpsLabel.text = @"—";

    _statLabel = [UILabel new];
    _statLabel.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    _statLabel.numberOfLines = 0;
    _statLabel.textColor = UIColor.secondaryLabelColor;

    _fmtLabel = [UILabel new];
    _fmtLabel.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightSemibold];
    _fmtLabel.textAlignment = NSTextAlignmentCenter;
    _fmtLabel.textColor = UIColor.labelColor;

    _spark = [CPSparkline new];

    _formatButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_formatButton setTitle:@"Resolution…" forState:UIControlStateNormal];
    [_formatButton addTarget:self action:@selector(pickFormat) forControlEvents:UIControlEventTouchUpInside];
    _formatButton.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];

    _pixSeg = [[UISegmentedControl alloc] initWithItems:@[@"BGRA", @"420v", @"420f"]];
    _pixSeg.selectedSegmentIndex = 0;
    [_pixSeg addTarget:self action:@selector(pixChanged) forControlEvents:UIControlEventValueChanged];

    _fpsSeg = [[UISegmentedControl alloc] initWithItems:@[@"30 fps", @"60 fps"]];
    _fpsSeg.selectedSegmentIndex = 0;
    [_fpsSeg addTarget:self action:@selector(fpsChanged) forControlEvents:UIControlEventValueChanged];

    _startButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_startButton setTitle:@"Stop" forState:UIControlStateNormal];
    [_startButton addTarget:self action:@selector(toggleRun) forControlEvents:UIControlEventTouchUpInside];
    _startButton.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];

    for (UIView *v in @[_preview, _fpsLabel, _statLabel, _fmtLabel, _spark, _formatButton, _pixSeg, _fpsSeg, _startButton]) {
        v.translatesAutoresizingMaskIntoConstraints = NO;
        [self.view addSubview:v];
    }
    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [_preview.topAnchor constraintEqualToAnchor:g.topAnchor constant:8],
        [_preview.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:12],
        [_preview.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-12],
        [_preview.heightAnchor constraintEqualToAnchor:g.heightAnchor multiplier:0.34],

        [_fpsLabel.topAnchor constraintEqualToAnchor:_preview.bottomAnchor constant:4],
        [_fpsLabel.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:12],
        [_fpsLabel.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-12],

        [_fmtLabel.topAnchor constraintEqualToAnchor:_fpsLabel.bottomAnchor constant:0],
        [_fmtLabel.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:12],
        [_fmtLabel.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-12],

        [_spark.topAnchor constraintEqualToAnchor:_fmtLabel.bottomAnchor constant:8],
        [_spark.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:12],
        [_spark.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-12],
        [_spark.heightAnchor constraintEqualToConstant:70],

        [_statLabel.topAnchor constraintEqualToAnchor:_spark.bottomAnchor constant:8],
        [_statLabel.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:14],
        [_statLabel.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-14],

        [_formatButton.topAnchor constraintEqualToAnchor:_statLabel.bottomAnchor constant:10],
        [_formatButton.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:12],
        [_formatButton.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-12],

        [_pixSeg.topAnchor constraintEqualToAnchor:_formatButton.bottomAnchor constant:8],
        [_pixSeg.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:12],
        [_pixSeg.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-12],

        [_fpsSeg.topAnchor constraintEqualToAnchor:_pixSeg.bottomAnchor constant:8],
        [_fpsSeg.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:12],
        [_fpsSeg.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-12],

        [_startButton.topAnchor constraintEqualToAnchor:_fpsSeg.bottomAnchor constant:10],
        [_startButton.centerXAnchor constraintEqualToAnchor:g.centerXAnchor],
    ]];
}

#pragma mark camera setup

- (void)requestCameraThen:(void (^)(void))done {
    AVAuthorizationStatus s = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    if (s == AVAuthorizationStatusAuthorized) { done(); return; }
    if (s == AVAuthorizationStatusNotDetermined) {
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL ok) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (ok) done(); else [self showCameraDenied];
            });
        }];
        return;
    }
    [self showCameraDenied];
}

- (void)showCameraDenied {
    _fpsLabel.text = @"no cam";
    _statLabel.text = @"Camera access denied. Enable it in Settings → Cam Probe → Camera, or grant it to this app on your jailbreak.";
}

- (void)setupSession {
    _device = [AVCaptureDevice defaultDeviceWithDeviceType:AVCaptureDeviceTypeBuiltInWideAngleCamera
                                                 mediaType:AVMediaTypeVideo
                                                  position:AVCaptureDevicePositionBack]
            ?: [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo];
    if (!_device) { _fpsLabel.text = @"no cam"; _statLabel.text = @"No video capture device found."; return; }

    // Collect selectable formats, sorted by pixel area; default to the one closest to 1080p.
    _formats = [_device.formats sortedArrayUsingComparator:^NSComparisonResult(AVCaptureDeviceFormat *a, AVCaptureDeviceFormat *b) {
        CMVideoDimensions da = CMVideoFormatDescriptionGetDimensions(a.formatDescription);
        CMVideoDimensions db = CMVideoFormatDescriptionGetDimensions(b.formatDescription);
        long aa = (long)da.width * da.height, ab = (long)db.width * db.height;
        return aa < ab ? NSOrderedAscending : (aa > ab ? NSOrderedDescending : NSOrderedSame);
    }];
    _formatIdx = [self indexOfFormatClosestToWidth:1920 height:1080];

    _session = [AVCaptureSession new];
    NSError *err = nil;
    _input = [AVCaptureDeviceInput deviceInputWithDevice:_device error:&err];
    if (!_input) { _statLabel.text = [NSString stringWithFormat:@"Input error: %@", err.localizedDescription]; return; }
    [_session beginConfiguration];
    // InputPriority lets our chosen activeFormat stand instead of being overridden by a preset.
    if ([_session canSetSessionPreset:AVCaptureSessionPresetInputPriority])
        _session.sessionPreset = AVCaptureSessionPresetInputPriority;
    if ([_session canAddInput:_input]) [_session addInput:_input];

    _output = [AVCaptureVideoDataOutput new];
    _output.alwaysDiscardsLateVideoFrames = YES;   // realistic consumer; dropped frames are counted
    [_output setSampleBufferDelegate:self queue:_camQueue];
    if ([_session canAddOutput:_output]) [_session addOutput:_output];
    [_session commitConfiguration];

    _preview.previewLayer.session = _session;

    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(sessionRuntimeError:) name:AVCaptureSessionRuntimeErrorNotification object:_session];
    [nc addObserver:self selector:@selector(sessionInterrupted:)  name:AVCaptureSessionWasInterruptedNotification object:_session];
    [nc addObserver:self selector:@selector(sessionInterruptEnded:) name:AVCaptureSessionInterruptionEndedNotification object:_session];

    [self applyFormat];
    [self applyPixelFormat];
    [self resetMetrics];

    dispatch_async(_camQueue, ^{ [self->_session startRunning]; });

    _uiTimer = [NSTimer scheduledTimerWithTimeInterval:0.1 target:self selector:@selector(uiTick)
                                              userInfo:nil repeats:YES];

    // If nothing arrives within a few seconds, record why (auth + running state) to the log.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        os_unfair_lock_lock(&self->_lock); uint64_t fr = self->_m.frames; os_unfair_lock_unlock(&self->_lock);
        if (fr == 0) {
            AVAuthorizationStatus a = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
            [self logLine:[NSString stringWithFormat:@"! no frames after 3s — authStatus=%ld running=%d",
                           (long)a, self->_session.isRunning]];
        }
    });
}

- (void)sessionRuntimeError:(NSNotification *)n {
    NSError *e = n.userInfo[AVCaptureSessionErrorKey];
    [self logLine:[NSString stringWithFormat:@"! session runtime error: %@", e.localizedDescription ?: @"?"]];
    dispatch_async(_camQueue, ^{ if (!self->_session.isRunning) [self->_session startRunning]; });
}
- (void)sessionInterrupted:(NSNotification *)n {
    [self logLine:[NSString stringWithFormat:@"! session interrupted (reason=%@)", n.userInfo[AVCaptureSessionInterruptionReasonKey]]];
}
- (void)sessionInterruptEnded:(NSNotification *)n { [self logLine:@"# session interruption ended"]; }

- (NSInteger)indexOfFormatClosestToWidth:(int)w height:(int)h {
    NSInteger best = 0; long bestDelta = LONG_MAX; long want = (long)w * h;
    for (NSInteger i = 0; i < (NSInteger)_formats.count; i++) {
        CMVideoDimensions d = CMVideoFormatDescriptionGetDimensions(_formats[i].formatDescription);
        long delta = labs((long)d.width * d.height - want);
        if (delta < bestDelta) { bestDelta = delta; best = i; }
    }
    return best;
}

- (void)applyFormat {
    if (_formatIdx < 0 || _formatIdx >= (NSInteger)_formats.count) return;
    AVCaptureDeviceFormat *f = _formats[_formatIdx];
    if ([_device lockForConfiguration:nil]) {
        _device.activeFormat = f;
        // Clamp the requested fps to what this format supports, then lock it.
        double maxR = 0; for (AVFrameRateRange *r in f.videoSupportedFrameRateRanges) if (r.maxFrameRate > maxR) maxR = r.maxFrameRate;
        int fps = _targetFps; if (fps > (int)round(maxR)) fps = (int)round(maxR); if (fps < 1) fps = 30;
        _device.activeVideoMinFrameDuration = CMTimeMake(1, fps);
        _device.activeVideoMaxFrameDuration = CMTimeMake(1, fps);
        [_device unlockForConfiguration];
        os_unfair_lock_lock(&_lock); _m.expectedMs = 1000.0 / fps; os_unfair_lock_unlock(&_lock);
    }
    CMVideoDimensions d = CMVideoFormatDescriptionGetDimensions(f.formatDescription);
    [_formatButton setTitle:[NSString stringWithFormat:@"Resolution:  %d×%d  ▾", d.width, d.height]
                   forState:UIControlStateNormal];
    [self logLine:[NSString stringWithFormat:@"# format set %dx%d fps=%d", d.width, d.height, _targetFps]];
}

- (void)applyPixelFormat {
    NSArray<NSNumber *> *avail = _output.availableVideoCVPixelFormatTypes;
    OSType want = _pixFmt;
    if (![avail containsObject:@(want)]) want = kCVPixelFormatType_32BGRA;   // guaranteed
    _output.videoSettings = @{ (NSString *)kCVPixelBufferPixelFormatTypeKey : @(want) };
    [self logLine:[NSString stringWithFormat:@"# pixel format set %@", FourCCStr(want)]];
}

#pragma mark controls

- (void)pickFormat {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"Capture format" message:nil
                                                        preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSInteger i = 0; i < (NSInteger)_formats.count; i++) {
        CMVideoDimensions d = CMVideoFormatDescriptionGetDimensions(_formats[i].formatDescription);
        double maxR = 0; for (AVFrameRateRange *r in _formats[i].videoSupportedFrameRateRanges) if (r.maxFrameRate > maxR) maxR = r.maxFrameRate;
        NSString *t = [NSString stringWithFormat:@"%d×%d  (≤%d fps)", d.width, d.height, (int)round(maxR)];
        [ac addAction:[UIAlertAction actionWithTitle:t style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            _formatIdx = i;
            [_session beginConfiguration]; [self applyFormat]; [self applyPixelFormat]; [_session commitConfiguration];
            [self resetMetrics];
        }]];
    }
    [ac addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    ac.popoverPresentationController.sourceView = _formatButton;
    ac.popoverPresentationController.sourceRect = _formatButton.bounds;
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)pixChanged {
    switch (_pixSeg.selectedSegmentIndex) {
        case 1: _pixFmt = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange; break;  // 420v
        case 2: _pixFmt = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;  break;  // 420f
        default: _pixFmt = kCVPixelFormatType_32BGRA; break;
    }
    [_session beginConfiguration]; [self applyPixelFormat]; [_session commitConfiguration];
    [self resetMetrics];
}

- (void)fpsChanged {
    _targetFps = _fpsSeg.selectedSegmentIndex == 1 ? 60 : 30;
    [_session beginConfiguration]; [self applyFormat]; [_session commitConfiguration];
    [self resetMetrics];
}

- (void)toggleRun {
    if (_session.isRunning) { [_session stopRunning]; [_startButton setTitle:@"Start" forState:UIControlStateNormal]; }
    else { [_session startRunning]; [_startButton setTitle:@"Stop" forState:UIControlStateNormal]; [self resetMetrics]; }
}

- (void)resetMetrics {
    os_unfair_lock_lock(&_lock);
    double exp = _m.expectedMs;
    memset(&_m, 0, sizeof(_m));
    _m.expectedMs = exp > 0 ? exp : 1000.0 / _targetFps;
    _m.sessionStart = CACurrentMediaTime();
    os_unfair_lock_unlock(&_lock);
}

#pragma mark capture delegate (on _camQueue)

- (void)captureOutput:(AVCaptureOutput *)output didOutputSampleBuffer:(CMSampleBufferRef)sb
       fromConnection:(AVCaptureConnection *)connection {
    double now = CACurrentMediaTime();
    CMTime p = CMSampleBufferGetPresentationTimeStamp(sb);
    double pts = CMTIME_IS_VALID(p) ? CMTimeGetSeconds(p) : 0;
    CMVideoDimensions d = {0};
    CMFormatDescriptionRef fd = CMSampleBufferGetFormatDescription(sb);
    if (fd) d = CMVideoFormatDescriptionGetDimensions(fd);
    OSType fmt = 0;
    CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sb);
    if (pb) fmt = CVPixelBufferGetPixelFormatType(pb);
    uint64_t hash = HashPixelBuffer(pb);   // outside the lock (it locks the pixel buffer itself)

    os_unfair_lock_lock(&_lock);
    _m.frames++;
    BOOL distinct = (hash != _m.lastHash);
    _m.lastHash = hash;
    if (distinct) _m.contentFrames++;
    if (_m.lastNow > 0) {
        double dMs = (now - _m.lastNow) * 1000.0;
        int slot = _m.rHead;
        _m.recent[slot] = dMs; _m.recentDistinct[slot] = distinct ? 1 : 0;
        _m.rHead = (slot + 1) % CP_RING;
        if (_m.rCount < CP_RING) _m.rCount++;
        double exp = _m.expectedMs > 0 ? _m.expectedMs : 33.33;
        if (dMs > exp * 1.5) _m.stutters++;
        if (dMs > 250.0) _m.freezes++;
    }
    if (_m.lastPTS > 0 && pts > 0 && (pts - _m.lastPTS) <= 0.0005) _m.dups++;  // PTS not advancing
    _m.lastNow = now; if (pts > 0) _m.lastPTS = pts;
    if (d.width != _m.w || d.height != _m.h || fmt != _m.fmt) {
        if (_m.w != 0) { _m.geomChanges++; _m.geomDirty = YES; }
        _m.w = d.width; _m.h = d.height; _m.fmt = fmt;
    }
    os_unfair_lock_unlock(&_lock);
}

- (void)captureOutput:(AVCaptureOutput *)output didDropSampleBuffer:(CMSampleBufferRef)sb
       fromConnection:(AVCaptureConnection *)connection {
    os_unfair_lock_lock(&_lock); _m.drops++; os_unfair_lock_unlock(&_lock);
}

#pragma mark UI tick (10 Hz)

- (void)uiTick {
    CPMetrics m; double ring[CP_RING]; uint8_t rd[CP_RING]; int n, head;
    os_unfair_lock_lock(&_lock);
    m = _m; memcpy(ring, _m.recent, sizeof(ring)); memcpy(rd, _m.recentDistinct, sizeof(rd));
    n = _m.rCount; head = _m.rHead;
    BOOL dirty = _m.geomDirty; _m.geomDirty = NO;
    os_unfair_lock_unlock(&_lock);

    // Window stats: delivery (every buffer) vs content (buffers whose image actually changed).
    double ordered[CP_RING]; double sum = 0, mn = 1e9, mx = 0; int distinctInWin = 0;
    for (int i = 0; i < n; i++) {
        int idx = (head - n + i + CP_RING) % CP_RING;
        double v = ring[idx]; ordered[i] = v;
        sum += v; if (v < mn) mn = v; if (v > mx) mx = v;
        distinctInWin += rd[idx];
    }
    double mean = n > 0 ? sum / n : 0;
    double winFps = mean > 0 ? 1000.0 / mean : 0;                 // delivered buffers/sec
    double windowSec = sum / 1000.0;
    double contentFps = windowSec > 0 ? distinctInWin / windowSec : 0;  // distinct images/sec
    double exp = m.expectedMs > 0 ? m.expectedMs : 33.33;
    double targetFps = 1000.0 / exp;

    // Headline = CONTENT fps (what actually looks smooth or not), color-coded against the target.
    _fpsLabel.text = n > 1 ? [NSString stringWithFormat:@"%.1f fps", contentFps] : @"…";
    UIColor *c = UIColor.systemGrayColor;
    if (n > 5) {
        c = (contentFps >= targetFps * 0.95) ? UIColor.systemGreenColor
          : (contentFps >= targetFps * 0.6) ? UIColor.systemOrangeColor : UIColor.systemRedColor;
    }
    _fpsLabel.textColor = c;
    _fmtLabel.text = m.w ? [NSString stringWithFormat:@"content ·  delivered %.1f fps   %d×%d %@  (target %.0f)",
                            winFps, m.w, m.h, FourCCStr(m.fmt), targetFps] : @"waiting for frames…";

    // Sparkline shows DELIVERY intervals; repeated-content frames are marked so repeats are visible.
    [_spark setSamples:ordered count:n maxMs:MAX(mx, exp * 2) expectedMs:exp];

    double elapsed = m.sessionStart ? (CACurrentMediaTime() - m.sessionStart) : 0;
    uint64_t repeats = m.frames > m.contentFrames ? m.frames - m.contentFrames : 0;
    _statLabel.text = [NSString stringWithFormat:
        @"content %.1f fps  (distinct images)      delivered %.1f fps  (buffers)\n"
        @"frames %llu   distinct %llu   repeats %llu   drops %llu\n"
        @"deliver interval  mean %.1f  min %.1f  max %.1f ms   dups(PTS) %llu\n"
        @"elapsed %.0fs   log: Files → CamProbe (or Share ↗)",
        contentFps, winFps, m.frames, m.contentFrames, repeats, m.drops,
        mean, n ? mn : 0, mx, m.dups, elapsed];

    double t = CACurrentMediaTime();
    if (dirty) [self logLine:[NSString stringWithFormat:@"! geom/format change -> %d×%d %@", m.w, m.h, FourCCStr(m.fmt)]];
    if (t - _lastLogTime >= 1.0) {
        _lastLogTime = t;
        [self logLine:[NSString stringWithFormat:
            @"t=%.0fs contentFps=%.1f deliverFps=%.1f mean=%.1fms max=%.1fms frames=%llu distinct=%llu repeats=%llu drops=%llu stut=%llu %d×%d %@",
            elapsed, contentFps, winFps, mean, mx, m.frames, m.contentFrames, repeats, m.drops, m.stutters, m.w, m.h, FourCCStr(m.fmt)]];
    }
}

#pragma mark logging

- (void)logLine:(NSString *)line {
    NSString *stamped = [NSString stringWithFormat:@"%@  %@",
        [NSDateFormatter localizedStringFromDate:NSDate.date dateStyle:NSDateFormatterNoStyle
                                       timeStyle:NSDateFormatterMediumStyle], line];
    [_log addObject:stamped];
    if (_log.count > 4000) [_log removeObjectsInRange:NSMakeRange(0, _log.count - 4000)];
    NSString *blob = [@"=== Cam Probe log ===\n" stringByAppendingString:[_log componentsJoinedByString:@"\n"]];
    [blob writeToFile:_logPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

- (void)shareLog {
    if (![NSFileManager.defaultManager fileExistsAtPath:_logPath]) { [self logLine:@"# (manual flush)"]; }
    NSURL *u = [NSURL fileURLWithPath:_logPath];
    UIActivityViewController *av = [[UIActivityViewController alloc] initWithActivityItems:@[u] applicationActivities:nil];
    av.popoverPresentationController.barButtonItem = self.navigationItem.rightBarButtonItem;
    [self presentViewController:av animated:YES completion:nil];
}

@end
