export THEOS_PACKAGE_SCHEME = rootless
export ARCHS = arm64
export TARGET = iphone:clang:latest:15.0

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = CamUnlock

CamUnlock_FILES = Tweak.x
CamUnlock_CFLAGS = -fobjc-arc
CamUnlock_FRAMEWORKS = UIKit AVFoundation Vision CoreMedia CoreVideo

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += camunlockprefs
include $(THEOS_MAKE_PATH)/aggregate.mk
