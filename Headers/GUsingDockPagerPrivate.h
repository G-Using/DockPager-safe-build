#pragma once

#import <UIKit/UIKit.h>

// 只声明运行期实际用到、且使用前都经过 respondsToSelector 预检的私有接口。
// 任何未预检的 msgSend 都可能抛 unrecognized selector，把 SpringBoard 打进安全模式。

@interface SBDockView : UIView
- (UIView *)iconListView;
@end

@interface SBDockIconListView : UIView
@end

@interface UIImage (GUsingDockPagerPrivate)
// UIKit 私有：返回桌面样式的应用图标。
+ (UIImage *)_applicationIconImageForBundleIdentifier:(NSString *)bundleID
                                               format:(int)format
                                                scale:(CGFloat)scale;
@end
