DEBUG = 0
FINALPACKAGE = 1

ARCHS = arm64 arm64e

# Share the SDK and deployment targets with the PreferenceBundle.
include GUsingDockPagerBuild.mk
include $(THEOS)/makefiles/common.mk

TWEAK_NAME = GUsingDockPager
GUsingDockPager_FILES = $(wildcard Hooks/*.xm Sources/*.m)
GUsingDockPager_CFLAGS = -fobjc-arc -I./Headers -I./Sources
GUsingDockPager_FRAMEWORKS = UIKit Foundation CoreFoundation
GUsingDockPager_LIBRARIES = substrate

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += GUsingDockPagerPrefs
include $(THEOS_MAKE_PATH)/aggregate.mk
