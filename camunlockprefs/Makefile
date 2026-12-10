THEOS_PACKAGE_SCHEME = rootless
ARCHS = arm64
TARGET = iphone:clang:latest:15.0

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = CamUnlockPrefs

CamUnlockPrefs_FILES = CUListController.m
CamUnlockPrefs_FRAMEWORKS = UIKit AVFoundation Vision CoreMedia CoreVideo
CamUnlockPrefs_LDFLAGS = -Wl,-undefined,dynamic_lookup
CamUnlockPrefs_INSTALL_PATH = /Library/PreferenceBundles
CamUnlockPrefs_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/bundle.mk
