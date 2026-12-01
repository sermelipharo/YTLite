TARGET := iphone:clang:16.5:17.0
ARCHS = arm64
INSTALL_TARGET_PROCESSES = YouTube

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = YouRecap
YouRecap_FILES = Tweak.x
YouRecap_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/tweak.mk
