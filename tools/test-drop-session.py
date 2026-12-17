#!/usr/bin/env python3
# DockPager 原生 drop-session 生命周期和偏移状态的静态回归检查。
from pathlib import Path
root = Path(__file__).parents[1]
src = (root / 'Sources/GUsingDockPagerNativeDock.m').read_text()
hook = (root / 'Hooks/GUsingDockPagerMain.xm').read_text()
checks = {
    'drop update/exit/end hooks': all(x in hook for x in ('sessionDidUpdate:', 'sessionDidExit:', 'sessionDidEnd:')) and '%hook SBIconListViewDraggingDestination' in hook,
    'hook only initializes when delegate class exists': 'objc_getClass("SBIconListViewDraggingDestinationDelegate")' in hook,
    'explicit drop lifecycle functions': all(x in src for x in ('gusing_dockpager_native_dock_note_drop_update', 'gusing_dockpager_native_dock_note_drop_exit', 'gusing_dockpager_native_dock_note_drop_end')),
    'edge timer has session-token guard': 'token != GP_dropSessionToken' in src and 'GP_dropEdgeTimer' in src,
    'edge hold and repeat delay': 'now - GP_dropEdgeSince < 0.35' in src and 'now - GP_dropLastFlipAt < 0.72' in src,
    'drop paging keeps post-drag offset': 'hadDropPaging || !GP_offsetValidBeforeDrag' in src,
    'drop session participates in layout offset guard': src.count('GP_dropSessionActive()') >= 3,
    'cleanup invalidates edge timer': '[GP_dropEdgeTimer invalidate]' in src and 'GP_dropSessionLive = NO' in src,
    'session exit preserves active paging result': 'sessionDidExit 常表示拖拽图标暂时离开 Dock' in src,
    'session end defers finish until settling completes': 'GP_dropSessionEnded = YES;' in src and 'GP_pollEndedDropSession(token, 0);' in src,
}
for name, ok in checks.items():
    print(('PASS' if ok else 'FAIL') + ': ' + name)
if not all(checks.values()):
    raise SystemExit(1)
print('PASS: all drop-session regression checks')
