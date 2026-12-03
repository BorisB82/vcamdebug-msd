TARGET                   = iphone:clang:latest:15.0
ARCHS                    = arm64 arm64e
THEOS_PACKAGE_SCHEME     = roothide

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = CamProbe

CamProbe_FILES          = main.m CPAppDelegate.m CPRootViewController.m
CamProbe_FRAMEWORKS     = UIKit Foundation AVFoundation CoreMedia CoreVideo QuartzCore
CamProbe_CFLAGS         = -fobjc-arc -Wno-deprecated-declarations
CamProbe_CODESIGN_FLAGS = -Sentitlements.plist

include $(THEOS_MAKE_PATH)/application.mk

after-install::
	install.exec "uicache -a || true"
