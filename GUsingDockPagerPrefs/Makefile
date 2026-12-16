include ../GUsingDockPagerBuild.mk
include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = GUsingDockPagerPrefs
# 控制器源码保留在仓库里备查，但不再编进包里。
GUsingDockPagerPrefs_FILES = $(filter-out GUsingDockPagerAppsController.m GUsingDockPagerGridController.m GUsingDockPagerPanelController.m, $(wildcard *.m))
GUsingDockPagerPrefs_CFLAGS = -fobjc-arc -I../Sources
GUsingDockPagerPrefs_FRAMEWORKS = UIKit Foundation CoreFoundation
GUsingDockPagerPrefs_PRIVATE_FRAMEWORKS = Preferences
GUsingDockPagerPrefs_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS_MAKE_PATH)/bundle.mk
