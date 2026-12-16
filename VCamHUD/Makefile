TARGET                   = iphone:clang:latest:15.0
INSTALL_TARGET_PROCESSES = SpringBoard
THEOS_PACKAGE_SCHEME     = roothide

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = vcamplus-hud

vcamplus-hud_FILES      = Tweak.xm
vcamplus-hud_FRAMEWORKS = UIKit Foundation
vcamplus-hud_ARCHS      = arm64 arm64e
vcamplus-hud_CFLAGS     = -fobjc-arc -Wno-deprecated-declarations

include $(THEOS_MAKE_PATH)/tweak.mk
