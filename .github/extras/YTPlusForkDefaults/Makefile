TARGET := iphone:clang:16.5:13.0
ARCHS = arm64
INSTALL_TARGET_PROCESSES = YouTube

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = YTPlusForkDefaults
YTPlusForkDefaults_FILES = Tweak.m
YTPlusForkDefaults_CFLAGS = -fobjc-arc
YTPlusForkDefaults_FRAMEWORKS = Foundation

include $(THEOS_MAKE_PATH)/tweak.mk
