#import "GUsingDockPagerTileControl.h"

// 手指移动超过这个距离就不再算「点按」。系统原生图标的手感大约也是这个量级：
// 小于它仍然能正常打开（手指会抖），大于它就一定是在滚动。
static const CGFloat kGUsingDockPagerTapSlop = 12.0;

@implementation GUsingDockPagerTileControl {
    CGPoint _gusing_dockpager_touchOrigin;
    BOOL _gusing_dockpager_cancelled;
}

- (BOOL)beginTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    _gusing_dockpager_touchOrigin = [touch locationInView:self];
    _gusing_dockpager_cancelled = NO;
    return [super beginTrackingWithTouch:touch withEvent:event];
}

- (BOOL)continueTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    if (!_gusing_dockpager_cancelled && [self gusing_dockpager_isOutsideSlop:touch]) {
        _gusing_dockpager_cancelled = YES;
        self.highlighted = NO;
        // 取消跟踪后 UIControl 不会再发 TouchUpInside，触摸回到滚动视图手里。
        [self cancelTrackingWithEvent:event];
        return NO;
    }
    return [super continueTrackingWithTouch:touch withEvent:event];
}

- (void)endTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    // 极快的一划可能一次 continueTracking 都没有，结束前再核一次位移。
    if (_gusing_dockpager_cancelled || (touch && [self gusing_dockpager_isOutsideSlop:touch])) {
        _gusing_dockpager_cancelled = YES;
        self.highlighted = NO;
        return;
    }
    [super endTrackingWithTouch:touch withEvent:event];
}

- (void)cancelTrackingWithEvent:(UIEvent *)event {
    _gusing_dockpager_cancelled = YES;
    [super cancelTrackingWithEvent:event];
}

- (BOOL)gusing_dockpager_isOutsideSlop:(UITouch *)touch {
    if (!touch) return NO;
    CGPoint point = [touch locationInView:self];
    CGFloat dx = point.x - _gusing_dockpager_touchOrigin.x;
    CGFloat dy = point.y - _gusing_dockpager_touchOrigin.y;
    return (dx * dx + dy * dy) > (kGUsingDockPagerTapSlop * kGUsingDockPagerTapSlop);
}

- (BOOL)gusing_dockpager_dragCancelled {
    return _gusing_dockpager_cancelled;
}

@end
