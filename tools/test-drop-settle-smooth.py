#!/usr/bin/env python3
from pathlib import Path
p=Path(__file__).parents[1]/'Sources/GUsingDockPagerNativeDock.m'
s=p.read_text()
checks={
'end only marks session and queues settle':'GP_dropSessionEnded = YES;' in s and 'GP_pollEndedDropSession(token, 0);' in s,
'finish waits source/icon/ancestor animations':'GP_isViewDragging(GP_dragSourceView)' in s and 'GP_anyIconBeingMoved(list)' in s and 'GP_hasAnimatingAncestor(list)' in s,
'finish uses frozen finger':'GP_dragFingerSession = GP_dragFingerAccepted;' in s and 'GP_dragFingerFrozen = YES;' in s,
'only one finalizer after settling':'if (shouldFinish) GP_finishDragSession();\n    GP_clearDropSession(nil);' in s,
'previous direct finish removed from drop-end':'void gusing_dockpager_native_dock_note_drop_end(id session) {\n    if (session && GP_dropSessionObject && session != GP_dropSessionObject) return;\n    // Drop end' in s,
}
for k,v in checks.items(): print(('PASS' if v else 'FAIL')+': '+k)
if not all(checks.values()): raise SystemExit(1)
print('PASS: smooth drop-settle static checks')
