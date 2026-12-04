TARGET                   = iphone:clang:latest:15.0
ARCHS                    = arm64 arm64e
THEOS_PACKAGE_SCHEME     = roothide

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = CamProbe

CamProbe_FILES          = main.m CPAppDelegate.m CPRootViewController.m
CamProbe_FRAMEWORKS     = UIKit Foundation AVFoundation CoreMedia CoreVideo QuartzCore
CamProbe_CFLAGS         = -fobjc-arc -Wno-deprecated-declarations
# No custom entitlements: run as a normal SANDBOXED app so the camera TCC grant actually lets
# mediaserverd stream frames (a no-container platform app gets authorizationStatus=authorized but
# no frames). Logs go to the app's Documents (exposed via Files + the in-app Share button).

include $(THEOS_MAKE_PATH)/application.mk

after-install::
	install.exec "uicache -a || true"
