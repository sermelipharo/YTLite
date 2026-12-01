TARGET := iphone:clang:16.5:17.0
ARCHS = arm64
INSTALL_TARGET_PROCESSES = YouTube

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = YouRecap
YouRecap_FILES = Tweak.m
YouRecap_CFLAGS = -fobjc-arc
YouRecap_FRAMEWORKS = UIKit

include $(THEOS_MAKE_PATH)/tweak.mk
