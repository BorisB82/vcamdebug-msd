#import <UIKit/UIKit.h>

// In-app viewer for the diagnostic logs in /var/mobile/Media/DCIM. VCamControl runs unsandboxed so
// it can read them directly — no Filza needed. Auto-refreshes and can Share the current file out.
@interface VCCLogViewController : UIViewController
@end
