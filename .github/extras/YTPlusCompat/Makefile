TARGET := iphone:clang:16.5:17.0
ARCHS = arm64
INSTALL_TARGET_PROCESSES = YouTube

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = YTPlusCompat
YTPlusCompat_FILES = Compat.m
YTPlusCompat_CFLAGS = -fobjc-arc
YTPlusCompat_FRAMEWORKS = Foundation CoreGraphics

include $(THEOS_MAKE_PATH)/tweak.mk
