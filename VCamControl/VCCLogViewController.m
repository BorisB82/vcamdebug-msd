#import "VCCLogViewController.h"

// The diagnostic files VCamControl can read from DCIM (all written by the tweak/daemon).
static NSString *const kMSDLog   = @"/var/mobile/Media/DCIM/vcam_msd_log.txt";    // rolling 1s time-series
static NSString *const kMSDStats = @"/var/mobile/Media/DCIM/vcam_msd_stats.txt";  // full snapshot
static NSString *const kNDIStats = @"/var/mobile/Media/DCIM/vcam_ndi_stats.txt";

@implementation VCCLogViewController {
    UISegmentedControl *_picker;
    UITextView *_text;
    NSArray<NSString *> *_paths;
    NSTimer *_timer;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Diagnostics";
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    _paths = @[kMSDLog, kMSDStats, kNDIStats];

    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAction
                                                      target:self action:@selector(share)];

    _picker = [[UISegmentedControl alloc] initWithItems:@[@"MSD live", @"MSD snapshot", @"NDI"]];
    _picker.selectedSegmentIndex = 0;
    [_picker addTarget:self action:@selector(reload) forControlEvents:UIControlEventValueChanged];
    _picker.translatesAutoresizingMaskIntoConstraints = NO;

    _text = [UITextView new];
    _text.editable = NO;
    _text.font = [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightRegular];
    _text.alwaysBounceVertical = YES;
    _text.translatesAutoresizingMaskIntoConstraints = NO;

    [self.view addSubview:_picker];
    [self.view addSubview:_text];
    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [_picker.topAnchor constraintEqualToAnchor:g.topAnchor constant:8],
        [_picker.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:12],
        [_picker.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-12],
        [_text.topAnchor constraintEqualToAnchor:_picker.bottomAnchor constant:8],
        [_text.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:8],
        [_text.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-8],
        [_text.bottomAnchor constraintEqualToAnchor:g.bottomAnchor],
    ]];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reload];
    _timer = [NSTimer scheduledTimerWithTimeInterval:1.5 target:self selector:@selector(reload)
                                            userInfo:nil repeats:YES];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [_timer invalidate]; _timer = nil;
}

- (NSString *)currentPath { return _paths[_picker.selectedSegmentIndex]; }

- (void)reload {
    NSString *path = [self currentPath];
    NSString *body = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (!body.length) body = [NSString stringWithFormat:@"(%@ is empty or missing — is the tweak running / enabled?)",
                              path.lastPathComponent];

    // Keep tailing the newest lines if the user is already at the bottom (live follow).
    CGFloat maxOff = _text.contentSize.height - _text.bounds.size.height;
    BOOL atBottom = (maxOff <= 0) || (_text.contentOffset.y >= maxOff - 60);
    _text.text = body;
    if (atBottom) {
        [_text layoutIfNeeded];
        CGFloat newMax = _text.contentSize.height - _text.bounds.size.height;
        if (newMax > 0) [_text setContentOffset:CGPointMake(0, newMax) animated:NO];
    }
}

- (void)share {
    NSString *path = [self currentPath];
    if (![NSFileManager.defaultManager fileExistsAtPath:path]) {
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"No file"
            message:[NSString stringWithFormat:@"%@ doesn't exist yet.", path.lastPathComponent]
            preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:a animated:YES completion:nil];
        return;
    }
    UIActivityViewController *av = [[UIActivityViewController alloc]
        initWithActivityItems:@[[NSURL fileURLWithPath:path]] applicationActivities:nil];
    av.popoverPresentationController.barButtonItem = self.navigationItem.rightBarButtonItem;
    [self presentViewController:av animated:YES completion:nil];
}

@end
