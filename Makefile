TARGET := iphone:clang:16.5:14.0
ARCHS = arm64
include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = Sweep

Sweep_FILES = main.m
Sweep_CFLAGS = -fobjc-arc
Sweep_FRAMEWORKS = UIKit Foundation Photos PhotosUI AVFoundation CoreData CoreLocation

include $(THEOS_MAKE_PATH)/application.mk
