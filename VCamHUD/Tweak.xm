// VCamdebug floating control HUD — a SpringBoard-side overlay, so it needs ZERO injection into the
// app under test and the app cannot see it (different process; the window server composites it).
// A translucent 3x3 button grid posts the payload-less Darwin notifications VCamCore listens for:
//
//   [ zoom- ] [  ↑   ] [ zoom+ ]        corners: zoom out / zoom in / power(toggle) / reset
//   [  ←   ] [ froz ] [  →   ]          cross:   pan up/down/left/right, center = freeze
//   [ power] [  ↓   ] [ reset ]
//
// The window is sized to just the grid, so touches outside it fall straight through to whatever app
// is on screen. Drag the grid to move it; long-press to collapse to a small puck (tap to expand).
// Nothing here replaces frames — that all happens in mediaserverd; this is only a remote control.

#import <UIKit/UIKit.h>
#import <notify.h>

// --- button spec: glyph + the notification each posts -------------------------------------------
typedef struct { const char *glyph; const char *note; } VHButton;
static const VHButton kButtons[9] = {
    { "–",  "com.vcamplus.msd.zoomOut" }, { "↑", "com.vcamplus.msd.panUp"   }, { "+",  "com.vcamplus.msd.zoomIn"  },
    { "←",  "com.vcamplus.msd.panLeft" }, { "⏯", "com.vcamplus.msd.freeze"  }, { "→",  "com.vcamplus.msd.panRight"},
    { "⏻",  "com.vcamplus.msd.toggle"  }, { "↓", "com.vcamplus.msd.panDown" }, { "↺",  "com.vcamplus.msd.reset"   },
};

static NSString *const kVHToggleNote = @"com.vcamplus.hud.toggle";   // show/collapse the HUD itself

#define VH_CELL   58.0     // button size
#define VH_PAD     6.0     // gap between buttons + outer inset
#define VH_GRID   (VH_CELL * 3 + VH_PAD * 4)   // full grid side
#define VH_PUCK   46.0     // collapsed handle size

// Passthrough window: only our own subtree is interactive; taps elsewhere hit the app. (Belt &
// suspenders — the window frame is already just the grid — but this keeps edges clean.)
@interface VHWindow : UIWindow @end
@implementation VHWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *v = [super hitTest:point withEvent:event];
    return (v == self) ? nil : v;   // empty areas of the window are transparent to touches
}
@end

@interface VHController : NSObject
@property (nonatomic, strong) VHWindow *window;
@property (nonatomic, strong) UIView *grid;        // the 3x3 panel
@property (nonatomic, strong) UIButton *puck;      // collapsed handle
@property (nonatomic, assign) BOOL collapsed;
@end

@implementation VHController

+ (instancetype)shared {
    static VHController *s; static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [VHController new]; });
    return s;
}

- (UIWindowScene *)activeScene {
    for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
        if ([sc isKindOfClass:UIWindowScene.class] &&
            sc.activationState == UISceneActivationStateForegroundActive)
            return (UIWindowScene *)sc;
    }
    for (UIScene *sc in UIApplication.sharedApplication.connectedScenes)
        if ([sc isKindOfClass:UIWindowScene.class]) return (UIWindowScene *)sc;
    return nil;
}

- (void)build {
    if (self.window) return;
    UIWindowScene *scene = [self activeScene];
    VHWindow *w = scene ? [[VHWindow alloc] initWithWindowScene:scene] : [[VHWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    w.windowLevel = UIWindowLevelAlert + 1000;     // above app windows, below the actual alerts
    w.backgroundColor = UIColor.clearColor;
    w.hidden = NO;                                 // visible but never key (don't steal keyboard/focus)
    // initial position: upper-right-ish
    CGRect b = UIScreen.mainScreen.bounds;
    w.frame = CGRectMake(b.size.width - VH_GRID - 16, 120, VH_GRID, VH_GRID);
    self.window = w;

    // --- the grid panel ---
    UIView *grid = [[UIView alloc] initWithFrame:CGRectMake(0, 0, VH_GRID, VH_GRID)];
    grid.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.35];   // see-through
    grid.layer.cornerRadius = 16; grid.layer.masksToBounds = YES;
    [w addSubview:grid];
    self.grid = grid;

    for (int i = 0; i < 9; i++) {
        int row = i / 3, col = i % 3;
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
        btn.frame = CGRectMake(VH_PAD + col * (VH_CELL + VH_PAD),
                               VH_PAD + row * (VH_CELL + VH_PAD), VH_CELL, VH_CELL);
        [btn setTitle:[NSString stringWithUTF8String:kButtons[i].glyph] forState:UIControlStateNormal];
        btn.titleLabel.font = [UIFont systemFontOfSize:26 weight:UIFontWeightMedium];
        [btn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        btn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
        btn.layer.cornerRadius = 10;
        btn.tag = i;
        [btn addTarget:self action:@selector(tap:) forControlEvents:UIControlEventTouchUpInside];
        [grid addSubview:btn];
    }

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(drag:)];
    [grid addGestureRecognizer:pan];
    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(longPress:)];
    lp.minimumPressDuration = 0.5;
    [grid addGestureRecognizer:lp];

    // --- collapsed puck (hidden until collapsed) ---
    UIButton *puck = [UIButton buttonWithType:UIButtonTypeSystem];
    puck.frame = CGRectMake(0, 0, VH_PUCK, VH_PUCK);
    puck.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.45];
    puck.layer.cornerRadius = VH_PUCK / 2; puck.layer.masksToBounds = YES;
    [puck setTitle:@"V" forState:UIControlStateNormal];
    puck.titleLabel.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
    [puck setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [puck addTarget:self action:@selector(expand) forControlEvents:UIControlEventTouchUpInside];
    puck.hidden = YES;
    UIPanGestureRecognizer *pPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(drag:)];
    [puck addGestureRecognizer:pPan];
    [w addSubview:puck];
    self.puck = puck;
}

- (void)tap:(UIButton *)b {
    if (b.tag < 0 || b.tag >= 9) return;
    notify_post(kButtons[b.tag].note);
    // brief press feedback
    b.alpha = 0.4;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ b.alpha = 1.0; });
}

- (void)drag:(UIPanGestureRecognizer *)g {
    CGPoint t = [g translationInView:self.window];
    CGRect f = self.window.frame;
    f.origin.x += t.x; f.origin.y += t.y;
    self.window.frame = f;
    [g setTranslation:CGPointZero inView:self.window];
}

- (void)longPress:(UILongPressGestureRecognizer *)g {
    if (g.state == UIGestureRecognizerStateBegan) [self collapse];
}

- (void)collapse {
    if (self.collapsed) return;
    self.collapsed = YES;
    CGRect f = self.window.frame; f.size = CGSizeMake(VH_PUCK, VH_PUCK); self.window.frame = f;
    self.grid.hidden = YES; self.puck.hidden = NO;
}

- (void)expand {
    if (!self.collapsed) return;
    self.collapsed = NO;
    CGRect f = self.window.frame; f.size = CGSizeMake(VH_GRID, VH_GRID); self.window.frame = f;
    self.grid.hidden = NO; self.puck.hidden = YES;
}

- (void)toggleVisible { if (self.collapsed) [self expand]; else [self collapse]; }

@end

// Build the HUD a moment after SpringBoard finishes launching (scenes are up by then). Retry a few
// times in case the foreground scene isn't ready on the first try.
static void VHInstall(int attempt) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[VHController shared] build];
        if (![VHController shared].window && attempt < 10) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ VHInstall(attempt + 1); });
        }
    });
}

%hook SpringBoard
- (void)applicationDidFinishLaunching:(id)application {
    %orig;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ VHInstall(0); });
}
%end

%ctor {
    // Let the control app / an Activator gesture collapse or re-show the HUD without a respring.
    int token;
    notify_register_dispatch(kVHToggleNote.UTF8String, &token, dispatch_get_main_queue(), ^(int t) {
        [[VHController shared] toggleVisible];
    });
    NSLog(@"[vcam-hud] loaded (floating control grid; posts com.vcamplus.msd.* notifications)");
}
