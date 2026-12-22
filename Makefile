THEOS ?= $(HOME)/theos-roothide
TARGET := iphone:clang:latest:15.0
THEOS_PACKAGE_SCHEME ?= roothide
ARCHS = arm64 arm64e
INSTALL_TARGET_PROCESSES = WeChat

include $(THEOS)/makefiles/common.mk
ifeq ($(WCD_OBFUSCATE),1)
TARGET_CC = $(CURDIR)/scripts/hikari-clang.py
TARGET_CXX = $(CURDIR)/scripts/hikari-clang.py
endif

TWEAK_NAME = WCDuoStyle
WCDuoStyle_FILES = Tweak.m
WCDuoStyle_CFLAGS = -fobjc-arc -Wall -Wextra -Werror -Wno-unused-parameter -Wno-deprecated-declarations
WCDuoStyle_FRAMEWORKS = Foundation UIKit QuartzCore

ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
WCDuoStyle_LDFLAGS += -Wl,-rpath,@loader_path/.jbroot/Library/Frameworks -Wl,-rpath,@loader_path/.jbroot/usr/lib
endif

include $(THEOS_MAKE_PATH)/tweak.mk

before-package::
	@if [ "$(THEOS_PACKAGE_SCHEME)" = roothide ]; then \
		sed -i.bak -e 's/^Package:.*/Package: im.mjh.wcduostyle.roothide/' -e 's/^Name:.*/Name: WCDuoStyle (Roothide)/' -e 's/^Architecture:.*/Architecture: iphoneos-arm64e/' $(THEOS_STAGING_DIR)/DEBIAN/control; \
		rm -f $(THEOS_STAGING_DIR)/DEBIAN/control.bak; \
	elif [ -z "$(THEOS_PACKAGE_SCHEME)" ]; then \
		sed -i.bak -e 's/^Architecture:.*/Architecture: iphoneos-arm/' $(THEOS_STAGING_DIR)/DEBIAN/control; \
		rm -f $(THEOS_STAGING_DIR)/DEBIAN/control.bak; \
	fi
