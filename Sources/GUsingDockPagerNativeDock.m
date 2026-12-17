// 原生 Dock：改布局配置 + 一个横向滚动容器（只在需要翻页时才有）。
//
// 逆向 Atria 1.4.1 / AppTools 2.9.1 得出的关键结论：
//   1. 两者都不是「就地改 provider 返回的那份配置」，而是用
//      -[<layout> initWithLayoutConfiguration:] **新建**一个布局对象再返回。
//      就地改配置时列数能生效、iconImageInfo 却不生效 —— 表现就是
//      「第 5 个图标被挤到第二行 / 第 6 个开始图标叠在一起」（间距被算成负数）。
//   2. 布局计算间距用的是 listSizeForIconSpacingCalculation 的宽度：
//          spacing = (宽度 - 左右内边距 * 2 - 图标宽 * 列数) / (列数 - 1)
//      所以列数、图标尺寸、计算宽度必须一起改，三者对不上就会换行或重叠。
//   3. 他们都不写 SBIconView 的 frame/bounds，缩放走 iconContentScale。
//
// 本版的排布方式：
//   · 一页 P 个（设置里「Dock 显示个数」），P 个正好铺满 Dock 的可用宽度；
//   · 图标多于一页时，列表视图加宽到「总宽 = N 个图标均分」，外面套一个
//     分页滚动容器（pagingEnabled），左右滑动就是翻页；
//   · 只有一页时完全不套容器，和系统原生 Dock 一模一样。
//
// 视图层面只做一件事：把 SBDockIconListView 放进一个 UIScrollView 里。
// 图标本身还是系统自己的 SBIconView，长按菜单、拖进拖出、文件夹全部照常。

#import "GUsingDockPagerNativeDock.h"
#import "GUsingDockPagerDiagnose.h"
#import "GUsingDockPagerIconMover.h"
#import "GUsingDockPagerConfig.h"
#import "GUsingDockPagerLog.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <math.h>
#import <string.h>

// 与 SBIconImageInfo 内存布局一致：{CGSize=dd}dd，共 4 个 double。
typedef struct {
    CGSize size;
    CGFloat scale;
    CGFloat continuousCornerRadius;
} GPDockIconImageInfo;

// x86_64 模拟器专用：32 字节结构体返回值必须走 objc_msgSend_stret。
// 把 objc_msgSend 直接强转成「返回结构体的函数指针」在 x86_64 上是错的 ——
// clang 会把隐藏的结构体指针放进 rdi，而 objc_msgSend 把 rdi 当 receiver，
// 结果变成「给栈上缓冲发消息」，SpringBoard 一 layout 就 SIGSEGV
// （KERN_INVALID_ADDRESS at 0x18）。真机 arm64 不经过这条路，所以一直没暴露。
// 这一段只在模拟器编译时生效，设备包产物与以前完全一致。
static GPDockIconImageInfo GP_iconImageInfoOf(id object) {
    GPDockIconImageInfo info;
    memset(&info, 0, sizeof(info));
    if (!object) return info;
    SEL selector = NSSelectorFromString(@"iconImageInfo");
    if (![object respondsToSelector:selector]) return info;
#if defined(__x86_64__)
    ((void (*)(GPDockIconImageInfo *, id, SEL))objc_msgSend_stret)(&info, object, selector);
#else
    info = ((GPDockIconImageInfo (*)(id, SEL))objc_msgSend)(object, selector);
#endif
    return info;
}

typedef struct {
    NSUInteger columns;
    NSUInteger perPage;
    NSUInteger pages;
    BOOL       paged;       // 用的是「每格 P 宽」的翻页几何（偶数只有一页时也为 YES）
    CGFloat    icon;
    CGFloat    gap;
    CGFloat    inset;       // 左右内边距（喂给配置的 portraitLayoutInsets）
    CGFloat    listWidth;   // 列表视图应有的宽度（喂给 setListSizeForIconSpacingCalculation:）
    CGFloat    stride;      // 一页的步进（滚动容器宽度）
} GPDockMetrics;

#define GP_ICON_MIN   30.0     // 图标再小就点不准了
#define GP_ICON_MAX   64.0     // 系统原生 Dock 图标
#define GP_GAP_MAX    10.0     // 原生间距上限（图标不缩时用真实均分间距）
#define GP_INSET      35.0     // 原生左右内边距
#define GP_MAX_COLUMNS 10      // 一行最多排几个（再多就点不准、也放不下）
// 1.7.60：排序压缩时一格至少要这么宽。370pt 底板 → 最多 11 格
//（9 个真实 + 1 个占位 = 10 格很常见，12 格就会压到图标上）。
#define GP_REORDER_MIN_SLOT 33.0

static IMP GP_origProvider          = NULL;
static IMP GP_origAutoFit           = NULL;
static __weak id GP_layoutProvider = nil;
static SEL GP_providerSelector = NULL;
static id GP_providerLocation = nil;
static id GP_targetLayout = nil;
// 最近一次真正 setLayout: 到列表视图上的对象（1.7.40 的「布局前对账」也在用，
// 所以在文件最前面声明，不再藏在重排函数旁边）。
static id GP_lastSetLayout = nil;

static BOOL GP_hooksInstalled  = NO;
static BOOL GP_takeover        = NO;      // 是否正在接管（关插件后为 NO）
// 1.7.49：首帧前置接管是否已经做过。做过之后 SBDockView 的每一趟布局
// 不再重复量宽度/算页数（那些交给正常 install）。
static BOOL GP_bootstrapped    = NO;
static NSUInteger GP_nativeColumns = 0;   // 系统原生列数（4）
static NSUInteger GP_nativeRows    = 1;
static CGFloat    GP_nativeIcon    = 0;   // 系统原生的 Dock 图标尺寸（回到原生时要用它把图标撑回来）
static NSUInteger GP_appliedCount  = 0;   // 当前按几列排
static CGFloat    GP_appliedIcon   = 0;   // 当前图标尺寸
static CGFloat    GP_appliedGap    = 0;
static BOOL       GP_appliedPaged  = NO;  // 当前用的是「每格 P 宽」的翻页几何
static NSUInteger GP_appliedPerPage = 0;
static BOOL       GP_autoFitBlocked = NO;
static NSUInteger GP_extraSlots    = 0;   // 搬图标时临时多留的格子
static BOOL       GP_needRelayout  = NO;  // 列数该变了，等 install 时重排一次
// 1.7.59：Dock 内部拖动排序进行中，并且「真实图标本来一页放得下」。
// 这时系统会往 icons 数组里插一个占位图标（N → N+1），必须按「N+1 格压进一页」排，
// 否则页数变 2、内容宽超出底板，最后一个图标会被顶到屏幕外（IMG_6997 的「乱」）。
static BOOL       GP_reorderCompressed = NO;

// ---- 1.6.1：按「位置 + 参数」缓存的专用布局对象 ----------------------------
//
// 之前是「就地改 provider 返回的那份 configuration」。真机录屏（2026-11-17）
// 证明了这条路在 iOS 16.5 上行不通：模型里明明有 6 个图标（格子已经放宽到 6），
// 视图仍按 4 列排 → 第 5、6 个掉到第二行、和第一行挤在一起，看起来就是「乱串」。
// 原因有两个，都要一起解决：
//   1. `SBIconListLayout` 在 init 时就把列数读进自己的 ivar，之后再改 configuration
//      不生效（改配置只能影响「之后才读配置的人」，而布局计算早读过了）；
//   2. 那份 configuration 可能被多个 icon location 共用，就地改会污染桌面页
//      （录屏最后桌面变成 8 行、最底一行被屏幕裁掉，就是这个）。
//
// Atria 的做法是：copy 一份配置、改好，再用 -initWithLayoutConfiguration: 造一个
// 布局对象返回。关键是**缓存** —— 一次重排 provider 会被问二十几次，每次都造
// 新对象会让系统拿到不在缓存里的布局（1.5.1 的 Dock 全空白就是这么来的）。
static id GP_cachedLayout = nil;
static NSString *GP_cachedLocation = nil;
static id GP_cachedSourceLayout = nil;
static NSUInteger GP_cachedColumns = 0;
static CGFloat    GP_cachedIcon    = 0;
static CGFloat    GP_cachedInset   = 0;
static CGFloat    GP_cachedWidth   = 0;
static NSString  *GP_layoutClassName  = nil;  // 当前 Dock 用的布局类名（诊断用）

static CGFloat    GP_pageWidth     = 0;   // Dock 的可见宽度（= 底板可视宽，不是屏幕宽）
static CGFloat    GP_visualWidth   = 0;   // Dock 底板的可视宽度（从视图层级实测，见 GP_visualDockWidth）
static CGFloat    GP_visualScreenW = 0;   // 采用 GP_visualWidth 那一刻的屏幕宽（换屏/旋转才允许大幅变化）
static NSUInteger GP_pageCount     = 1;
static BOOL       GP_pagingActive  = NO;  // 是否还残留着 1.5.1 的翻页容器
static __unsafe_unretained UIView *GP_dockListView = nil;         // Dock 的图标列表视图（只用于认人）
static __weak UIView *GP_dockHostView = nil;                      // 列表所属 Dock 容器（drop session 坐标基准）
static id GP_dockConfiguration = nil;  // Dock 那份布局配置（只用来认人）

// ---- 1.7.0：Dock 左右滑动翻页 ----------------------------------------------
//
// 不套 UIScrollView、不搬父视图（1.5.1 那么做直接把 Dock 搞成空白）。
// 做法是把列表视图当成一个自带滚动窗口的视图：
//   · 布局按「一行 total 个、每格 P 宽」排，P = 页宽 / 每页个数，
//     所以第 k 个图标的格子中心永远是 (k + 0.5) * P，翻页步进正好是整数个格子；
//   · 翻页只改 listView.bounds.origin.x（= 页号 * 页宽）—— 这就是 UIScrollView
//     内部干的事，视图 frame 一点不动，Dock 底板宽度、命中测试都按原样；
//   · 手指拖动由挂在上面的 UIPanGestureRecognizer 处理，松手吸附到整页。
static BOOL       GP_pagingOn      = NO;   // 设置里打开了吗
static BOOL       GP_panActive     = NO;   // 正在拖动/惯性中：这期间不要抢着改 bounds
static CGFloat    GP_offsetX       = 0;    // 显示窗口现在停在哪（拖动时是实时值）
static BOOL       GP_offsetValid   = NO;   // GP_offsetX 是否可信（第一次要按页号初始化）
static CGFloat    GP_scrollTarget  = 0;    // 松手后的吸附目标
static CADisplayLink *GP_scrollLink = nil;
static BOOL       GP_afterLayoutInside = NO;
static BOOL       GP_originalClip  = NO;
static BOOL       GP_didClip       = NO;   // 是否已给 Dock 列表视图开裁剪
static NSUInteger GP_page          = 0;    // 当前页（从 0 开始）
static NSUInteger GP_pagesTotal    = 1;
static CGFloat    GP_pitch         = 0;    // 每格宽度 P
static BOOL       GP_applyingFrames = NO;
static UIPanGestureRecognizer *GP_panRecognizer = nil;   // 强引用：自己创建、自己释放
static id                        GP_panDelegate   = nil;
static NSTimeInterval GP_lastRelayoutAt = 0;
static NSUInteger GP_schedColumns  = 0;
static CGFloat    GP_schedIcon     = 0;
static NSUInteger GP_schedCount    = 0;

// ---- 1.7.15：系统拖拽会话 ------------------------------------------------
//
// 桌面 App 不在 Dock 的图标数组里，所以 GP_anyIconDragging() 判不到
// 「正拖着一个桌面图标」。结果是拖放时翻页手势照常工作：手指横向一动，
// 整排 Dock 就被滚走 1~2 格，松手才回弹 —— 用户看到的就是「放 App 进 Dock 有点错位」。
// 这里在拖拽开始的那一刻登记会话，会话期间：
//   · 翻页手势不启动、不写 bounds；
//   · 不做重排（drop 当下配置已经变了，重排会把还没落位的图标按新格子写一遍）；
// 会话结束后再恢复拖动前的偏移，并补一次落位。
static __weak UIView *GP_dragSourceView = nil;   // 被拖起来的那个图标视图（只读 isDragging）
// 1.7.70：系统那个 UIDragSession。拖动期间用它问真实手指位置（locationInView:）。
//
// 1.7.71：**改成强引用**。1.7.70 这里写的是 __weak，真机报告立刻露馅：
// 「落点：第 3 格（源第 4 格，手指 x 289.0）」—— 289.0 正好是第 4 格的中心，
// 而源就在第 4 格。也就是说手指位置一直在读「图标视图自己的 center」，
// 会话早就被放掉（weak → nil）根本没被问过。
// 而 iOS 16 在 Dock 里拖图标用的是**快照**：原视图原地不动、原地微亮，
// 跟着手指走的是另一份预览。所以「拿视图中心当手指」= 手指永远压在源格上
// ⇒ want 恒等于源 ⇒ 让位表算出来「谁都不动」⇒ 预览正好压在邻居身上。
static id          GP_dragSessionObject = nil;
static id          GP_dropSessionObject = nil;   // 列表那侧的落点会话：手指每动一下就有新坐标
static CGFloat     GP_dragFingerSession = NAN;   // 会话给出的最近一次手指 x（列表坐标系）
static NSInteger   GP_dropEdgeDirection = 0;     // -1 左边缘，+1 右边缘，0 无边缘
static NSTimeInterval GP_dropEdgeSince = 0;      // 进入当前边缘的时间
static NSTimeInterval GP_dropLastFlipAt = 0;     // 上次自动翻页时刻
static NSTimer    *GP_dropEdgeTimer = nil;       // 停在边缘时重复翻页，不依赖手指继续移动
static NSUInteger  GP_dropSessionToken = 0;      // 让旧 session 的延迟翻页任务失效
static NSTimeInterval GP_dropSessionBeganAt = 0;
static NSTimeInterval GP_dropSessionEndedAt = 0;
static BOOL        GP_dropSessionEnded = NO;
static BOOL        GP_dropSessionLive = NO;       // 由原生 drop delegate 确认 session 生命周期
static BOOL        GP_dropPagedDuringDrag = NO;  // 松手保留边缘翻页后的页，而非拖动起始页
// 1.7.71：窗口触摸事件里量到的真实手指位置。这是最贴近「手指在哪」的一条来源 ——
// 会话可能拿不到、视图中心是原地不动的错值，只有触摸点永远是真的。
static CGFloat     GP_dragFingerTouch = NAN;
static NSTimeInterval GP_dragFingerTouchAt = 0;

// ---- 1.7.74：手指位置的「锁存」+「跳变闸门」 ------------------------------
//
// 1.7.73 报告（22:38:29.633）露出的真正病根：手指明明已经拖到 x≈145（want 1、
// 空档开在第 2 格、屏幕上就是这么显示的），25 毫秒后同一次拖拽里又冒出
// 「手指 371.7 / want 4」—— 371.7 正好是这次拖拽**开始那一刻**的坐标。
//
// 也就说：手指离开屏幕之后，拖拽会话的 locationInView: 会回吐「上一次的位置」
// （或者干脆是起点），而这个旧值被当成真手指，want 又算回源格。
// 后续所有环节全跟着错：
//   · 屏幕上的空档被撤销（图标跳回去一下）；
//   · 松手时 GP_finishDragSession 重算 want ⇒ want == 源格 ⇒ 「不用挪」⇒
//     一行「落点」都不记，模型顺序压根没改（报告里从头到尾没有落点行）；
//   · 用户看到的就是「拖过去了，松手又弹回原位」。
//
// 两道闸：
//   ① 跳变闸门：一帧之内手指位移超过 2 个格宽（146pt @ 74pt）且间隔 < 120ms，
//      物理上不可能 —— 判为脏值丢弃，继续用上一次实测（真手快甩一帧也就 40~60pt）；
//   ② 松手冻结：触摸事件进 Ended/Cancelled 那一刻把手指钉死，后面谁回吐旧坐标都不采纳。
static CGFloat        GP_dragFingerAccepted = NAN;   // 最后一次通过闸门的实测手指 x
static NSTimeInterval GP_dragFingerAcceptedAt = 0;
static BOOL           GP_dragFingerFrozen = NO;     // 手已离开屏幕：不再接受新值
// 1.7.74：松手该落第几格 —— **锁存屏幕上最后一个真实空档**，松手时不重算。
// 屏幕上开在哪一格，松手就落在哪一格：所见即所得，也避免被回吐的旧坐标改判。
static NSInteger      GP_dragDropWant = -1;
static CGFloat        GP_dragDropFinger = NAN;
static BOOL           GP_dragCommitted = NO;        // 这次拖拽已经落过位（防重入）
// ---- 1.7.75：位置判定只认我们自己 ------------------------------------------
//
// 用户 2026-12-14 22:52 报告原话：「这个位置判定是按四个判定的，所以会有错位，要解除掉这个」。
// 报告里 7 次拖拽全部落在「第 N 格 = 源格（原地不动）」—— 手指只挪了 20~30pt，
// 按我们 74pt 的格子确实不该换位；可屏幕上却乱了。乱的来源只有一个：
// **系统自己在拖动过程中动过模型顺序**（它按原生 4 列 / 自己的窄格算插入下标），
// 而我们判定「原地不动」就什么都不做，于是它那次乱插就留在模型里 —— 用户看到的就是错位。
//
// 所以：拖动开始那一刻把**模型顺序**整份拍下来，松手时不再问系统插到哪，
// 一律按「开始顺序 + 我们的 want」重建一遍模型。want == 源格时这份重建就是
// **把系统乱插的顺序原样还原**。系统的位置判定从此不参与任何决策。
//
// ---- 1.7.76：拖动期间的「第几格」只有一个权威 = 屏幕上的左右顺序 ----------------
//
// 1.7.73~1.7.75 一直拿**模型数组的下标**当格号：让位（GP_dragSortCenterX）按模型顺序
// 排 j = 0,1,2…，落位（GP_desiredDockOrder）按模型下标插。
// 真机报告 23:02:29 那次露出了致命的一处：手指按在 **x=213（屏幕上第 3 格）**，
// 快照也认「源第 3 格」，可松手时模型里那个图标的**下标是 1** —— 两套编号差一格。
// 于是「want == 源格、本该原地不动」被算成「往右挪一格」，屏幕上就是
// 拖住第 3 个、松手它自己跳到第 2 格：用户说的「错位 / 卡住」。
//
// 模型下标为什么会和屏幕差一格？因为系统在拖动里插过占位、又改过顺序（它按原生 4 列
// 那套窄格算下标），模型被它搅过之后，下标记号就不再等于视觉格号。
//
// 所以这一版把权威换成「拖动开始那一刻，屏幕上从左到右的那份顺序」：
//   · GP_dragVisualIcons —— 按 center.x 排序拍下来的视图序列（含源），整段拖拽期间冻结；
//   · 让位只用这份序列的序号算格号，模型中途怎么变都无所谓（这正是用户要的
//     「系统的位置判定不参与」）；
//   · 松手后的期望顺序也从它来 —— 屏幕上看到的顺序，就是松手后写进模型的顺序。
static NSArray        *GP_dragVisualIcons = nil;    // 1.7.76：拖动开始时「屏幕上从左到右」的图标视图
static NSInteger       GP_dragVisualSource = -1;    // 源在这份序列里的排名（= 源第几格）
static NSArray        *GP_dragOrder0 = nil;         // 拖动开始那一刻的真实图标顺序
static BOOL       GP_dragSession   = NO;
static NSUInteger GP_dragSessionToken = 0;
static CGFloat    GP_offsetBeforeDrag = 0;
static BOOL       GP_offsetValidBeforeDrag = NO;
static NSUInteger GP_dragCountBefore = 0;   // 拖动前 Dock 里有几个图标（用来判断这次是插入还是挪位置）
static NSTimeInterval GP_dragSessionBeganAt = 0;
static NSTimeInterval GP_lastDropAt = 0;    // 上一次拖拽会话结束的时刻（用于「落位期间别抢着重排」）
static BOOL GP_folderHeld = NO;             // 因为「开着文件夹」而主动冻结了 Dock（收起后要补一次重排）

// ---- 1.7.68：Dock 内排序的「让位格」自己算 --------------------------------
//
// 用户反复反馈（1.7.60~1.7.67）：在 Dock 里挪图标，「会去到第二个图标的地方，
// 然后挪动失败回到原位」。根因是**两套网格对不上**：
//   系统摆格用的格宽 = 布局宽度 / 列数（13 个 → 430/13 ≈ 33；9 个 → 47.8；
//   底板宽那一份是 370/9 ≈ 41），我们摆的是每页 5 格 × 74pt。
// 于是手指停在第 3 格、系统按自己的窄格算出第 5 位；它让位动画的终点也在错的格子上。
//
// 换网格不可能：9 个 64pt 图标塞不进 430 宽的一行（要 74×9=666）。
// 所以这一版不去改系统的输入，改**结果**：
//   · 拖拽期间，按手指的实时位置在 74pt 网格上自己开一个让位格（所见即所得）；
//   · 松手后按同一个格号把模型里的顺序改正（moveIcon:toIndex:），
//     系统这次插到第几位都不再要紧。
// 判据全部用「真实图标」（剔除残留占位），和 1.7.64 的格位口径一致。
//
// ---- 1.7.69：让位格改用「实测格位」，并且不再被前面的前提整段拦掉 ----------
//
// 1.7.68 已经按手指开让位格了，但用户装上去仍然是「拎起来的图标压在第二个图标上，
// 谁都不让」。两个原因，都在这版修掉：
//
//   1. 让位表的位置是**算**出来的（rowInset + k × pitch），而图标实际站的格子并不总在那儿。
//      Dock 里图标数少于「每页个数」时（4 个 / 每页 5 个），系统把这一排**居中**摆，
//      第一格中心要再往右挪 (perPage − N) × pitch ÷ 2；分页容器、圆角底板的宽度换算
//      也各带一点误差。算出来的格子整体偏半格，让出来的空档就不在手指底下 ——
//      拎起来的图标正好压在隔壁那一个身上。
//      现在改成：拖动开始那一刻把「每一格的中心 x」**实测**存下来（GP_captureDragSlots），
//      让位一律往实测格位上让。图标原来站哪，空档就开在哪。
//
//   2. 让位表那段写在 GP_pinnedCenterX 的**后半段**，前面几道「稳定态才钉格位」的
//      前提（翻页开关、不满一页居中豁免、列数是否跟上…）只要有一条不成立就直接返回 NAN，
//      让位表整段失效 —— 拖拽期间那几条恰恰一直在跳。现在让位表提前到最前面，
//      只认「确实是 Dock 内的拖拽」这一个条件。
//
// 另外：系统在某些版本上会把被拖的那个从 icons 里摘走（只剩一个占位），
// 于是「源在第几格」当场查不到，want 变成 -1，让位表算出来等于「谁都不动」。
// 这种情况下用拖动开始时刻记下的格号兜底（GP_dragSourceSlot）。
//
// ---- 1.7.70：让位表要有自己的驱动源 --------------------------------------
//
// 1.7.69 的让位表算得对，但**没人驱动**：它挂在 GP_pinnedCenterX 里，只有别人
// 往列表里写 center 时才会顺带刷一次。真机（IMG_7047）证明系统在 Dock 内排序时
// 可以整段只动「被拎起来的那个」和它的占位幽灵，邻居一个 center 都不写 ——
// 于是让位表从没被算过，空档不开，拎起来的图标就压在第二个图标身上。
//
// 这一版把驱动拆出来：
//   · 拖动期间挂一个 CADisplayLink（60fps），每帧自己认人、算让位、摆整排；
//   · 只在「Dock 内确实有图标在拖」时存在，松手立刻 invalidate，不常驻；
//   · 判据不再死认 UIDragInteraction 会话：没有会话但列表里有 isDragging 的图标，
//     同样按排序处理（部分系统版本的 Dock 内换位不建会话）；
//   · 松手那一帧，无会话路径也会按最后一拍的 want 把模型顺序改正
//     （以前只有会话路径做这件事，所以「挪过去又弹回原位」）。
// 每 0.1 秒落一行「让位」日志，真机出问题直接看日志就知道卡在哪一环。
//
// ---- 1.7.74：松手那一刻手指被「回吐成旧坐标」，落位整段没跑 ---------------
//
// 1.7.73 真机报告（22:38:28.5 那次拖拽）逐行读下来只有一处是错的，但足够致命：
//   22:38:29.608  让位：手指 145.0 / want 1 / 源 4     ← 手指已经拖到第 2 格
//   22:38:29.633  让位：手指 371.7 / want 4 / 源 4     ← 25 毫秒后跳回 371.7
// 371.7 不是新位置，就是这次拖拽**起点**的坐标。也就是说手指离开屏幕之后，
// 拖拽会话的 locationInView: 会回吐上一次（甚至起点）的坐标，而这个值被当真了：
//   · 屏幕上的空档被撤销（图标跳回去一下，用户说的「错位」）；
//   · 松手时 GP_finishDragSession 拿这一拍**重算** want ⇒ want == 源格 ⇒
//     判定「不用挪」⇒ 一行「落点」都不记，模型顺序压根没改（这份报告从头到尾
//     没有任何落点行）⇒ 用户看到「拖过去了，松手又弹回原位」。
//
// 再往下挖还有第二个独立 bug：GP_pollDragSessionEnd 从 1.7.68 起就写着，
// 却**一次都没被调用过**。于是 GP_finishDragSession 只在两个时机跑：8 秒超时、
// 或者下一次拖拽开始 —— 落位被拖到「下次拖别的图标」才执行。
//
// 这一版：
//   ① 手指读数过闸门（GP_gateDragFinger）：单帧跳变 > 2 格宽且间隔 < 120ms 判脏、丢弃；
//   ② 触摸进 Ended/Cancelled 时把手指钉死（GP_dragFingerFrozen），之后谁回吐都不采纳；
//   ③ 落点改成**锁存「屏幕上最后一个真实空档」**（GP_dragDropWant），松手不重算 ——
//      屏幕上开在哪一格，松手就落在哪一格，所见即所得；
//   ④ 拖起来 0.5 秒后真正挂上结束轮询，手指一松就收尾（不再等 8 秒 / 不再等下次拖拽）；
//   ⑤ 落位收成一个入口 GP_commitDockReorder，谁先到谁落、落过不落第二次，
//      而且**无论落不落都记一行诊断**（「落位跳过：…」也能看出卡在哪）；
//   ⑥ 诊断面板多一行「手指跳变已拦：旧值 → 新值（多少 ms）」，下次一眼可判。
//
// 回归：tools/test-drag-drop.py 把这段真实时间线重放一遍 —— 1.7.73 得 want 4
// （不落位），1.7.74 得 want 1（落到第 2 格）；即使「手指抬起」事件没发下来、
// 只剩闸门兜底，也守得住。
//
// ---- 1.7.71：手指位置从头到尾就是错的 ------------------------------------
//
// 1.7.70 在真机上的报告（IMG_7048 前后）只有一行关键数据：
//   「落点：第 3 格（源第 4 格，手指 x 289.0）」
// 289.0 正好是第 4 格的中心，而源就在第 4 格 —— 也就是说手指 x 一直在读
// **图标视图自己的 center**。iOS 16 在 Dock 里拖图标用的是**快照**：原视图原地
// 不动、原地微亮，跟着手指走的是另一份预览。于是：
//   手指 x ≡ 源格中心 ⇒ want ≡ source ⇒ 让位表算出来「谁都不动」⇒ 一个空档都不开，
//   预览正好压在邻居身上 —— 就是用户两张截图里的样子。
//
// 为什么 1.7.70 明明加了 locationInView: 还是没用？会话存成了 __weak，
// 方法一返回就被释放，那条分支一次都没进去，静默退回图标中心，报告里看不出来。
//
// 这一版：
//   ① 会话改强引用（拖拽结束才放），并且登记时当场探一次、写进诊断面板；
//   ② 新增最直接的一条来源 —— 旁听窗口的 sendEvent:，从 UITouch 上取
//      -locationInView:（就是手指本身，系统判格用的同一套坐标），只旁听不拦截；
//   ③ GP_dragFingerX 按「触摸事件 > 会话 > 图标中心」取第一手的，
//      取值放宽到三条路，任一条活着就不再用那个原地不动的错值；
//   ④ 让位表改成每帧对照实际站位（不再「意愿没变就不摆」），
//      系统把邻居写回去的下一帧就被拉回来；
//   ⑤ 拖动期间每 0.25 秒往诊断面板记一行「让位：手指 / want / 源 / 表 / 会话」，
//      下次出问题直接点「复制诊断」就能判死在哪一环。
//
// ---- 1.7.72：格号房和表序号房是两套坐标，混着用会把两个图标叠成一坨 ----------
//
// 1.7.71 的手指位置对了（报告里 `会话登记：可问手指=1`、`让位：手指 391.3` 都是真值），
// 但同时又暴露第二层错：让位表是**紧凑**的 —— 系统把源视图搬进拖拽容器后
// `iconViewForIcon:` 认不出它，表从 8 项变 7 项；而格位快照仍是 8 格。
// 老代码拿「表序号 k」当「格号」用，两者从源格之后整体错开一格：
//   · 第 5、6 个图标算出同一个目标中心 ⇒ 屏幕上两个图标精确重叠成一张；
//   · 手指在源格右边时 want 也整体偏一格 ⇒ 空档开在隔壁。
// 现在让位表里每一项额外记住「它**原本**站第几格」（指针反查拖动开始那一刻的快照），
// 让位规则、want 判定全部改在槽位空间里算，表项数不再参与任何坐标计算。
// 报告里还会多一行 `格位快照：…` 和每次 want 变化的 `摆位：want / 源格 / 目标 …`，
// 目标值重复出现就是重叠，一眼可判。
static BOOL    GP_dragDockInternal = NO;   // 这次拖拽是从 Dock 图标上开始的吗
static CGFloat GP_dragLiveX = NAN;         // 被拖图标最近一次的 center.x（超类坐标系，兜底）
static NSInteger GP_dragWantSlot = -1;     // 手指现在压在第几格（真实图标序号，-1 = 未知）
static NSInteger GP_dragSourceReal = -1;   // 被拖图标是第几个真实图标
static NSUInteger GP_dragRealCount = 0;    // 真实图标个数（剔除占位）
static NSUInteger GP_dragOrderCount = 0;   // 让位表里有几项
static void   *GP_dragOrderViews[64];      // 让位表：真实图标视图（不含被拖的那个）
static NSInteger GP_dragOrderOrig[64];     // 让位表：它**原本**站第几格（槽位空间，1.7.71）
// 1.7.69：拖动开始那一拍的格位快照（实测，含系统居中带来的偏移）
static NSUInteger GP_dragSlotCount = 0;    // 快照里几格
static CGFloat    GP_dragSlotX[64];        // 每格中心的实际 x（列表内容坐标系）
static void      *GP_dragSlotViews[64];    // 每格上原本是哪个视图
static NSInteger  GP_dragSourceSlot = -1;  // 被拖的那个原本占第几格（-1 = 不知道）
// 1.7.69：上一次真正摆下去的让位结果（want / 源格 / 格数）。一样就不再摆，
// 变了就立刻把整排摆过去，不等系统来写坐标。
static NSInteger  GP_dragAppliedWant = -2;
static NSInteger  GP_dragAppliedSource = -2;
static NSUInteger GP_dragAppliedCount = 0;

// ---- 1.7.70：让位的「驱动源」自己带一个 --------------------------------
//
// 1.7.68/69 把让位表算得再准也没用 —— 那张表只在**别人写 center 的时候**
// 顺带刷一次（挂在 GP_pinnedCenterX 里）。而系统在 Dock 内排序时，
// 很可能整段动画只碰「被拖的那一个」和它自己的占位幽灵，邻居一个 center 都不写：
//   驱动源 = 0 → 让位表从来没被算过 → 空档不开 → 拎起来的图标压在邻居身上。
// 用户 2026-12-14 截图 IMG_7047 就是这一种：图标压在第二个图标上，谁都不让。
//
// 现在拖动期间挂一个 CADisplayLink（60fps），每帧自己刷让位表并把整排摆过去，
// 完全不依赖系统写不写邻居的坐标。只在「Dock 内正在排序」时存在，松手立刻销毁。
static CADisplayLink *GP_dragGapLink = nil;
static NSUInteger     GP_dragGapTicks = 0;
static NSTimeInterval GP_dragGapLastLog = 0;
static NSTimeInterval GP_dragGapLastTickAt = 0;
static NSTimeInterval GP_dragGapLastDiag = 0;

// ---- 1.7.38：拖入图标后的「落位窗口」 -------------------------------------
//
// 往 Dock 里放 App 时，系统有一段 0.2~0.5 秒的落位动画：新图标从手指位置飞进
// 格子，左右邻居顺手让位。这期间的坐标全是系统算的临时值，我们只要写一次
// center 或 bounds，用户看到的就是「被拽一下」。
//
// 1.7.37 及以前靠 GP_justDropped() 的 0.6 秒窗口躲这个，但有两个洞：
//   · 只保护「列表末尾那个」图标 —— 插在中间时照写不误；
//   · 窗口一过就 layoutIconsNow + 直接写坐标，「啪」一下挪到格子里。
//     那一下就是用户说的「拉扯一下」。
//
// 现在：窗口内一个字节都不碰；窗口结束后用 0.22 秒动画滑回格子 ——
// 差多少都只是滑，不会有硬位移。这也是青叶那版 Dock 丝滑的原因：
// 它的位置由系统布局直接给出，落位过程没有任何人跟动画抢。
static NSTimeInterval GP_insertUntil = 0;
static NSUInteger   GP_insertToken = 0;
static NSMutableSet<NSValue *> *GP_insertedIcons = nil;   // 这一次新进来的图标（指针集合）
static NSUInteger GP_lastInsertIndex = NSNotFound;        // 它落在第几格（收尾时判断可不可见）
static NSMutableArray<NSValue *> *GP_iconSnapshot = nil;  // 上一轮看到的 Dock 图标（指针数组）
static BOOL GP_writesAnimated = NO;   // 收尾滑回时置 YES：写坐标不再关动画

// ---- 1.7.83：落位窗口（原来叫「静默窗口」）--------------------------------
//
// 历史：1.7.79 落位后 0.28 秒硬钉 → 闪；1.7.80 改成「0.30 秒再滑」→ 停一下「卡」；
// 1.7.81 提前到 0.18 秒滑 + 0.50 秒校核 → 真机 1.7.82 报告里每次落位都滑了两遍：
//   41.768 对齐模型：9 个视图（0.2s 动画） → 42.005 系统 relayout 又把整排摆走
//   → 42.100 对齐模型：9 个视图（0.2s 动画）
// 原因：窗口里 GP_pinnedCenterX 一律 return NAN，系统就把它自己那套几何写进来。
//
// 1.7.83 起这个窗口的含义反过来了：模型顺序在 commit 里已经改好，
//   · t=0 当拍就用 0.2 秒动画把整排滑到最终格位（唯一一次动画）；
//   · 窗口内 GP_pinnedCenterX **照常钉模型格位**（跳过让位公式），
//     系统之后每一笔落位写入都被同步改回终点，屏幕上不会有第二次移动；
//   · GP_applyPagingFrames 的图标重摆段在窗口内仍然 return（不重摆整排）；
//   · 0.36 秒后无动画静默校核一次（正常 0 个视图要动）。
static NSTimeInterval GP_dropSettleUntil = 0;

// ---- 1.7.28：打开文件夹前后的 Dock 快照 ----------------------------------
//
// 开文件夹时系统会把整个桌面（含 Dock）缩放转场，期间它自己也会重新布局
// 这个列表。等文件夹收起，如果我们只是「按 i*pitch 重算一遍」，只要期间
// 页宽/pitch 有一点点漂移，图标就会整体挪一下 —— 用户看到的就是
// 「打开文件夹，Dock 动一下」。
// 所以正常状态下每轮布局结束都留一份快照（每个图标的 center + 列表 offset），
// 文件夹收起后按快照精确写回：数量一致时一个像素都不动。
static NSMutableArray<NSValue *> *GP_folderCenters = nil;
static CGFloat    GP_folderOffsetX = 0;
static NSUInteger GP_folderIconCount = 0;
static BOOL       GP_folderSnapshotValid = NO;

static const void *kGPScrollKey = &kGPScrollKey;

static NSUInteger GP_dockIconCount(void);
static BOOL GP_anyIconDragging(UIView *listView);
static BOOL GP_anyIconBeingMoved(UIView *listView);
static BOOL GP_hasAnimatingAncestor(UIView *view);
static BOOL GP_ancestorIsTransformed(UIView *view);
static BOOL GP_justDropped(void);
static BOOL GP_dockIsBusyTransition(UIView *listView);
static BOOL GP_folderIsAnimating(void);
static BOOL GP_dragSessionActive(void);
static BOOL GP_dropSessionActive(void);
static BOOL GP_dockReorderDragActive(void);
static void GP_pollEndedDropSession(NSUInteger token, NSUInteger attempt);
static void GP_clearDropSession(id session);
static void GP_pollDragSessionEnd(NSUInteger token);
static void GP_finishDragSession(void);
static void GP_stopScroll(void);
static CGFloat GP_maxOffset(UIView *listView);
static CGFloat GP_pageStride(UIView *listView);
static CGFloat GP_rowInset(UIView *listView);
static BOOL GP_needsContentClip(UIView *listView);
static NSUInteger GP_livePages(NSUInteger *countOut, NSUInteger *perPageOut);
static void GP_syncContentMask(UIView *listView);
static void GP_setOffset(UIView *listView, CGFloat x);
static void GP_settleOffset(UIView *listView);
static void GP_forceRelayout(UIView *listView);
static void GP_scheduleRelayout(void);
static void GP_applyPagingFrames(UIView *listView, BOOL repositionIcons);
static BOOL GP_viewIsDroppingIntoPlace(UIView *view);
static void GP_scheduleAnimationSettle(UIView *listView);
static void GP_fixWrappedIcons(UIView *listView);
static void GP_applyMetrics(id configuration, const GPDockMetrics *metrics);
static void GP_startVerifyWatch(void);
static BOOL GP_rowGeometryIsOff(UIView *listView, CGFloat *firstOut, NSUInteger *countOut);
static void GP_writeRowCenters(UIView *listView);
static CGFloat GP_pinnedCenterX(UIView *view);
static void GP_refreshDragGap(UIView *listView, BOOL force);
static BOOL GP_dockReorderOngoing(void);
static void GP_updateDragFinger(UIView *listView);
static void GP_dragGapTickerStart(void);
static void GP_dragGapTickerStop(void);
static CGFloat GP_dragFingerX(UIView *listView);
static void GP_clearDragGap(void);
static BOOL GP_moveDockIconToSlot(UIView *listView, UIView *sourceView, NSUInteger wantSlot);
static BOOL GP_placeholderMask(UIView *listView, const uint8_t **maskOut, NSUInteger *countOut);
static void GP_captureVisualOrder(UIView *listView);
static NSInteger GP_wantFromScreen(UIView *listView, CGFloat finger, NSInteger previous);
static void GP_alignViewsToModel(UIView *listView, BOOL animated);
static void GP_settleDockAfterDrop(UIView *listView);
static BOOL GP_inDropSettle(void);
static void GP_syncRowX(UIView *listView);
static void GP_installCenterWriteGuard(void);
static void GP_setViewCenter(UIView *view, CGPoint center);
static BOOL GP_inInsertWindow(void);
static void GP_noteInsertIfNeeded(UIView *listView);
static void GP_glideIconsIntoPlace(UIView *listView);
static void GP_scheduleInsertSettle(UIView *listView);
static id   GP_iconManager(void);
static void GP_primeLayoutProvider(UIView *listView);
static void GP_prepareLayoutForCount(UIView *listView);
static id   GP_hookProviderLayout(id self, SEL _cmd, id location);

#pragma mark - 小工具

static id GP_send(id object, NSString *name) {
    if (!object) return nil;
    SEL selector = NSSelectorFromString(name);
    if (![object respondsToSelector:selector]) return nil;
    @try {
        return ((id (*)(id, SEL))objc_msgSend)(object, selector);
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

static BOOL GP_isDockLocation(id location) {
    if (!location) return NO;
    NSString *text = nil;
    if ([location isKindOfClass:[NSString class]]) {
        text = (NSString *)location;
    } else if ([location respondsToSelector:@selector(description)]) {
        text = [location description];
    }
    return [text containsString:@"Dock"];
}

static BOOL GP_setULong(id object, NSString *name, unsigned long long value) {
    SEL selector = NSSelectorFromString(name);
    if (!object || ![object respondsToSelector:selector]) return NO;
    @try {
        ((void (*)(id, SEL, unsigned long long))objc_msgSend)(object, selector, value);
        return YES;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

static unsigned long long GP_getULong(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    if (!object || ![object respondsToSelector:selector]) return 0;
    @try {
        return ((unsigned long long (*)(id, SEL))objc_msgSend)(object, selector);
    } @catch (__unused NSException *exception) {
        return 0;
    }
}

static BOOL GP_setInsets(id object, NSString *name, UIEdgeInsets insets) {
    SEL selector = NSSelectorFromString(name);
    if (!object || ![object respondsToSelector:selector]) return NO;
    @try {
        ((void (*)(id, SEL, UIEdgeInsets))objc_msgSend)(object, selector, insets);
        return YES;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

static BOOL GP_setIconInfo(id object, NSString *name, GPDockIconImageInfo info) {
    SEL selector = NSSelectorFromString(name);
    if (!object || ![object respondsToSelector:selector]) return NO;
    @try {
        ((void (*)(id, SEL, GPDockIconImageInfo))objc_msgSend)(object, selector, info);
        return YES;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

static BOOL GP_setSize(id object, NSString *name, CGSize size) {
    SEL selector = NSSelectorFromString(name);
    if (!object || ![object respondsToSelector:selector]) return NO;
    @try {
        ((void (*)(id, SEL, CGSize))objc_msgSend)(object, selector, size);
        return YES;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

// 配置里的「计算宽度」。布局用它算间距，优先级：实测底板 > 配置里的合理值 > 屏幕宽。
//
// 1.7.39：这里必须拒绝大于屏幕宽的值。
// 那份配置里的宽度是**我们上一轮写进去的内容宽**（例如 7 个图标 × 86 = 602），
// 不是 Dock 底板宽度（430）。注销/重启后 GP_dockListView 还没拿到，只能退到这条
// 链路；一旦把 602 当页宽，pitch 会算成 120，整排图标当场溢出屏幕 ——
// 用户看到的就是「注销后 Dock 错位」，而且此后每次布局都按错的几何算。
// Dock 底板永远在屏幕内，所以「不超过屏幕宽」是安全且必要的约束。
static CGFloat GP_configWidthValue(id configuration) {
    CGFloat screen = UIScreen.mainScreen.bounds.size.width;
    SEL selector = NSSelectorFromString(@"listSizeForIconSpacingCalculation");
    if (configuration && [configuration respondsToSelector:selector]) {
        @try {
            CGSize size = ((CGSize (*)(id, SEL))objc_msgSend)(configuration, selector);
            if (size.width > 100.0
                && (screen < 100.0 || size.width <= screen + 1.0)) return size.width;
        } @catch (__unused NSException *exception) {
        }
    }
    return screen;
}

// 页宽 = Dock 底板宽度。**不能读列表自己的 bounds**：那份宽度是我们写进布局配置的
// 「算间距内容宽度」，图标越多越宽，读回来再算 pitch 就是自己喂自己
// （1.7.7/1.7.8 卡死的根因；1.7.6 靠 2000pt 封顶只是没炸，但间距已经跑偏）。
// 底板宽度由系统决定，我们从没写过它，所以这条链路天然没有反馈。
//
// 1.7.51：SBDockIconListView 的 bounds 常常是**整屏宽**（430pt），而 Dock 的圆角底板
// 只有 ~370pt —— 系统是在 430 宽的列表上做圆角裁剪，底板居中。
// 我们按 430 算 pitch（每格 86），5 个图标的内容就是 430 宽，比底板宽 60pt，
// 两端各溢出 30pt：用户 2026-12-10 截图 IMG_6958 / IMG_6959 里
// 「有一部分图标超出 Dock 范围」就是这个。按底板宽算（370/5 = 74）后整排在底板内均分。
//
// 底板是列表的**兄弟视图**（SBDockView 里 background 与 iconListView 并列），
// 不在祖先链上，所以要在每层父视图的兄弟里找：宽度明显小于列表、够高、
// 不超出屏幕的最大那一个。
static void   *GP_bgWidthOwner  = NULL;
static CGFloat GP_bgWidthScreen = 0;
static CGFloat GP_bgWidthCached = 0;
// 1.7.54：连同底板**视图本身**一起记住。裁剪框要用它的真实位置，
// 光有宽度不够 —— 见 GP_syncContentMask 的说明。
static void   *GP_bgViewOwner  = NULL;
static void   *GP_bgViewCached = NULL;
static CGFloat GP_bgViewScreen = 0;

static BOOL GP_widthIsListItself(CGFloat width, CGFloat own, CGFloat screen);
static UIView *GP_dockBackgroundView(UIView *listView);

// 页宽的合理性下限：低于这条线的候选一定不是 Dock 圆角底板。
//
// 1.7.58：编辑（抖动）模式下 Dock 会临时多出编辑层/图标容器，其中就有
// 200~280pt 宽的视图。兄弟扫描按「≥ 屏宽 60%、不比列表宽、取最大」去挑，
// 265pt 恰好过关，于是页宽从 370 掉到 265 —— 每格只剩 44pt，
// 而图标仍是 60pt，整排互相压住（2026-12-11 IMG_6991：后几个图标叠成一坨）。
//
// 底板在任何 iPhone 上都 ≥ 屏宽 72%，也不小于列表宽的 75%。两条同时兜底。
static CGFloat GP_minPlausiblePageWidth(CGFloat screen, CGFloat own) {
    (void)own;   // 列表宽可能被我们自己的内容撑过，不能拿它当基准
    CGFloat floorW = (screen > 100.0) ? screen * 0.72 : 0.0;
    if (floorW < 200.0) floorW = 200.0;
    return floorW;
}

static CGFloat GP_dockBackgroundWidth(UIView *listView) {
    if (!listView) return 0.0;
    CGFloat own = listView.bounds.size.width;
    if (!isfinite(own) || own < 150.0) return 0.0;

    // 1.7.67：**记住的底板视图优先，哪怕它这几帧被隐藏**。
    //
    // 「放几个 App / 文件夹进 Dock，再拖回桌面」时，系统会短暂把圆角底板
    // 隐藏（alpha 打到 0），兄弟扫描按「可见」去挑就一个都挑不到，于是一路
    // 兜底成列表宽 430 —— 首格从 67 掉到 43/37，第一个图标被切。
    // 底板视图的 bounds 不会因为隐藏而改变，直接读它。
    {
        UIView *remembered = GP_dockBackgroundView(listView);
        if (!remembered) {
            UIView *raw = (__bridge UIView *)GP_bgViewCached;
            if (raw && GP_bgViewOwner == (__bridge void *)listView && raw.superview) {
                remembered = raw;   // 暂时脱离 window，但还在视图树上
            }
        }
        if (remembered) {
            CGFloat rememberedW = remembered.bounds.size.width;
            CGFloat rememberedMin = GP_minPlausiblePageWidth(UIScreen.mainScreen.bounds.size.width, own);
            if (rememberedW > rememberedMin && rememberedW < own - 2.0) {
                return rememberedW;
            }
        }
    }
    CGFloat screen = UIScreen.mainScreen.bounds.size.width;
    if (!isfinite(screen) || screen < 100.0) screen = 0.0;

    CGFloat best = 0.0;
    NSString *bestName = nil;
    UIView *bestView = nil;
    // Dock 底板至少占屏宽 72%，也不小于列表宽的 75%（见 GP_minPlausiblePageWidth）。
    // 1.7.58：原先只卡 60%，编辑模式里 265pt 的编辑层会混进来，把页宽量小。
    CGFloat minWidth = GP_minPlausiblePageWidth(screen, own);
    UIView *node = listView;
    for (NSUInteger depth = 0; depth < 4 && node; depth++) {
        UIView *parent = node.superview;
        if (!parent) break;
        for (UIView *sibling in parent.subviews) {
            if (sibling == node || sibling == listView) continue;
            if (sibling.hidden || sibling.alpha < 0.05) continue;
            CGFloat w = sibling.bounds.size.width;
            CGFloat h = sibling.bounds.size.height;
            if (!isfinite(w) || !isfinite(h)) continue;
            if (w < minWidth || h < 30.0) continue;
            if (w >= own - 8.0) continue;                 // 不比列表窄 → 不是底板
            if (screen > 0.0 && w > screen + 1.0) continue;   // 超出屏幕的不是底板
            if (w > best) {
                best = w;
                bestName = NSStringFromClass([sibling class]);
                bestView = sibling;
            }
        }
        if (best > 0.0) break;
        node = parent;
    }

    BOOL estimated = NO;
    // 兜底：拿不到底板视图、但列表正好是整屏宽时，按 iPhone Dock 惯用的
    // 左右各 30pt 边距估算。只在「列表 ≈ 屏宽」时用 —— 列表本来就比屏窄，
    // 说明它自己就是底板，不能再往下减。
    if (best <= 0.0 && screen > 0.0 && own > screen * 0.85 && own > 300.0) {
        CGFloat fallback = screen - 60.0;
        if (fallback > 150.0) {
            best = fallback;
            bestName = @"估算（屏宽−60）";
            estimated = YES;
        }
    }

    if (best > 0.0) {
        static void *loggedOwner = NULL;
        static CGFloat loggedWidth = -1;
        if (loggedOwner != (__bridge void *)listView || fabs(loggedWidth - best) > 1.0) {
            loggedOwner = (__bridge void *)listView;
            loggedWidth = best;
            gusing_dockpager_log(@"[DockPager] 底板实测：列表 %.0f，底板 %.0f（%@%@）",
                                 own, best, bestName ?: @"?",
                                 estimated ? @"，估算" : @"");
        }
        // 记下底板视图（估算兜底时没有视图，记 NULL）。
        GP_bgViewOwner = (__bridge void *)listView;
        GP_bgViewScreen = screen;
        GP_bgViewCached = (__bridge void *)bestView;
    }
    return best;
}

// 上次扫到的 Dock 底板视图。只在「查的就是同一个列表、同一个屏宽」时可信。
static UIView *GP_dockBackgroundView(UIView *listView) {
    if (!GP_bgViewCached || !listView) return nil;
    if (GP_bgViewOwner != (__bridge void *)listView) return nil;
    CGFloat screen = UIScreen.mainScreen.bounds.size.width;
    if (fabs(GP_bgViewScreen - screen) > 0.5) return nil;
    UIView *view = (__bridge UIView *)GP_bgViewCached;
    if (!view.window) return nil;
    return view;
}

// 缓存：底板宽一次算好就锁住（列表指针或屏宽变了才重算）。
// 不能每帧扫视图树 —— 这段在 GP_pageStride 的最前面。
static CGFloat GP_dockUsableWidth(UIView *listView) {
    CGFloat screen = UIScreen.mainScreen.bounds.size.width;
    // 1.7.58：缓存的值也要过下限。旧逻辑只要 owner/屏宽没变就直接返回，
    // 一旦某一帧把 265 缓存进来，之后永远用它 —— 整排一直保持「44pt 一格」的重叠态。
    if (GP_bgWidthOwner == (__bridge void *)listView
        && fabs(GP_bgWidthScreen - screen) < 0.5
        && GP_bgWidthCached >= GP_minPlausiblePageWidth(screen, listView ? listView.bounds.size.width : 0.0)
        && !GP_widthIsListItself(GP_bgWidthCached,
                                 listView ? listView.bounds.size.width : 0.0, screen)) {
        return GP_bgWidthCached;
    }
    CGFloat width = GP_dockBackgroundWidth(listView);
    GP_bgWidthOwner = (__bridge void *)listView;
    GP_bgWidthScreen = screen;
    GP_bgWidthCached = width;
    return width;
}

// 1.7.66：**列表自己绝不能被当成底板**。
//
// Dock 的图标列表总是整屏宽（430），圆角底板只有 370。当底板视图在重建的那几帧
// 被隐藏（拖出 Dock / 放文件夹进来时系统会这么干），测量会一路兜底到「列表自己」，
// 于是 页宽=430 → pitch=430/5=86、rowInset=0、首格中心=43；
// 图标左边缘 11 落在底板左沿 30 之外 → 被遮罩切掉 ——
// 用户看到的就是「拖回桌面后第一个图标隐藏一下，然后恢复」。
// 日志里的铁证：`布局：0 个图标 / 4 列` 紧跟着 `写入拦截 center：-330.0 → 43.0`
//（43/129/215… 就是 86 一格），1.8 秒后才回到 67/141/215。
static BOOL GP_widthIsListItself(CGFloat width, CGFloat own, CGFloat screen) {
    if (width < 100.0 || own < 100.0) return NO;
    // 1.7.67：**页宽永远不能比列表宽**。反过来也不成立：列表被撑到 430、
    // 页宽 370 是正常的（列表整屏宽、底板只有 370）。
    // 用户 1.7.66 的日志里 `写入拦截 center：-133.0 → 43.0`（43/129/215…=86 一格）
    // 就是「列表已经缩回 370，页宽却还缓存着 430」那一拍：
    // inset=(370−430)/2<0 → 0，pitch=86，5 个图标写到 43..387，超出 370 的列表。
    if (width > own + 8.0) return YES;
    // 只认「列表正好是整屏宽」这种情形；比屏幕还宽的异常列表走原来的兜底（用屏幕宽）。
    if (screen > 100.0 && (own < screen - 2.0 || own > screen + 8.0)) return NO;
    return width >= own - 2.0;
}

static CGFloat GP_visualDockWidth(UIView *listView) {
    if (!listView || !listView.window) return 0.0;
    // 1.7.51：优先用圆角底板宽度（图标不能跑出这条底板）。
    CGFloat background = GP_dockUsableWidth(listView);
    if (background > 100.0) return background;

    CGFloat screen = UIScreen.mainScreen.bounds.size.width;
    CGFloat own = listView.bounds.size.width;
    if (!isfinite(own)) return 0.0;
    if (!isfinite(screen) || screen < 100.0) screen = 0.0;

    CGFloat width = 0.0;
    CGFloat floorW = GP_minPlausiblePageWidth(screen, own);
    UIView *node = listView.superview;
    for (NSUInteger depth = 0; node && depth < 5; depth++, node = node.superview) {
        CGFloat w = node.bounds.size.width;
        // 1.7.58：同样卡页宽下限 —— 编辑模式的编辑层比底板窄得多，
        // 一旦被当祖先容器采用，整排会被压到 44pt 一格（IMG_6991 的重叠）。
        if (!isfinite(w) || w < floorW) continue;
        if (screen > 0.0 && w > screen + 1.0) continue;   // 超出屏幕的不是底板
        // 容器不比列表窄（甚至同宽），说明它是跟着我们写的内容宽度走的，继续往外找。
        if (own >= 100.0 && w >= own - 2.0) continue;
        width = w;
        break;
    }
    if (width >= 100.0) return width;
    // 找不到底板：只接受没被我们撑过的自身宽度，否则用屏幕宽兜底。
    // 1.7.66：列表≈屏宽时它一定不是底板，宁可返回 0 让上层沿用已确认的页宽，
    // 也不要把 430 当成页宽（pitch 会变成 86，首格被切）。
    if (GP_widthIsListItself(own, own, screen)) {
        static NSTimeInterval lastListLog = 0;
        NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
        if (now - lastListLog > 2.0) {
            lastListLog = now;
            gusing_dockpager_log(@"[DockPager] 量到的 %.0f 就是列表自己（整屏宽），已丢弃，沿用页宽 %.0f",
                                 own, GP_visualWidth);
        }
        return 0.0;
    }
    if (own >= 100.0 && (screen <= 0.0 || own <= screen + 1.0)) return own;
    return screen;
}

// 重新量一次底板宽度，变了就排重排。返回是否变了。
// 主屏是否处于编辑（抖动）模式。
// 编辑模式下 Dock 会临时生成编辑层/图标容器，视图层级和平时完全不同，
// 这时去扫底板只会量到错的宽度（1.7.58 前就是这样把页宽量成 265 的）。
static BOOL GP_dockIsEditing(void) {
    static SEL editingSel = NULL;
    if (!editingSel) editingSel = NSSelectorFromString(@"isEditing");
    if (!editingSel) return NO;
    id manager = GP_iconManager();
    if (manager && [manager respondsToSelector:editingSel]) {
        @try {
            return ((BOOL (*)(id, SEL))objc_msgSend)(manager, editingSel);
        } @catch (__unused NSException *exception) {
            return NO;
        }
    }
    UIView *listView = GP_dockListView;
    if (listView && [listView respondsToSelector:editingSel]) {
        @try {
            return ((BOOL (*)(id, SEL))objc_msgSend)(listView, editingSel);
        } @catch (__unused NSException *exception) {
            return NO;
        }
    }
    return NO;
}

static BOOL GP_refreshVisualWidth(UIView *listView) {
    if (!listView) return NO;
    // 编辑态一律沿用已知页宽：这时量到的 265 / 280 之类都不是底板。
    if (GP_dockIsEditing()) return NO;
    // 开/关文件夹的转场期间不重新量：宁可沿用上一份已确认的页宽，
    // 也不要让转场中的几何去改 pitch —— 那会把整排图标按错误间距重排。
    // 注意这里必须用 GP_dockIsBusyTransition：文件夹的缩放是给桌面容器上 transform，
    // animationKeys 读不到，只看祖先动画是拦不住的。
    if (GP_dockIsBusyTransition(listView)) return NO;
    CGFloat width = GP_visualDockWidth(listView);
    if (width < 100.0) return NO;
    // 1.7.58：页宽绝不能「突然变窄」。编辑模式里多出来的容器一旦被当成底板，
    // 页宽会从 370 掉到 265，每格 44pt、图标 60pt，整排直接叠住（IMG_6991）。
    // 这里两道闸：低于合理下限的直接丢；比上一次缩水超过 15%（且屏幕没换）也丢。
    CGFloat screen = UIScreen.mainScreen.bounds.size.width;
    CGFloat floorW = GP_minPlausiblePageWidth(screen, listView.bounds.size.width);
    if (width < floorW) {
        static NSTimeInterval lastFloorLog = 0;
        NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
        if (now - lastFloorLog > 2.0) {
            lastFloorLog = now;
            gusing_dockpager_log(@"[DockPager] 量到 %.0f 的「页宽」低于下限 %.0f，已丢弃（不是底板）",
                                 width, floorW);
        }
        return NO;
    }
    BOOL sameScreen = (GP_visualScreenW < 100.0) || fabs(screen - GP_visualScreenW) < 0.5;
    if (GP_visualWidth > 100.0 && sameScreen && width < GP_visualWidth * 0.85) {
        static NSTimeInterval lastShrinkLog = 0;
        NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
        if (now - lastShrinkLog > 2.0) {
            lastShrinkLog = now;
            gusing_dockpager_log(@"[DockPager] 页宽突然缩水 %.0f → %.0f，已拒绝（保持原页宽）",
                                 GP_visualWidth, width);
        }
        return NO;
    }
    // 换成另一块屏幕（旋转 / 外接）才允许页宽大幅变化，记下新基准。
    if (!sameScreen) GP_visualScreenW = screen;
    BOOL changed = (GP_visualWidth < 100.0 || fabs(GP_visualWidth - width) > 1.5);
    if (changed) {
        if (GP_visualWidth > 100.0) {
            gusing_dockpager_log(@"[DockPager] 底板可视宽 %.0f → %.0f（以 Dock 底板实测为准）",
                                 GP_visualWidth, width);
        }
        GP_visualWidth = width;
        GP_visualScreenW = screen;
    }
    // 页宽永远跟着底板走：这是所有几何（每格宽、图标尺寸、翻页步进）的唯一基准。
    if (GP_visualWidth > 100.0 && fabs(GP_pageWidth - GP_visualWidth) > 1.5) {
        GP_pageWidth = GP_visualWidth;
        changed = YES;
    }
    return changed;
}

#pragma mark - 每页几个 / 尺寸计算

// 设置面板里「Dock 显示个数」= 一页放几个。0 / 非法值 = 自动（不分页，全部排一行）。
static NSUInteger GP_perPageIcons(void) {
    @try {
        NSUInteger value = [[GUsingDockPagerConfig gusing_dockpager_shared] gusing_dockpager_perPage];
        if (value >= 3 && value <= 8) return value;
    } @catch (__unused NSException *exception) {
    }
    return 0;   // 自动
}

// 图标固定占多少宽。count 个图标 + (count-1) 个间距正好铺满 inner。
//
// inner 是**已经扣掉左右内边距**的可用宽度。别再在这里减一次 ——
// 1.6.x 就是这里减了一次、配置里的「算间距用宽度」又没减，
// 系统把内边距和宽度各算一遍，5 个图标时整排比屏幕还宽 70pt，
// 最后一个图标被屏幕右缘切掉（2026-11-18 录屏 IMG_6179）。
static void GP_metricsForCount(NSUInteger count, CGFloat inner,
                               CGFloat *outIcon, CGFloat *outGap) {
    CGFloat usable = inner;
    if (usable < 120.0) usable = inner > 120.0 ? inner : 320.0;
    CGFloat icon = GP_ICON_MAX;
    CGFloat gap = GP_GAP_MAX;

    if (count > 0) {
        icon = (usable - (CGFloat)(count - 1) * gap) / (CGFloat)count;
        if (icon > GP_ICON_MAX) {
            icon = GP_ICON_MAX;
            gap = count > 1 ? (usable - icon * (CGFloat)count) / (CGFloat)(count - 1) : 0.0;
        } else if (icon < GP_ICON_MIN) {
            icon = GP_ICON_MIN;
            gap = count > 1 ? (usable - icon * (CGFloat)count) / (CGFloat)(count - 1) : 0.0;
            if (gap < 0.0) gap = 0.0;
        }
        // 兜底：图标 × 个数本身就超过可用宽度时，说明图标最小值都放不下了。
        // 这里必须把图标再压回 usable/count，否则总宽超出去 = 最后一个被挤到下一行
        // 或者直接压在别人身上（用户说的「叠在一起」）。
        if (count > 0 && icon * (CGFloat)count > usable) {
            icon = usable / (CGFloat)count;
            gap = 0.0;
        }
    }

    // 设置里的「图标大小」滑杆（80%~120%）。放不下时自动退回，绝不重叠。
    CGFloat scale = 1.0;
    @try {
        scale = [[GUsingDockPagerConfig gusing_dockpager_shared] gusing_dockpager_iconScale];
    } @catch (__unused NSException *exception) {
        scale = 1.0;
    }
    if (scale < 0.8) scale = 0.8;
    if (scale > 1.2) scale = 1.2;
    if (fabs(scale - 1.0) > 0.001 && count > 0) {
        CGFloat scaled = icon * scale;
        if (count > 1) {
            CGFloat remain = (usable - scaled * (CGFloat)count) / (CGFloat)(count - 1);
            if (remain < 0.0) {
                scaled = usable / (CGFloat)count;   // 放大到放不下就跟可用宽度对齐
                remain = 0.0;
            }
            gap = remain;
        } else if (scaled > usable) {
            scaled = usable;
        }
        icon = scaled;
    }

    if (outIcon) *outIcon = icon;
    if (outGap) *outGap = gap;
}

// 多页时一共给几列。
//
// 1.7.37 回到「平移」几何：**多页时列数 = 实际图标数**，内容宽 = 图标数 × pitch。
// 内容宽比容器宽多少，就能平移多少 —— 一格一格地滑，而不是整页跳。
//
// 为什么列数必须正好等于图标数、不能多留一格：
//   系统对「这一排没占满 columns」的处理是**按容器宽整排居中**。
//   真机实测（frida 连续采样，2026-12-08）：7 个图标、列数 10、容器宽 430、
//   图标 64 / 间距 22，系统把整排摆成 -43 / 43 / 129 / … / 473，
//   -43 = (430 - (7*64 + 6*22)) / 2 + 32。
//   第一个图标被顶出屏幕左边缘，就是用户说的「打开文件夹时往前顶掉一个 App」。
//   列数 = 图标数 → 系统判「排满」→ 首格恒为 pitch/2，那个中间状态根本不会产生。
//
// 为什么不能取 perPage：装不下超出的图标，系统会把多余的折到第二行；
//   两行垂直居中进 106pt 高的列表后第一行跑出 y<0（1.7.24 的翻车，
//   截图 IMG_6541「只显示半截、而且滑不动」）。
//
// 单页（含「Dock 显示个数」大于图标数）仍然按 perPage 列排，保持原生外观。
static NSUInteger GP_pagedColumns(NSUInteger count, NSUInteger perPage) {
    if (perPage == 0) return count;
    NSUInteger pages = (count + perPage - 1) / perPage;
    if (pages < 1) pages = 1;
    // 1.7.35：多页时列数 = 实际图标数（至少 perPage）。
    //
    // 真机实测（frida 连续采样，2026-12-08）：7 个图标、列数 10、容器宽 430、
    // 图标 64 / 间距 22，系统把这排摆成 -43 / 43 / 129 / … / 473。
    //   -43 = (430 - (7*64 + 6*22)) / 2 + 32
    // 也就是「这一行没排满 → 按容器宽整排居中」。第一个图标被顶出屏幕左边缘，
    // 这就是用户说的「打开文件夹时往前顶掉一个 App」。
    //
    // 只要 columns > 实际图标数，系统就一定会居中。此时任何事后补坐标都只是拉锯：
    // 我们补回 pitch/2、系统下一轮布局又居中一次，中间那几十毫秒就是
    // 「Dock 会闪一下然后自动恢复」。1.7.34 的自愈把「不恢复」修好了，
    // 但闪动本身是补丁动作留下的痕迹。
    //
    // 让 columns 正好等于图标数 → 系统判「排满」→ 首格恒为 pitch/2。
    // 那个中间状态根本不会产生，也就不需要补。
    // 单页（含「Dock 显示个数」大于图标数）仍然按 perPage 列排，保持原生居中外观。
    if (pages > 1) {
        return count > perPage ? count : perPage;
    }
    // 1.7.55：单页仍然「固定 perPage 列」——用户 2026-12-11 明确要求
    // 「还是按选择的（设置里的个数）来，6 个的时候保持现在这样」。
    // 不满一页的那几个图标交给系统居中，图标大小只由设置决定，不随实际个数变。
    NSUInteger columns = pages * perPage;
    if (columns < count) columns = count;   // 防御：perPage 为 0 或算错时不死锁
    return columns;
}

// 每格宽 = 页宽 / perPage。
//
// 单页时列数也固定成 perPage（用户要求「按设置里的个数来」），所以全场景都是
// 页宽 / perPage —— 和 1.7.53 的口径一致。集中成一个函数，是为了让「列数」与
// 「格宽」永远出自同一份口径，不再各处手写除法。
static CGFloat GP_pitchFor(NSUInteger columns, NSUInteger perPage, CGFloat pageWidth, NSUInteger pages) {
    if (!(pageWidth > 100.0)) return 0.0;
    NSUInteger slots = (perPage >= 3) ? perPage : (columns > 0 ? columns : 4);
    return pageWidth / (CGFloat)slots;
}

// 设置里的「Dock 显示个数」（perPage）是**硬约束**：图标数一旦超过它，就必须
// 按「每页 perPage 个」分页，而不是把多出来的挤进同一屏。
//
// 这件事不能交给「翻页」开关去决定。开关关掉时，1.7.21~1.7.24 会落到下面的
// 「单页均分」分支，把 8 个图标塞进 430pt：图标从 64 缩到 40 多，内边距归零；
// 而这一分支的「算间距宽度」又少给了左右内边距（见下方 listWidth 注释），
// 系统算出来的间距是负数 → 判定「放不下」→ 折成两行；两行被垂直居中在
// 106pt 高的列表里，第一行跑到 y<0，GP_applyPagingFrames 又拿第一行的 y
// 当整排基准，把 8 个图标全搬到 Dock 上方 —— 2026-11-27 录屏 IMG_6540、
// 截图 IMG_6541 那个「最后只显示半截、而且滑不动」就是这条链路。
// 同时 GP_pagesTotal 还是 1、GP_maxOffset 恒 0，连手势都没得滑。
//
// 所以：perPage 只要大于原生列数、图标数又超过了它，无条件分页。
// 「翻页」开关此后只负责「要不要挂手势」，不再改变几何。
static BOOL GP_perPageIsHardLimit(NSUInteger count, NSUInteger perPage) {
    NSUInteger native = GP_nativeColumns > 0 ? GP_nativeColumns : 4;
    if (perPage < 3 || perPage > 8) return NO;
    if (perPage <= native) return NO;   // 没设、或设得比原生还小 —— 按原生走
    return count > perPage;
}

// 1.7.59：这个图标对象是不是系统在拖拽时临时插进来的「占位图标」。
//
// 真机日志（2026-12-09 00:13:49）：
//   图标拖拽开始，暂停 Dock 翻页（偏移 0，6 个图标）
//   Dock 布局：7 个图标 → 7 列 ...
// 拖一个 Dock 图标时，SpringBoard 会先把一个占位对象塞进 icons 数组，
// 数量变成 N+1；放开后它又被摘掉。它**占一个格子**（就是手指下面那个空格），
// 但不算真实图标 —— 任何「按个数算页数/列数」的地方都必须先把它认出来。
// 1.7.67：图标身份串，只用于把 Dock 的顺序打进日志（排查「挪了位置不生效」）。
// 依次试几个常见字段，都没有就退回类名 —— 绝不能因为取不到就抛异常。
static BOOL GP_iconIsPlaceholder(id icon);

static NSString *GP_iconToken(id icon) {
    if (!icon) return @"-";
    if (GP_iconIsPlaceholder(icon)) return @"占位";
    for (NSString *name in @[@"uniqueIdentifier", @"applicationBundleIdentifier", @"bundleIdentifier"]) {
        SEL sel = NSSelectorFromString(name);
        if (![icon respondsToSelector:sel]) continue;
        @try {
            id value = ((id (*)(id, SEL))objc_msgSend)(icon, sel);
            if ([value isKindOfClass:[NSString class]] && [(NSString *)value length] > 0) {
                NSString *text = (NSString *)value;
                return [text length] > 18 ? [text substringToIndex:18] : text;
            }
        } @catch (__unused NSException *exception) {
        }
    }
    return NSStringFromClass([icon class]);
}

// Dock 当前顺序（最多 14 个），逗号分隔。
static NSString *GP_dockOrderFingerprint(UIView *listView) {
    id icons = GP_send(listView, @"icons");
    SEL countSel = @selector(count), atSel = @selector(objectAtIndex:);
    if (!icons || ![icons respondsToSelector:countSel] || ![icons respondsToSelector:atSel]) return @"?";
    NSUInteger n = 0;
    @try {
        n = ((NSUInteger (*)(id, SEL))objc_msgSend)(icons, countSel);
    } @catch (__unused NSException *exception) {
        return @"?";
    }
    if (n > 14) n = 14;
    NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithCapacity:n];
    for (NSUInteger i = 0; i < n; i++) {
        id icon = nil;
        @try {
            icon = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(icons, atSel, i);
        } @catch (__unused NSException *exception) {
            break;
        }
        [parts addObject:GP_iconToken(icon)];
    }
    return [parts componentsJoinedByString:@","];
}

static BOOL GP_iconIsPlaceholder(id icon) {
    if (!icon) return NO;
    @try {
        SEL sel = NSSelectorFromString(@"isPlaceholder");
        if ([icon respondsToSelector:sel]) {
            if (((BOOL (*)(id, SEL))objc_msgSend)(icon, sel)) return YES;
        }
        NSString *cls = NSStringFromClass([icon class]);
        if (cls.length > 0
            && [cls rangeOfString:@"Placeholder" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            // 诊断：第一次见到占位图标时把类名留下来，确认判据真的命中。
            static NSString *loggedClass = nil;
            if (![cls isEqualToString:loggedClass]) {
                loggedClass = cls;
                gusing_dockpager_log(@"[DockPager] 识别到排序占位图标：%@（不计入真实数量）", cls);
            }
            return YES;
        }
    } @catch (__unused NSException *exception) {
        return NO;
    }
    return NO;
}

// 真实图标数（不含排序时系统插进来的占位）。
static NSUInteger GP_dockRealIconCount(void) {
    UIView *listView = GP_dockListView;
    id icons = listView ? GP_send(listView, @"icons") : nil;
    if (!icons || ![icons respondsToSelector:@selector(count)]) return GP_dockIconCount();
    NSUInteger total = 0;
    @try {
        total = ((NSUInteger (*)(id, SEL))objc_msgSend)(icons, @selector(count));
        if (total > 64) total = 64;
        NSUInteger real = 0;
        for (NSUInteger i = 0; i < total; i++) {
            id icon = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(icons, @selector(objectAtIndex:), i);
            if (!icon) continue;
            if (GP_iconIsPlaceholder(icon)) continue;
            real++;
        }
        return real;
    } @catch (__unused NSException *exception) {
        return GP_dockIconCount();
    }
}

// 算这一轮该怎么排。
//
// pages == 1：和原生一样 —— 左右各留 35，N 个图标均分，铺满一屏。
// pages > 1 ：按「每页 perPage 个」定图标尺寸与间距，
//             列表视图总宽 = N 个图标 + (N-1) 个间距，
//             一页步进 = perPage*(图标 + 间距)，
//             于是每一页的图标都正好从页面左边缘 35 处开始，翻页不会漂移。
static GPDockMetrics GP_metricsForDock(NSUInteger total, NSUInteger perPage, CGFloat pageWidth) {
    GPDockMetrics m;
    memset(&m, 0, sizeof(m));

    NSUInteger native = GP_nativeColumns > 0 ? GP_nativeColumns : 4;
    // 预留的是本次搬入后的最低数量，不把已经插入的图标再加一遍。
    NSUInteger count = MAX(total, GP_extraSlots);

    // 1.7.59：Dock 内部排序 —— 把「N 个真实图标 + 1 个占位」压进同一页。
    //
    // 排序时占位图标会让 count 变成 N+1。如果照常按「一页 perPage 格」排，
    // pages 会算成 2、columns 变成 N+1、内容宽 = (N+1)×pitch > 底板宽，
    // 系统把这排居中后最后一个图标落到屏幕外，我们再去钉格位就是整排乱跳
    //（IMG_6997「挪动排序会乱、不好摆放」）。
    // 这里改成 count 格均分整条底板：一行放得下，空格子跟着手指走，
    // 松手（占位摘掉）就自动回到原来的 perPage 口径。
    //
    // 1.7.60：跨页排序也要压（真实 6~11 个、每页 5 个才是用户最常撞的场景）。
    // 1.7.59 只压「本来一页装得下」的，真实 9 个 / 每页 5 时压缩不生效，
    // 排序又回到两页那套几何 —— 用户日志里那行「压缩一页=0」就是这个。
    // 能压多少格完全由底板上限决定：一格至少要留 GP_REORDER_MIN_SLOT 宽，
    // 否则图标会互相压住，那就宁可不压（退回分页）。
    NSUInteger reorderSlots = (NSUInteger)floor(pageWidth / GP_REORDER_MIN_SLOT);
    if (reorderSlots < 3) reorderSlots = 3;
    if (GP_reorderCompressed && perPage >= 3 && perPage <= 8
        && count > 0 && count <= reorderSlots) {
        CGFloat pitch = pageWidth / (CGFloat)count;
        // 排序时的图标不必守 30pt 下限（那是正常布局的点按下限）：
        // 挤进一行时用 pitch-4，最低 26，保证既不重叠也还能看清。
        CGFloat icon = pitch - 4.0;
        if (icon > GP_ICON_MAX) icon = GP_ICON_MAX;
        if (icon < 26.0) icon = 26.0;
        CGFloat gap = pitch - icon;
        if (gap < 0.0) gap = 0.0;
        NSUInteger slots = count;
        m.columns = slots;
        m.perPage = perPage;
        m.pages = 1;
        m.paged = YES;
        m.icon = icon;
        m.gap = gap;
        m.inset = gap * 0.5;
        m.listWidth = pageWidth;
        m.stride = pageWidth;
        // 诊断：只在参数变化时打一条，免得每趟布局刷屏。
        static NSUInteger loggedSlots = 0;
        static CGFloat loggedPitch = 0;
        if (slots != loggedSlots || fabs(pitch - loggedPitch) > 0.5) {
            loggedSlots = slots;
            loggedPitch = pitch;
            gusing_dockpager_log(@"[DockPager] 排序几何：%lu 个（含占位）/ 每页 %lu → %lu 格 × %.1f，图标 %.1f，页宽 %.0f",
                                 (unsigned long)count, (unsigned long)perPage,
                                 (unsigned long)slots, pitch, icon, pageWidth);
        }
        return m;
    }

    // 1.7.0：翻页模式。
    //
    // 一页 perPage 个，页宽 = Dock 底板可视宽。关键是**每格宽度 P 必须正好等于
    // 页宽 / perPage**：这样第 p 页刚好从第 p*perPage 个图标开始，
    // 翻页只需把 bounds.origin.x 挪整数个页宽，图标永远不会半格错位。
    //
    // 图标尺寸 = P - 间距，但不超过原生 64（不够就自动加间距，排满了也不放大）。
    //
    // 用的是 count >= perPage（不是 >）：正好一页满的时候也按这套几何排，
    // 图标尺寸和「多出第 perPage+1 个」之后完全一样，拖第 7 个进去时整排
    // 不会突然缩一圈再重排 —— 那种突变就是用户说的「添加的时候会错位」。
    //
    // 1.7.16：perPage 大于原生列数（例如「Dock 显示个数 = 5」）时，**还没满一页也按
    // perPage 列排**。这样 4 个图标时就已经是 5 格的尺寸和间距，拖入第 5 个时
    // 列数、图标尺寸、间距、列表宽度一个都没变，provider 命中同一个布局对象，
    // 系统不会在 drop 动画里换布局、整页重建图标（那正是用户看到的「乱闪」）。
    // 参考录屏 IMG_6430：另一个插件在 4 个图标时就按 5 格排，插入第 5 个全程无闪。
    // 翻页关掉时，一页能装下的图标也必须用这套几何：否则 4→5 仍会在 drop 时换布局。
    // 超过一页才必须靠翻页，翻页关掉就回落到「单页均分」把所有图标都摆出来。
    // 只要 Dock 里有图标就固定成 perPage 列（哪怕只剩 1 个），这样任何「少一个/多一个」
    // 都不会触发列数变化；只有超过一页、且翻页关掉时才回落到单页均分。
    // 1.7.55：保持 1.7.53 的口径 —— 单页也固定 perPage 列（用户 2026-12-11：
    // 「还是按选择的来，6 个的时候保持现在这样就好了」）。
    // 不满一页的那几个图标交给系统居中，图标大小只由设置的数量决定。
    BOOL stablePage = (perPage > native && count > 0
                       && (GP_pagingOn || count <= perPage
                           || GP_perPageIsHardLimit(count, perPage)));
    if (perPage >= 3 && perPage <= 8
        && (stablePage || (GP_pagingOn && count >= perPage && count > GP_nativeColumns))) {
        // 列数与页数都按**真实图标数**算，不掺 GP_extraSlots（拖入预留）。
        // 预留只对「单页/原生」有意义；一旦列数大于真实图标数，系统就会把整排居中 ——
        // 那是 1.7.35 要根除的那个中间状态（首格 p7 个图标被摆成 -43）。
        NSUInteger columns = GP_pagedColumns(total, perPage);
        NSUInteger pages = (total + perPage - 1) / perPage;
        if (pages < 1) pages = 1;
        // 每格宽：多页时一页固定 perPage 格（内容 = count×pitch，可以平移）；
        // 单页同样固定 perPage 格（用户要求「按设置里的个数来」），
        // 不满一页时由系统整排居中，图标大小不随实际个数变化。
        CGFloat pitch = GP_pitchFor(columns, perPage, pageWidth, pages);
        CGFloat gap = 10.0;
        if (pitch - gap > GP_ICON_MAX) gap = pitch - GP_ICON_MAX;   // 图标封顶原生大小
        CGFloat icon = pitch - gap;
        if (icon < GP_ICON_MIN) { icon = GP_ICON_MIN; gap = pitch - icon; if (gap < 0.0) gap = 0.0; }

        m.columns = columns;
        m.perPage = perPage;
        m.pages = pages;
        m.paged = YES;
        m.icon = icon;
        m.gap = gap;
        // 算间距用的宽度：系统拿到这份宽度后，会**先扣掉左右内边距（各 gap/2）**，
        // 再用剩下的宽度在 columns 个图标之间均分 —— 也就是说系统要的是「含内边距的总宽」，
        // 不是内容宽。
        //
        // 1.7.20 及以前这里减了一个 gap，等于把内边距扣了两遍：
        //   columns=6 时给 494，系统扣成 472，472 = 6×64 + 5×17.6 → 每格 81.6。
        //   于是 6 个图标被摊进 470pt，而 Dock 只有 430pt，两边各溢出 20pt：
        //   第一个被左边缘切掉、最后一个顶住右边缘，中间还空出一格 ——
        //   2026-11-26 用户截图 IMG_6498 就是这个（frida 实测每格 81.33）。
        // 5 个图标时刚好凑成 430，所以这个问题一直藏到第 6 个图标才露头。
        //
        // 1.8.0：把「屏幕真正要的格」直接写进系统布局的度量，不再靠事后钉 center 补 30pt。
        //
        // 屏幕上的格：整条列表宽 hostW（430）、底板可视宽 pageWidth（370），
        // 所以整排要从 origin = (hostW - pageWidth)/2 = 30 开始；
        // 第 k 格中心 = origin + k×pitch + pitch/2（67,141,215,…）。
        //
        // 系统算图标位置用的是它自己的公式：
        //   spacing = (W - insetL - insetR - columns×icon) / (columns - 1)
        //   第 0 个中心 = insetL + icon/2
        // 以前配置写的是 inset = gap/2 = 5、W = columns×pitch = 666：
        // 系统摆出来是 37,111,185…，我们再用写入拦截 +30 掰成 67 —— 系统自己
        // 却一直以为图标在 37 那套格上。拖动排序的插位计算用的就是它以为的那套坐标，
        // 于是它判出来的落点总和我们屏幕上的格差一截，再靠让位公式/落位硬搬去补，
        // 就出现「闪、卡、挪不动、系统把它放到第 8 格」这一连串。
        //
        // 现在令 inset = origin + gap/2、W = columns×pitch + 2×origin：
        //   spacing = ((columns×pitch + 2×origin) - 2×origin - gap - columns×icon)/(columns-1)
        //           = (columns×(icon+gap) - gap - columns×icon)/(columns-1) = gap ✓
        //   第 0 个中心 = origin + gap/2 + icon/2 = origin + pitch/2 ✓
        // 也就是系统原生布局算出来**正好**是 67,141,215,… —— 和屏幕一模一样，
        // 不需要任何写入拦截，系统自己的拖拽让位/落位动画直接落在我们的格子上。
        {
            CGFloat hostW = 0.0;
            if (GP_dockListView) hostW = GP_dockListView.bounds.size.width;
            if (!(hostW > 100.0)) hostW = UIScreen.mainScreen.bounds.size.width;
            CGFloat origin = 0.0;
            if (hostW > 100.0 && pageWidth > 100.0) {
                origin = (hostW - pageWidth) * 0.5;
                if (origin < 0.5) origin = 0.0;
                if (origin > 100.0) origin = 0.0;   // 异常值：不偏移
            }
            m.inset = origin + gap * 0.5;
            m.listWidth = pitch * (CGFloat)columns + origin * 2.0;
        }
        m.stride = pageWidth;
        return m;
    }

    // 单页：一律只排一行（不翻页）。
    //
    // 列数 = max(实际图标数, 原生 4)。图标尺寸按列数均分整条可用宽度 ——
    // 列数越多图标越小，这是「放得下」的唯一保证；间距最小 0，
    // 绝不出现负间距（负间距就是之前那个「图标叠在一起」）。
    //
    // 1.6.1：封顶 10 列。一行最多就这么多 —— 再多图标会小到点不准，
    // 而且 11 个 × 最小 30pt 已经超过 Dock 可用宽度，硬排就会重叠。
    //
    // 1.7.50：列数只按**真实图标数**算，不掺 GP_extraSlots。
    // 以前用 count（含搬图标预留）→ 设置 5 个、实际 4 个时，只要预留过一格，
    // 列数就变成 5，整排又停在前 4 格。现在 4 个就 4 列，系统把间距撑开铺满。
    NSUInteger columns = total;
    if (columns < native) columns = native;
    if (columns > GP_MAX_COLUMNS) columns = GP_MAX_COLUMNS;

    m.columns = columns;
    m.perPage = columns;
    m.pages = 1;

    // 可用宽度 = 页宽 - 左右内边距。这份宽度只用来算图标尺寸和间距。
    CGFloat inner = pageWidth - GP_INSET * 2.0;
    if (inner < 120.0) inner = pageWidth;

    CGFloat icon = 0, gap = 0;
    GP_metricsForCount(columns, inner, &icon, &gap);
    m.icon = icon;
    m.gap = gap;
    m.inset = GP_INSET;
    // 喂给 setListSizeForIconSpacingCalculation: 的必须是**含左右内边距的总宽**，
    // 不是内容宽 —— 系统拿到它会先扣掉 2×(内边距) 再在 columns 个图标之间均分。
    //
    // 1.7.21~1.7.24 这里给的是 inner（已经扣过 35+35），系统又扣一遍：
    //   430 宽 / 8 个图标 → 给 360 → 系统算 (360 - 70 - 8×40)/7 = -4.3，
    //   负间距在系统眼里就是「排不下」，于是把这排折成两行。
    //   而 106pt 高的列表装不下两行，系统就垂直居中溢出：第一行 y<0、
    //   第二行压到列表下沿。我们的 GP_applyPagingFrames 拿第一行的 y 当整排
    //   基准，把 8 个图标全搬到 y<0 —— 用户看到的就是「只露出半截」。
    //   5 个图标时走的是上面的翻页分支（inner 恰好等于 pageWidth-70 而图标封顶 64），
    //   所以这个问题一直藏到「超过设置的数量」才露头，和 IMG_6540 完全对得上。
    m.listWidth = pageWidth;
    m.stride = pageWidth;
    return m;
}

// provider（GP_metricsForDock）对这份图标数会用的列数，分支判断必须和它逐条对齐。
// afterLayout 用这个口径判断「现在这份布局的列数还对不对」；两边只要有一点不一致，
// 每轮 layoutSubviews 都会以为列数不对、反复重排，Dock 就会自己闪。
static NSUInteger GP_expectedColumns(NSUInteger count) {
    NSUInteger native = GP_nativeColumns > 0 ? GP_nativeColumns : 4;
    NSUInteger desired = MAX(MAX(count, GP_extraSlots), native);
    if (count == 0) return desired;

    NSUInteger perPage = GP_perPageIcons();
    BOOL inRange = (perPage >= 3 && perPage <= 8);
    // 1.7.53：和 GP_metricsForDock 同一口径 —— 有图标就锁 perPage 列，
    // 图标尺寸只跟「设置的数量」有关，不随实际数量变化。
    BOOL stablePage = (inRange && perPage > native && count > 0
                       && (GP_pagingOn || count <= perPage
                           || GP_perPageIsHardLimit(count, perPage)));
    BOOL paged = inRange
        && (stablePage || (GP_pagingOn && count >= perPage && count > native));
    if (paged) return GP_pagedColumns(count, perPage);
    if (desired > GP_MAX_COLUMNS) desired = GP_MAX_COLUMNS;
    return desired;
}

#pragma mark - Dock 图标数

// Dock 里现在有几个图标（模型层，最可信）。
// provider 在一次重排里会被问二十几次，缓存 0.4 秒。
static NSUInteger GP_cachedCount = 0;
static NSTimeInterval GP_cachedCountAt = 0;

static NSUInteger GP_dockIconCount(void) {
    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];

    // 1.7.45：**列表视图的 icons 数组才是布局真正要摆的东西**，优先问它。
    //
    // 2026-12-08 23:19 的诊断报告把这条钉死了：
    //   模型 5 个 / 视图 6 个，第 6 个 y=96，其余 5 个 y=10。
    // 拖入 App 时系统会先把那个图标塞进列表的 icons 数组（占位），
    // SBIconListModel 还要晚一拍才更新。我们一直拿模型当准，
    // 于是这一趟布局是「6 个图标按 5 列排」→ 第 6 个折到第二行，
    // 两行又被垂直居中进 106pt 高的列表 → 连原来那 5 个也一起上跳 43pt、顶部被裁。
    // 用户看到的就是「放入 App 的时候 Dock 错一下」。
    //
    // 列表的 icons 数量是 O(1) 的数组 count，一次消息发送，比查模型便宜；
    // 而且它一变就立刻反映，不需要 0.4 秒缓存。
    if (GP_dockListView) {
        id listIcons = GP_send(GP_dockListView, @"icons");
        if ([listIcons respondsToSelector:@selector(count)]) {
            NSUInteger n = ((NSUInteger (*)(id, SEL))objc_msgSend)(listIcons, @selector(count));
            if (n > 0) {
                GP_cachedCount = n;
                GP_cachedCountAt = now;
                return n;
            }
        }
    }

    // 拖拽/落位期间必须现读。0.4 秒的缓存会让 provider 拿「拖入前」的数量算列数，
    // 新插入的图标在新布局里没有格子 —— 系统只能把它折到第二行（IMG_6436）。
    if (!GP_dragSession && !GP_justDropped() && !GP_inInsertWindow()
        && GP_cachedCountAt > 0 && now - GP_cachedCountAt < 0.4) {
        return GP_cachedCount;
    }
    @try {
        // 布局数位置，不数 bundle ID：文件夹也必须占一个格子。
        id model = gusing_dockpager_dockListModel();
        id modelIcons = GP_send(model, @"icons");
        if (![modelIcons respondsToSelector:@selector(count)]) modelIcons = GP_send(model, @"allIcons");
        BOOL modelAvailable = [modelIcons respondsToSelector:@selector(count)];
        NSUInteger fromModel = modelAvailable ? [modelIcons count] : 0;

        // 模型读不到 / 还没同步时，退回数列表视图里的图标。
        //
        // 1.6.1 用的是 max()，但那样会抖：整排重排的瞬间视图里 icons 可能暂时是 0，
        // max 就会带着 4 和 6 来回跳，provider 每次都算出一套不同参数 → 自激 → 图标乱闪。
        // 改成「模型有值就信模型」，模型真读不到才用视图兜底。
        NSUInteger fromView = 0;
        if (GP_dockListView) {
            id icons = GP_send(GP_dockListView, @"icons");
            if ([icons respondsToSelector:@selector(count)]) {
                fromView = ((NSUInteger (*)(id, SEL))objc_msgSend)(icons, @selector(count));
            }
        }

        GP_cachedCount = modelAvailable ? fromModel : fromView;
        GP_cachedCountAt = now;
        return GP_cachedCount;
    } @catch (__unused NSException *exception) {
    }
    return GP_cachedCount;
}

#pragma mark - 拖入落位窗口（1.7.38）

static BOOL GP_inInsertWindow(void) {
    if (GP_insertUntil <= 0.0) return NO;
    return [[NSProcessInfo processInfo] systemUptime] < GP_insertUntil;
}

// 这一刻的 Dock 图标快照，按指针存，不持有图标对象。
//
// 1.7.45：和 GP_dockIconCount 同源 —— 先读列表视图自己的 icons 数组。
// 拖入 App 时它先更新、SBIconListModel 晚一拍；只读模型的话落位窗口会晚开，
// 而晚的那一拍正好是「写入拦截把第 6 个推到 x=473、y 还在第二行」的时刻
// （2026-12-08 23:19 诊断报告）。
static NSArray<NSValue *> *GP_iconPointersNow(void) {
    id icons = GP_dockListView ? GP_send(GP_dockListView, @"icons") : nil;
    if (![icons respondsToSelector:@selector(count)]) {
        id model = gusing_dockpager_dockListModel();
        icons = GP_send(model, @"icons");
        if (![icons respondsToSelector:@selector(count)]) icons = GP_send(model, @"allIcons");
    }
    if (![icons respondsToSelector:@selector(count)]) return nil;
    NSUInteger count = ((NSUInteger (*)(id, SEL))objc_msgSend)(icons, @selector(count));
    NSMutableArray<NSValue *> *out = [NSMutableArray arrayWithCapacity:count];
    SEL at = @selector(objectAtIndex:);
    for (NSUInteger i = 0; i < count; i++) {
        id object = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(icons, at, i);
        [out addObject:[NSValue valueWithPointer:(__bridge const void *)object]];
    }
    return out;
}

// 每轮布局比对一次：图标数变多了 → 有人被拖进来了，开一个落位窗口。
//
// 用指针差集而不是「数一下末尾」，是因为 App 可以插到 Dock 中间任意两个图标之间；
// 只认末尾那个的话，插中间时新图标照样会被我们写坐标（1.7.37 的洞）。
static void GP_noteInsertIfNeeded(UIView *listView) {
    NSArray<NSValue *> *now = GP_iconPointersNow();
    if (!now) return;
    // 1.7.59：Dock 内部排序也会让指针列表多一个（系统插的占位图标），
    // 但那是「空格子」，不是拖入新 App。照旧开 0.55 秒落位窗口会：
    // 不写 bounds、把占位当成新图标滑窗、排一轮 glide —— 排序过程因此卡顿、跳动。
    if (GP_dockReorderDragActive()) {
        GP_iconSnapshot = [now mutableCopy];   // 快照照常推进，免得结束后误判成一次插入
        return;
    }
    NSArray<NSValue *> *before = GP_iconSnapshot;
    GP_iconSnapshot = [now mutableCopy];
    if (!before || now.count <= before.count) return;

    NSMutableSet<NSValue *> *old = [NSMutableSet setWithArray:before];
    NSMutableSet<NSValue *> *inserted = [NSMutableSet set];
    NSUInteger firstIndex = NSNotFound;
    for (NSUInteger i = 0; i < now.count; i++) {
        if ([old containsObject:now[i]]) continue;
        [inserted addObject:now[i]];
        if (firstIndex == NSNotFound) firstIndex = i;
    }
    if (inserted.count == 0) return;

    GP_insertedIcons = inserted;
    GP_lastInsertIndex = firstIndex;
    GP_insertUntil = [[NSProcessInfo processInfo] systemUptime] + 0.55;
    GP_insertToken++;
    gusing_dockpager_log(@"[DockPager] 拖入落位：%lu → %lu 个图标（插在第 %lu 位），%.2f 秒内不碰坐标",
                         (unsigned long)before.count, (unsigned long)now.count,
                         (unsigned long)(firstIndex == NSNotFound ? 0 : firstIndex + 1),
                         0.55);
    // 诊断：从这里开始 2.5 秒高频记录每个图标的坐标（1.7.44）。
    gusing_dockpager_diag_begin_flight([NSString stringWithFormat:@"放入图标 %lu → %lu",
                                        (unsigned long)before.count, (unsigned long)now.count]);
    GP_scheduleInsertSettle(listView);
}

// 等落位动画彻底跑完再收尾。最多等约 1.5 秒，之后无论如何都收一次。
static void GP_insertSettleStep(UIView *listView, NSUInteger token, NSUInteger attempt) {
    if (!GP_takeover || token != GP_insertToken) return;
    UIView *dock = listView ?: GP_dockListView;
    if (!dock) return;
    if (attempt < 18) {
        BOOL busy = GP_panActive || GP_dragSessionActive() || GP_justDropped()
            || GP_inInsertWindow()
            || GP_anyIconDragging(dock) || GP_anyIconBeingMoved(dock)
            || GP_hasAnimatingAncestor(dock);
        if (busy) {
            __weak UIView *weakDock = dock;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                GP_insertSettleStep(weakDock, token, attempt + 1);
            });
            return;
        }
    }
    GP_glideIconsIntoPlace(dock);
}

static void GP_scheduleInsertSettle(UIView *listView) {
    NSUInteger token = GP_insertToken;
    __weak UIView *weakDock = listView;
    NSTimeInterval wait = GP_insertUntil - [[NSProcessInfo processInfo] systemUptime] + 0.02;
    if (wait < 0.02) wait = 0.02;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        GP_insertSettleStep(weakDock, token, 0);
    });
}

// 落位收尾：把图标从系统给的临时位置**滑**回格子，而不是「啪」一下写死。
//
// 动画里只做两件事：把显示窗口挪到该在的位置、把横向坐标摆回第 i 格。
// 尺寸/列数的重排不在这里做（那是系统布局的事），需要时留给正常流程。
static void GP_glideIconsIntoPlace(UIView *listView) {
    if (!listView || !GP_takeover) return;
    GP_insertUntil = 0.0;
    GP_insertedIcons = nil;
    GP_cachedCountAt = 0;
    NSUInteger count = GP_dockIconCount();
    if (GP_expectedColumns(count) != GP_appliedCount) {
        // 列数/容量真的变了：让正常流程按新几何重排，别拿旧 pitch 摆一遍再挪。
        GP_needRelayout = YES;
        GP_scheduleRelayout();
        return;
    }
    if (GP_pagingOn) {
        CGFloat target = GP_offsetValid ? GP_offsetX : 0.0;
        CGFloat maxOff = GP_maxOffset(listView);
        target = MAX(0.0, MIN(target, maxOff));
        GP_offsetX = target;
        GP_offsetValid = YES;
    }
    BOOL off = GP_rowGeometryIsOff(listView, NULL, NULL);
    BOOL offsetOff = NO;
    if (GP_pagingOn) {
        CGFloat target = GP_offsetX;
        if (fabs(listView.bounds.origin.x - target) > 0.5) offsetOff = YES;
    }
    if (!off && !offsetOff) {
        // 系统自己就落在格子里、窗口也在原处（最常见）：一个字节都不写，
        // 和原生完全一样 —— 拖进去是什么样，放手后就是什么样。
        return;
    }
    GP_writesAnimated = YES;
    [UIView animateWithDuration:0.22
                          delay:0.0
                        options:(UIViewAnimationOptionBeginFromCurrentState
                                 | UIViewAnimationOptionCurveEaseOut
                                 | UIViewAnimationOptionAllowUserInteraction)
                     animations:^{
        GP_applyPagingFrames(listView, YES);
    } completion:^(BOOL finished) {
        GP_writesAnimated = NO;
        gusing_dockpager_log(@"[DockPager] 落位收尾：%@，用 0.22 秒滑回去",
                             off ? @"整排偏了" : @"窗口被系统归零");
    }];
}

#pragma mark - 把尺寸写进配置

// 把一份布局配置改成「一行排 columns 个、图标 icon」。
//
// 内边距：单页 35（原生观感）；翻页时 = 间距/2 —— 这样第一个图标正好居中在
// 宽度 P 的第一格里，翻页步进是整数个格子，绝不会半格错位。
static void GP_applyMetrics(id configuration, const GPDockMetrics *metrics) {
    if (!configuration || !metrics || metrics->columns == 0) return;

    // 1.8.0：内边距直接用 metrics->inset（分页时 = origin + gap/2，见 GP_metricsForDock）。
    CGFloat inset = metrics->inset;
    if (inset <= 0.0) inset = metrics->paged ? (metrics->gap * 0.5) : GP_INSET;
    if (inset < 0.0) inset = 0.0;

    GP_setULong(configuration, @"setNumberOfPortraitColumns:", metrics->columns);
    GP_setULong(configuration, @"setNumberOfPortraitRows:", 1);
    // 横屏也用「一行 columns 个」。以前这里写的是 columns=1 / rows=columns，
    // 一旦系统取的是 landscape 那份配置，Dock 就会变成竖着排 N 个（看起来像空的）。
    GP_setULong(configuration, @"setNumberOfLandscapeColumns:", metrics->columns);
    GP_setULong(configuration, @"setNumberOfLandscapeRows:", 1);
    GP_setInsets(configuration, @"setPortraitLayoutInsets:", UIEdgeInsetsMake(0, inset, 0, inset));
    GP_setInsets(configuration, @"setLandscapeLayoutInsets:", UIEdgeInsetsMake(0, inset, 0, inset));

    // 计算宽度：多页时是整条列表的宽度，间距才能按「N 个图标均分」算出来。
    GP_setSize(configuration, @"setListSizeForIconSpacingCalculation:",
               CGSizeMake(metrics->listWidth, 49.0));

    GPDockIconImageInfo info;
    info.size = CGSizeMake(metrics->icon, metrics->icon);
    info.scale = 3.0;
    info.continuousCornerRadius = metrics->icon * 0.225;
    GP_setIconInfo(configuration, @"setIconImageInfo:", info);
}

#pragma mark - 钩子

// 1.7.43：GP_makeLayout（自己 new 布局对象）整段删除。
// 它是 22:42 那次安全模式的来源，而且并没有解决「插入第 5 个折行」。
// 现在只就地改系统自己那份配置，见 GP_installConfigColumnAnswer。

static BOOL GP_sameLayoutSignature(id sourceLayout, id location,
                                   const GPDockMetrics *metrics, CGFloat inset) {
    if (!GP_cachedLayout) return NO;
    if (GP_cachedSourceLayout != sourceLayout) return NO;
    if (!(GP_cachedLocation == location || [GP_cachedLocation isEqual:location])) return NO;
    if (GP_cachedColumns != metrics->columns) return NO;
    if (fabs(GP_cachedIcon - metrics->icon) > 0.5) return NO;
    if (fabs(GP_cachedInset - inset) > 0.5) return NO;
    if (fabs(GP_cachedWidth - metrics->listWidth) > 1.0) return NO;
    return YES;
}

// 读一份布局对象**真正生效**的列数。
//
// 1.7.39 修复：以前直接问布局对象 numberOfPortraitColumns。
// 但那个属性属于**配置类**（SBIconListGridLayoutConfiguration），布局对象自己不实现 ——
// objc_msgSend 打过去读回 0，自检就永远判「失败」，于是：
//   造专用布局对象 → 读回 0 列 → 丢弃 → 退回「就地改配置」→ 配置早已被布局读进 ivar，
//   改了也不生效 → 系统始终按原生 4 列排 → 第 5 个起折到第二行。
// 这正是「注销后 Dock 错位」「放入 App 后顺序乱」的共同上游。
//
// 正确顺序：先问对象，没有就问它持有的 configuration。两边都读不到才返回 0（无法自检）。
static unsigned long long GP_layoutColumns(id layout) {
    if (!layout) return 0;
    SEL selector = NSSelectorFromString(@"numberOfPortraitColumns");
    if ([layout respondsToSelector:selector]) {
        unsigned long long value = GP_getULong(layout, @"numberOfPortraitColumns");
        if (value > 0) return value;
    }
    id configuration = GP_send(layout, @"layoutConfiguration");
    if (configuration && [configuration respondsToSelector:selector]) {
        return GP_getULong(configuration, @"numberOfPortraitColumns");
    }
    return 0;
}

// ---------------------------------------------------------------------------
// 1.7.43：列数应答器 —— 让「布局配置」自己回答当下的列数
//
// 这是青叶那版真正的做法（它钩的就是配置类的 numberOfPortraitColumns / Rows）。
// 好处：
//   · 不造对象。系统的布局对象永远是它自己那份，不会有野指针，也不需要 setLayout:；
//   · 不靠 provider 被问。SpringBoard 插入图标时就算不重新问 provider，
//     只要它算布局就要读配置的列数，读到的就是当下的值 —— 「折到第二行」从源头消失；
//   · SpringBoard 缓存的无论哪份布局，只要它的配置是这个对象，就会走这里。
//
// 只认「一行」的配置：桌面 6 行、文件夹多行，Dock 只有 1 行，这个判别足够稳。
// ---------------------------------------------------------------------------
static IMP  GP_origPortraitColumns  = NULL;
static IMP  GP_origLandscapeColumns = NULL;
static BOOL GP_answeringColumns     = NO;
static NSUInteger GP_columnAnswerLogs = 0;
static NSUInteger GP_columnAnswerCalls = 0;      // 应答器被问了几次（诊断用）
static unsigned long long GP_columnAnswerLastOrig = 0;   // 最近一次系统原本的答案
static unsigned long long GP_columnAnswerLastWant = 0;   // 最近一次我们给的答案

static Method GP_ownMethod(Class cls, SEL selector);   // 定义在下面

static id GP_providerLayoutBody(id self, SEL _cmd, id location);

// Dock 列表视图里现有的图标视图个数（含拖拽时系统临时插进来的那一个占位）。
static NSUInteger GP_dockViewIconCount(void) {
    UIView *listView = GP_dockListView;
    if (!listView) return 0;
    static Class iconClass = Nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        iconClass = objc_getClass("SBIconView");
    });
    NSUInteger count = 0;
    for (UIView *view in listView.subviews) {
        if (iconClass ? [view isKindOfClass:iconClass]
                      : [NSStringFromClass([view class]) containsString:@"IconView"]) {
            count++;
        }
    }
    return count;
}

static BOOL GP_configLooksLikeDock(id config) {
    if (!config) return NO;
    if (GP_getULong(config, @"numberOfPortraitRows") != 1) return NO;
    if (GP_getULong(config, @"numberOfLandscapeRows") != 1) return NO;
    return YES;
}

static NSUInteger GP_answerColumns(id self, SEL _cmd, IMP original) {
    if (!GP_answeringColumns && GP_takeover && original) {
        GP_answeringColumns = YES;
        BOOL answered = NO;
        NSUInteger answer = 0;
        @try {
            if (GP_configLooksLikeDock(self)) {
                NSUInteger native = GP_nativeColumns > 0 ? GP_nativeColumns : 4;
                // 1.7.45：GP_dockIconCount 现在直接读列表的 icons 数组，
                // 拖入占位那一拍就已经是 6（不再是模型滞后的 5），这里不用再补。
                NSUInteger count = GP_dockIconCount();
                NSUInteger want = GP_expectedColumns(count);
                if (want >= native && want > 0) {
                    NSUInteger orig = ((NSUInteger (*)(id, SEL))original)(self, _cmd);
                    // 1.7.45：列数和「算间距用的总宽」必须同一拍写进去。
                    //
                    // 只把列数从 5 改成 6、宽度还是 430，等于让系统把 6 个 86pt 的
                    // 格子塞进 430pt 的容器 —— 它会把这排**整排居中**，两端各切掉
                    // 半个图标。用户 23:12 的录屏（IMG_6865）就是这个：左边绿色、
                    // 右边橙色各被切一半，六个别扭地挤在一行。
                    //
                    // 这里趁系统正问这个配置，把整套度量（列数 / 内边距 / 总宽 / 图标）
                    // 一起写成和这个答案配套的值。写的是同一个对象，系统下一句读到的
                    // 就是一致的几何，不会再居中。
                    if (want != orig && count > 0) {
                        CGFloat pageWidth = GP_pageStride(GP_dockListView);
                        if (pageWidth > 100.0) {
                            GPDockMetrics metrics = GP_metricsForDock(count, GP_perPageIcons(), pageWidth);
                            if (metrics.columns == want) {
                                GP_applyMetrics(self, &metrics);
                            }
                        }
                    }
                    GP_columnAnswerCalls++;
                    GP_columnAnswerLastOrig = orig;
                    GP_columnAnswerLastWant = want;
                    if (want != orig && GP_columnAnswerLogs < 8) {
                        GP_columnAnswerLogs++;
                        gusing_dockpager_log(@"[DockPager] 列数应答：%lu → %lu（%lu 个图标）",
                                             (unsigned long)orig, (unsigned long)want,
                                             (unsigned long)count);
                    }
                    answer = want;
                    answered = YES;
                }
            }
        } @catch (__unused NSException *exception) {
        } @finally {
            GP_answeringColumns = NO;
        }
        if (answered) return answer;
    }
    return ((NSUInteger (*)(id, SEL))original)(self, _cmd);
}

static NSUInteger GP_hookPortraitColumns(id self, SEL _cmd) {
    return GP_answerColumns(self, _cmd, GP_origPortraitColumns);
}

static NSUInteger GP_hookLandscapeColumns(id self, SEL _cmd) {
    return GP_answerColumns(self, _cmd, GP_origLandscapeColumns);
}

static Method GP_methodInChain(Class cls, SEL selector) {
    for (Class c = cls; c && c != [NSObject class]; c = class_getSuperclass(c)) {
        Method found = GP_ownMethod(c, selector);
        if (found) return found;
    }
    return NULL;
}

static void GP_installConfigColumnAnswer(id configuration) {
    static Class installed = Nil;
    Class cls = configuration ? [configuration class] : Nil;
    if (!cls || cls == installed) return;
    installed = cls;
    // 不只看这个类自己：列数可能是从父类继承来的实现，只钩子类会「装了但没生效」，
    // 日志一片安静、现象和没改一样。沿着继承链找到真正实现它的那个类再换。
    Method portrait = GP_methodInChain(cls, sel_registerName("numberOfPortraitColumns"));
    if (portrait && !GP_origPortraitColumns) {
        GP_origPortraitColumns = method_getImplementation(portrait);
        method_setImplementation(portrait, (IMP)GP_hookPortraitColumns);
    }
    Method landscape = GP_methodInChain(cls, sel_registerName("numberOfLandscapeColumns"));
    if (landscape && !GP_origLandscapeColumns) {
        GP_origLandscapeColumns = method_getImplementation(landscape);
        method_setImplementation(landscape, (IMP)GP_hookLandscapeColumns);
    }
    gusing_dockpager_log(@"[DockPager] 列数应答器已装：%@（portrait=%@ landscape=%@）",
                         NSStringFromClass(cls),
                         GP_origPortraitColumns ? @"YES" : @"NO",
                         GP_origLandscapeColumns ? @"YES" : @"NO");
}

// provider 重入闸门：列数应答器会去读 Dock 图标数，读模型时万一把 provider
// 又绕回来，没有闸门就是无限递归。重入时直接交回系统原实现。
static BOOL GP_inProviderLayout = NO;

static id GP_hookProviderLayout(id self, SEL _cmd, id location) {
    if (GP_inProviderLayout) {
        return GP_origProvider ? ((id (*)(id, SEL, id))GP_origProvider)(self, _cmd, location) : nil;
    }
    GP_inProviderLayout = YES;
    @try {
        return GP_providerLayoutBody(self, _cmd, location);
    } @finally {
        GP_inProviderLayout = NO;
    }
}

static id GP_providerLayoutBody(id self, SEL _cmd, id location) {
    id layout = GP_origProvider ? ((id (*)(id, SEL, id))GP_origProvider)(self, _cmd, location) : nil;
    if (!layout || !GP_takeover) return layout;
    if (!GP_isDockLocation(location)) return layout;   // 桌面、资源库一律走原生
    GP_layoutProvider = self;
    GP_providerSelector = _cmd;
    GP_providerLocation = location;

    @try {
        id configuration = GP_send(layout, @"layoutConfiguration");
        if (!configuration) return layout;
        GP_dockConfiguration = configuration;
        // 1.7.43：装上列数应答器（同一个配置类只装一次）。
        GP_installConfigColumnAnswer(configuration);

        if (GP_nativeColumns == 0) {
            unsigned long long columns = GP_getULong(configuration, @"numberOfPortraitColumns");
            unsigned long long rows = GP_getULong(configuration, @"numberOfPortraitRows");
            GP_nativeColumns = (columns > 0 && columns < 16) ? (NSUInteger)columns : 4;
            GP_nativeRows = (rows > 0 && rows < 8) ? (NSUInteger)rows : 1;
        }
        // 页宽：只认 Dock 底板的实测可视宽。配置里的宽度和列表视图自己的宽度都不可信
        // （前者可能是屏幕宽，后者是我们上一轮写进去的），见 GP_visualDockWidth。
        if (GP_dockListView) GP_refreshVisualWidth(GP_dockListView);
        if (GP_pageWidth <= 100.0 && GP_visualWidth > 100.0) GP_pageWidth = GP_visualWidth;
        if (GP_pageWidth <= 100.0) GP_pageWidth = GP_configWidthValue(configuration);
        if (GP_pageWidth <= 100.0) GP_pageWidth = UIScreen.mainScreen.bounds.size.width;
        // 原生图标尺寸（只在第一次读，之后一份都不改）：Dock 回到 ≤4 个时要用它
        // 把「缩小过」的图标撑回原尺寸。
        if (GP_nativeIcon <= 0 && [layout respondsToSelector:NSSelectorFromString(@"iconImageInfo")]) {
            @try {
                GPDockIconImageInfo nativeInfo = GP_iconImageInfoOf(layout);
                if (nativeInfo.size.width > 10.0) GP_nativeIcon = nativeInfo.size.width;
            } @catch (__unused NSException *exception) {
            }
        }

        // 翻页开关：每次问都读一次（配置变了能立刻生效，不用注销）。
        BOOL pagingWanted = NO;
        @try {
            pagingWanted = [[GUsingDockPagerConfig gusing_dockpager_shared] gusing_dockpager_paging];
        } @catch (__unused NSException *exception) {
            pagingWanted = NO;
        }
        GP_pagingOn = pagingWanted;

        NSUInteger total = GP_dockIconCount();
        NSUInteger perPage = GP_perPageIcons();
        if (perPage == 0) perPage = GP_nativeColumns > 0 ? GP_nativeColumns : 4;   // 没设过就按原生列数当一页
        // perPage 是硬约束：超过了就必须分页。这里把 GP_pagingOn 一并拉起来，
        // 是为了让 GP_maxOffset / 手势 / bounds 钳制都跟着「确实有第 2 页」走 ——
        // 否则几何分了页、开关却还是关的，用户就卡在第一页，滑都滑不动。
        if (GP_perPageIsHardLimit(total, perPage)) GP_pagingOn = YES;
        // 「Dock 显示个数」大于原生列数（比如 5）时，图标还不满一页也提前按 perPage 列排：
        // 插入第 5 个时布局参数不变，系统不会在 drop 事务里换布局对象。
        BOOL stablePage = perPage > GP_nativeColumns && total > 0
            && (GP_pagingOn || total <= perPage);

        // Dock 里不超过原生列数 → 一个字节都不碰，和系统原生完全一致。
        // 这是「Dock 先要能显示」的底线：插件再怎么出问题也不会让 Dock 变空白。
        if (!stablePage && MAX(total, GP_extraSlots) <= GP_nativeColumns) {
            if (GP_appliedPaged || GP_appliedCount > GP_nativeColumns) {
                GP_needRelayout = YES;
                GP_scheduleRelayout();
            }
            GP_targetLayout = layout;
            GP_appliedCount = GP_nativeColumns;
            // 走原生：尺寸用系统的原值（不是 0）。0 会让「把尺寸推给图标视图」那一步被跳过，
            // 于是从 6 个减回 4 个时，老视图会一直保持缩小后的尺寸。
            GP_appliedIcon = GP_nativeIcon > 10.0 ? GP_nativeIcon : 64.0;
            GP_appliedGap = 0;
            GP_appliedPaged = NO;
            GP_appliedPerPage = 0;
            GP_pageCount = 1;
            GP_pagesTotal = 1;
            GP_page = 0;
            return layout;
        }

        GPDockMetrics metrics = GP_metricsForDock(total, perPage, GP_pageWidth);
        CGFloat inset = metrics.inset;
        if (inset <= 0.0) inset = metrics.paged ? (metrics.gap * 0.5) : GP_INSET;
        if (inset < 0.0) inset = 0.0;
        GP_pitch = GP_pitchFor(metrics.columns, perPage, GP_pageWidth, metrics.pages);
        GP_pagesTotal = metrics.pages;
        if (GP_page >= GP_pagesTotal) GP_page = GP_pagesTotal > 0 ? GP_pagesTotal - 1 : 0;

        // 参数没变 → 直接返回上次造好的那个对象。
        // 必须是同一个对象：provider 一次重排会被问二十几次，每次都给新对象，
        // 系统那边拿不到缓存好的布局，图标视图就重建不出来（1.5.1 的 Dock 全空白）。
        BOOL geometryChanged = metrics.columns != GP_appliedCount
            || fabs(GP_appliedIcon - metrics.icon) > 0.5
            || fabs(GP_appliedGap - metrics.gap) > 0.5
            || GP_appliedPaged != metrics.paged || GP_appliedPerPage != metrics.perPage
            || fabs(GP_cachedWidth - metrics.listWidth) > 1.0;
        // 只有几何真的变了才打一行：装 5 个的 Dock 在 4 个图标时就该是「固定 5 列」，
        // 之后插入第 5 个不会再有第二条日志 —— 设备上可直接据此确认修复生效。
        if (geometryChanged && metrics.paged && metrics.pages == 1 && metrics.columns > total) {
            gusing_dockpager_log(@"[DockPager] Dock 固定 %lu 列（当前 %lu 个图标，再插入 1 个不换布局）",
                                 (unsigned long)metrics.columns, (unsigned long)total);
        }
        // 缓存命中也必须发布状态，不能把失效前的 appliedCount/尺寸留给落位逻辑。
        GP_appliedCount = metrics.columns;
        GP_appliedIcon = metrics.icon;
        GP_appliedGap = metrics.gap;
        GP_appliedPaged = metrics.paged;
        GP_appliedPerPage = metrics.perPage;
        GP_pageCount = metrics.pages;
        if (GP_sameLayoutSignature(layout, location, &metrics, inset)) {
            GP_targetLayout = layout;
            if (geometryChanged) {
                GP_needRelayout = YES;
                GP_scheduleRelayout();
            }
            return layout;
        }

        // 1.7.43：不再自己 new 布局对象。
        //
        // 1.7.39~1.7.42 是「造一个专用布局对象交给系统」，代价是对象生命周期、
        // 野指针（22:42 那次安全模式）和 setLayout: 引发的整排重排。而它想解决的
        // 「插入第 5 个时折行」根本没被它解决 —— 因为 SpringBoard 插入时不一定
        // 重新问 provider。
        //
        // 现在改成「就地改系统自己那份配置」：列数由配置的
        // -numberOfPortraitColumns 应答器按当下图标数现答（见 GP_hookPortraitColumns），
        // 系统手里那份布局无论是哪来的，算列数时都会经过它。
        GP_applyMetrics(configuration, &metrics);

        // 签名必须两条路都更新。以前 GP_cachedWidth 只在 built 分支写，
        // 退回路径里它永远是 0 → geometryChanged 恒为真 → 系统一次重排问 40~70 次
        // provider，每次都记一次 needRelayout、每次都排一次重排（454 行日志的来源）。
        GP_cachedSourceLayout = layout;
        GP_cachedLocation = location;
        GP_cachedColumns = metrics.columns;
        GP_cachedIcon = metrics.icon;
        GP_cachedInset = inset;
        GP_cachedWidth = metrics.listWidth;

        GP_targetLayout = layout;
        if (geometryChanged) {
            GP_needRelayout = YES;
            gusing_dockpager_log(@"[DockPager] Dock 布局：%lu 个图标 → %lu 列 / 图标 %.1f / 间距 %.1f / %lu 页（页宽 %.0f，%@）",
                                 (unsigned long)total,
                                 (unsigned long)metrics.columns,
                                 metrics.icon, metrics.gap, (unsigned long)metrics.pages, GP_pageWidth,
                                 @"就地改配置");
            // 参数变了：等这一轮布局走完，把新尺寸推进已经存在的图标视图。
            // 不这么做的话老图标会保持原尺寸（用户看到的「4 大 2 小」）。
            id effective = layout;
            GP_layoutClassName = effective ? NSStringFromClass([effective class]) : nil;
            // 只在「参数签名」真的变了才排重排。
            // 以前是「列数或尺寸不等就排」，一旦两边读数有抖动就会自己喂自己，
            // 表现就是 Dock 里的图标一直缩放闪（2026-11-18 录屏 IMG_6179）。
            if (geometryChanged) {
                GP_schedColumns = metrics.columns;
                GP_schedIcon = metrics.icon;
                GP_schedCount = total;
                GP_scheduleRelayout();
            }
        }
        if (!GP_layoutClassName) {
            id effective = layout;
            GP_layoutClassName = effective ? NSStringFromClass([effective class]) : nil;
        }
        GP_appliedCount = metrics.columns;
        GP_appliedIcon = metrics.icon;
        GP_appliedGap = metrics.gap;
        GP_appliedPaged = metrics.paged;
        GP_appliedPerPage = metrics.perPage;
        GP_pageCount = metrics.pages;

        return layout;
    } @catch (__unused NSException *exception) {
        return layout;
    }
}

#pragma mark - 布局前对账（1.7.40）

// 真机现象（2026-12-08 22:19 截图 IMG_6860）：抖动模式下把第 5 个 App 拖进 Dock，
// Dock 变成「第一行 4 个 + 左下角露出半个图标（第二行第一个）」。
//
// 根因不在坐标，在**列数迟到**：
//   · 我们的几何是「列数 = 当前图标数」（1.7.35 起），插入第 5 个时列数必须 4 → 5；
//   · 但列数只写在「provider 被问到时」返回的那份布局对象里；
//   · SpringBoard 这次插入**没有重新问 provider**，直接拿列表视图缓存的那份 4 列布局
//     排了 5 个图标 → 第 5 个折到第二行，被 106pt 高的列表裁掉一半。
// 事后补坐标（写入拦截 / 同帧对账）只能改 x，改不了「它已经被排到第二行」这件事，
// 所以怎么补都会看见半个图标。
//
// 青叶那版（com.qingye.dock，MultiPageDock）不会出这个问题，因为它把位置交给
// 布局对象算（`originForIconAtCoordinate:metrics:` / `centerForIconCoordinate:metrics:`），
// 系统每次排图标都会现问它一次，列数永远是当下的值。这里照同一个思路补：
// **在系统真正排图标之前**（layoutSubviews / layoutIconsNow 的 %orig 之前）
// 核对「图标数 → 应有列数」，不一致就立刻重建布局对象并 setLayout:。
// 这一趟布局拿到的就是新列数，折行那一帧根本不会产生。
static BOOL GP_preparingLayout = NO;
static NSUInteger GP_prepareLastCount = NSNotFound;   // 上一次对过账的图标数
static NSTimeInterval GP_prepareLastAt = 0;

static void GP_prepareLayoutForCount(UIView *listView) {
    if (!listView || !GP_takeover || GP_preparingLayout) return;

    // 只看 Dock 的列表视图。桌面页、文件夹、资源库一律不插手。
    Class dockList = objc_getClass("SBDockIconListView");
    if (!dockList || ![listView isKindOfClass:dockList]) return;

    NSUInteger count = GP_dockIconCount();
    if (count == 0) return;

    // 1.7.49：不再要求「provider 已经被我们问过」。
    //
    // 注销后的第一趟布局，provider 往往是系统自己问的（那时我们的钩子还没装），
    // GP_layoutProvider / GP_providerSelector 全是空的 —— 旧代码在这里直接 return，
    // 这一趟就按原生 4 列排了，5 个图标会折到第二行；等到下一次布局才被改回来，
    // 中间那一帧就是用户看到的「注销后错位一下」。
    //
    // 现在只要列表手里有一份布局对象，就先把它配置里的列数/度量写对：
    // 应答器也当场装上，系统这一趟问列数时拿到的就是当下的值。
    id current = GP_send(listView, @"layout");
    if (!current) return;
    id configuration = GP_send(current, @"layoutConfiguration");
    if (!configuration) configuration = GP_send(current, @"configuration");
    if (!configuration) return;
    GP_installConfigColumnAnswer(configuration);

    NSUInteger expected = GP_expectedColumns(count);
    NSUInteger before = GP_appliedCount;
    // 列数本来就对、而且列表用的就是我们那份布局：一个字节都不写。
    // 这是**每一次** layoutSubviews 都会走的路，必须保持零成本，
    // 否则就变成「每帧重建布局」的渲染死循环。
    // 只比列数是不够的：GP_appliedCount 是 provider 记的账，列表视图可能还挂着
    // 上一份 4 列的布局对象（正是这次要修的那个状态），所以还要认一下对象。
    BOOL usingOurs = (GP_targetLayout != nil && current == GP_targetLayout);
    if (expected == before && usingOurs) {
        // 还要读一眼这份布局**真正生效**的列数。1.7.39 那个「造对象失败 → 就地改
        // 配置」的兜底路径里，GP_appliedCount 记的是 5，但配置早被系统读进 ivar，
        // 生效的仍是 4 列 —— 只看账面就会漏掉这一种。
        unsigned long long effective = GP_layoutColumns(current);
        if (effective == 0 || effective == (unsigned long long)expected) return;
    }
    // 原生区间（≤ 原生列数）不接管：那是系统自己的 4 列，动它只会把 Dock 排歪。
    NSUInteger native = GP_nativeColumns > 0 ? GP_nativeColumns : 4;
    if (expected <= native && before <= native && !GP_appliedPaged) return;
    // 同一个图标数最多每 0.25 秒试一次：万一布局造不出来（before 一直不变），
    // 也不至于在每帧里反复 alloc 布局对象。
    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
    if (GP_prepareLastCount == count && now - GP_prepareLastAt < 0.25) return;
    GP_prepareLastCount = count;
    GP_prepareLastAt = now;

    GP_preparingLayout = YES;
    @try {
        // 只改「列表视图当前挂着的那份布局」里配置的列数，不换对象、不 setLayout:。
        //
        // 1.7.40~1.7.42 在这里 setLayout: 了一个新布局对象。那次替换会让列表把
        // 所有图标视图重新摆一遍（还会丢掉系统算好的行基准），中途插入时就是整排
        // 抖一下。现在改成：对象还是系统那个，只把配置里的列数改成当下的值；
        // 系统这一趟 layoutIconsNow 读到的就是新列数，不需要重建任何东西。
        NSUInteger perPage = GP_perPageIcons();
        if (perPage == 0) perPage = native;   // 和 provider 的口径保持一致
        CGFloat pageWidth = GP_pageStride(listView);
        if (pageWidth > 100.0) {
            GPDockMetrics metrics = GP_metricsForDock(count, perPage, pageWidth);
            GP_applyMetrics(configuration, &metrics);
            // 账面也跟上：写入拦截的 slots、重排判断都要用。
            GP_appliedCount = metrics.columns;
            GP_appliedIcon = metrics.icon;
            GP_appliedGap = metrics.gap;
            GP_appliedPaged = metrics.paged;
            GP_appliedPerPage = metrics.perPage;
            GP_pageCount = metrics.pages;
            if (GP_pitch < 20.0 && perPage >= 3) {
                GP_pitch = pageWidth / (CGFloat)perPage;
            }
            if (before != expected) {
                gusing_dockpager_log(@"[DockPager] 布局前对账：%lu 个图标 → %lu 列（原 %lu 列）",
                                     (unsigned long)count,
                                     (unsigned long)expected,
                                     (unsigned long)before);
            }
        }
        // 这份布局的配置已经按我们的几何写过了，认成「我们的」——
        // 下一趟布局的早退判断才能命中，不用每 0.25 秒重复写一遍。
        if (GP_targetLayout != current) GP_targetLayout = current;
    } @catch (__unused NSException *exception) {
    }
    GP_preparingLayout = NO;
}

// 给 Hooks 用（在 %orig 之前调用）。
void gusing_dockpager_native_dock_prepareLayout(UIView *listView) {
    @try {
        GP_prepareLayoutForCount(listView);
    } @catch (__unused NSException *exception) {
    }
}

// Dock 一律不要按容器宽度把列数压回去，否则多列会被压回 4 列。
static BOOL GP_hookAutoFit(id self, SEL _cmd) {
    if (GP_takeover && GP_autoFitBlocked) {
        @try {
            if (GP_isDockLocation(GP_send(self, @"iconLocation"))) return NO;
        } @catch (__unused NSException *exception) {
        }
    }
    return GP_origAutoFit ? ((BOOL (*)(id, SEL))GP_origAutoFit)(self, _cmd) : YES;
}

// ---- 1.6.2：只对 SBDockIconListView 生效的「图标尺寸」钩子 ------------------
//
// 1.5.1 曾经把 -iconImageInfoForGridSizeClass: 钩在**基类 SBIconListView** 上，
// 结果桌面页一起被改坏（8 行、最底一行被裁）。这里只钩 Dock 的列表视图子类，
// 桌面/文件夹的列表视图完全不走这条路。
//
// 作用：图标视图排布时都会问宿主列表视图「这个格子里的图标多大」。
// 在 Dock 里统一回答我们的尺寸，就不会再出现「老图标还是 64、新图标 45」这种
// 同一排两种大小（用户 2026-11-18 截图里的 4 大 2 小）。
static IMP GP_origDockIconInfoForClass = NULL;
static IMP GP_origDockIconInfo          = NULL;

static GPDockIconImageInfo GP_currentIconInfo(void) {
    GPDockIconImageInfo info;
    CGFloat icon = GP_appliedIcon > 0.5 ? GP_appliedIcon : 64.0;
    info.size = CGSizeMake(icon, icon);
    info.scale = 3.0;
    info.continuousCornerRadius = icon * 0.225;
    return info;
}

static GPDockIconImageInfo GP_hookDockIconInfoForClass(id self, SEL _cmd, id gridSizeClass) {
    if (GP_takeover && GP_appliedIcon > 0.5) return GP_currentIconInfo();
    if (!GP_origDockIconInfoForClass) return GP_currentIconInfo();
    @try {
        return ((GPDockIconImageInfo (*)(id, SEL, id))GP_origDockIconInfoForClass)(self, _cmd, gridSizeClass);
    } @catch (__unused NSException *exception) {
        return GP_currentIconInfo();
    }
}

static GPDockIconImageInfo GP_hookDockIconInfo(id self, SEL _cmd) {
    if (GP_takeover && GP_appliedIcon > 0.5) return GP_currentIconInfo();
    if (!GP_origDockIconInfo) return GP_currentIconInfo();
    @try {
        return ((GPDockIconImageInfo (*)(id, SEL))GP_origDockIconInfo)(self, _cmd);
    } @catch (__unused NSException *exception) {
        return GP_currentIconInfo();
    }
}

// 只返回「这个类自己实现」的 Method；继承来的返回 NULL（不能改父类的实现）。
static Method GP_ownMethod(Class cls, SEL selector) {
    if (!cls || !selector) return NULL;
    unsigned int count = 0;
    Method *list = class_copyMethodList(cls, &count);
    Method found = NULL;
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(list[i]) == selector) { found = list[i]; break; }
    }
    if (list) free(list);
    return found;
}

static BOOL GP_installHooks(void) {
    if (GP_hooksInstalled) return YES;

    Class provider = objc_getClass("SBHDefaultIconListLayoutProvider");
    if (provider) {
        Method method = class_getInstanceMethod(provider, sel_registerName("layoutForIconLocation:"));
        if (method && !GP_origProvider) {
            GP_origProvider = method_getImplementation(method);
            method_setImplementation(method, (IMP)GP_hookProviderLayout);
        }
    }

    Class listClass = objc_getClass("SBDockIconListView");
    if (listClass) {
        Method method = class_getInstanceMethod(listClass, sel_registerName("automaticallyAdjustsLayoutMetricsToFit"));
        if (method && !GP_origAutoFit) {
            GP_origAutoFit = method_getImplementation(method);
            method_setImplementation(method, (IMP)GP_hookAutoFit);
            GP_autoFitBlocked = YES;
        }
    }
    if (!GP_origAutoFit) {
        Class base = objc_getClass("SBIconListView");
        if (base) {
            Method method = class_getInstanceMethod(base, sel_registerName("automaticallyAdjustsLayoutMetricsToFit"));
            if (method && !GP_origAutoFit) {
                GP_origAutoFit = method_getImplementation(method);
                method_setImplementation(method, (IMP)GP_hookAutoFit);
                GP_autoFitBlocked = YES;
            }
        }
    }

    // 1.6.2：Dock 列表视图子类上的「图标尺寸」回答器。
    // 只钩 SBDockIconListView **自己实现**的那一份：class_getInstanceMethod 也会
    // 返回从父类继承来的 Method，method_setImplementation 改的其实是父类 ——
    // 那就是 1.5.1 把桌面页一起改坏（8 行、底行被裁）的原因。
    Class dockList = objc_getClass("SBDockIconListView");
    Method forClass = GP_ownMethod(dockList, sel_registerName("iconImageInfoForGridSizeClass:"));
    if (forClass && !GP_origDockIconInfoForClass) {
        GP_origDockIconInfoForClass = method_getImplementation(forClass);
        method_setImplementation(forClass, (IMP)GP_hookDockIconInfoForClass);
    }
    Method plain = GP_ownMethod(dockList, sel_registerName("iconImageInfo"));
    if (plain && !GP_origDockIconInfo) {
        GP_origDockIconInfo = method_getImplementation(plain);
        method_setImplementation(plain, (IMP)GP_hookDockIconInfo);
    }

    // 1.5.2：不再 hook -iconImageInfoForGridSizeClass: / 配置类的 -iconImageInfo /
    // SBIconListView 的 -setFrame:。
    //
    // 1.5.1 装这三个钩子之后出现「Dock 加载不出来」（整个 Dock 空白）。它们的作用域
    // 分别是「所有图标列表视图」「所有布局配置」「所有列表视图的 setFrame:」，
    // 一旦我们算出来的尺寸是 0、或者认错对象，被改坏的就不止 Dock 那一份：
    // 列表视图 frame 被钉成 0 宽 / 0 高时，Dock 整片空白，而且关掉插件也救不回来
    // （method_setImplementation 是单向的）。现在只留 provider + autoFit 两个
    // 已知安全的钩子，和 1.4.2 完全一致。

    if (!GP_origProvider) return NO;   // 类还没加载，下次再试

    GP_hooksInstalled = YES;
    gusing_dockpager_log(@"[DockPager] 布局钩子已装：provider=%@ autoFit=%@",
                         GP_origProvider ? @"YES" : @"NO",
                         GP_origAutoFit ? @"YES" : @"NO");
    return YES;
}

#pragma mark - 滚动容器（翻页）

static UIView *GP_findDockListView(UIView *dock) {
    if (!dock) return nil;
    Class target = objc_getClass("SBDockIconListView");
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:dock];
    NSUInteger guard = 0;
    while (queue.count > 0 && guard < 4000) {
        UIView *view = queue.firstObject;
        [queue removeObjectAtIndex:0];
        guard++;
        if (target ? [view isKindOfClass:target] : [NSStringFromClass(view.class) containsString:@"DockIconListView"]) {
            return view;
        }
        for (UIView *sub in view.subviews) [queue addObject:sub];
    }
    return nil;
}

static void GP_removeScroll(UIView *dockView, UIView *listView) {
    UIScrollView *scroll = dockView ? objc_getAssociatedObject(dockView, kGPScrollKey) : nil;
    if (!scroll) return;

    CGRect restore = scroll.frame;
    NSUInteger index = [dockView.subviews indexOfObject:scroll];
    if (index == NSNotFound) index = 0;

    objc_setAssociatedObject(dockView, kGPScrollKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    if (listView && listView.superview == scroll) {
        [scroll removeFromSuperview];          // 先摘掉容器，再把列表放回原位
        [dockView insertSubview:listView atIndex:MIN(index, dockView.subviews.count)];
        listView.frame = restore;
    } else {
        [scroll removeFromSuperview];
    }
    [dockView setNeedsLayout];
    gusing_dockpager_log(@"[DockPager] 已拆掉翻页容器（只剩一页）");
}

NSUInteger gusing_dockpager_native_dock_apply_paging(UIView *dockView) {
    if (dockView) GP_dockHostView = dockView;
    // 1.5.2：翻页容器**停用**，这个函数只做「把已经装上去的容器拆干净」。
    //
    // 1.5.1 的翻页是「把 SBDockIconListView 塞进一个 pagingEnabled 的 UIScrollView」。
    // 真机上直接导致整个 Dock 不显示：列表视图一进容器，系统按 Dock 的 frame 重建
    // 图标布局时拿到的是容器坐标，容器高度又在首次布局时是 0，于是图标一个都不画。
    // 而且容器一旦装上，长按拖拽、Dock 自身的毛玻璃层级都会跟着坏。
    //
    // 现在：永远不装容器。Dock 超过一页时按「全部排一行、图标按数量缩小」处理。
    if (!dockView) return 1;

    UIView *listView = GP_findDockListView(dockView);
    if (listView) GP_dockListView = listView;

    if (GP_pagingActive || objc_getAssociatedObject(dockView, kGPScrollKey)) {
        GP_pagingActive = NO;
        GP_removeScroll(dockView, listView);
    }
    GP_pageCount = 1;
    return 1;
}

#pragma mark - 对外接口

BOOL gusing_dockpager_native_dock_active(void) {
    return GP_takeover;
}

// 1.7.60：拖拽/排序是否正在进行。
// 排序期间系统会临时把图标从列表里摘出来、插回一个占位图标，这时「Dock 的真实内容」
// 是 7 个、8 个这种中间态。谁这时候把它镜像回配置（写 prefs → 跨进程通知 → 重新应用），
// 就会在手指底下重排整排 —— 用户看到的就是「排序会乱、不好摆放」。
BOOL gusing_dockpager_native_dock_isDragging(void) {
    return GP_dragSessionActive() || (GP_dockListView && GP_anyIconDragging(GP_dockListView));
}

NSUInteger gusing_dockpager_native_dock_default_columns(void) {
    return GP_nativeColumns > 0 ? GP_nativeColumns : 4;
}

// ---- 1.6.2：把「新尺寸」推到已经存在的图标视图上 ---------------------------
//
// 1.6.1 的遗留问题（用户 2026-11-18 截图）：Dock 里 6 个图标，前 4 个是原生大小、
// 后 2 个明显小一圈。
//
// 原因：换布局只改了「以后创建图标视图时用的那份配置」。provider 按新配置排出了
// 6 列（所以 6 个图标确实在一行、没有换行没有重叠），但**已经存在的图标视图**
// 是自己把 iconImageInfo 记在实例里的 —— 布局再变它们也不会重新去问，
// 于是老 4 个还是原生 64pt，后来加进去的 2 个才按新布局算出来的 45pt 创建，
// 一排里就出现「4 大 2 小」。
//
// 修法：每次重排时，把当前尺寸显式写给每一个图标视图（setIconImageInfo:），
// 并且把列表视图的 layout 也钉成我们那个布局对象（AppTools 的做法），
// 让「老视图」和「新视图」走同一份尺寸。

// 读一个图标视图现在记的图标尺寸（没有这个方法就返回 0）。
static CGFloat GP_iconViewSize(id view) {
    return GP_iconImageInfoOf(view).size.width;
}

// 取列表视图里所有图标视图（iconViewMap 最全，退 icons + iconViewForIcon:）。
static NSArray *GP_iconViewsOf(UIView *listView) {
    if (!listView) return @[];
    NSMutableArray *views = [NSMutableArray array];
    id map = GP_send(listView, @"iconViewMap");
    if (map) {
        id values = GP_send(map, @"allValues");
        if ([values isKindOfClass:[NSArray class]]) [views addObjectsFromArray:(NSArray *)values];
    }
    if (views.count > 0) return views;

    id icons = GP_send(listView, @"icons");
    if (icons) {
        @try {
            NSUInteger count = ((NSUInteger (*)(id, SEL))objc_msgSend)(icons, @selector(count));
            SEL byIcon = NSSelectorFromString(@"iconViewForIcon:");
            if ([listView respondsToSelector:byIcon]) {
                for (NSUInteger i = 0; i < count; i++) {
                    id icon = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(icons, @selector(objectAtIndex:), i);
                    if (!icon) continue;
                    id view = ((id (*)(id, SEL, id))objc_msgSend)(listView, byIcon, icon);
                    if (view) [views addObject:view];
                }
            }
        } @catch (__unused NSException *exception) {
        }
    }
    return views;
}

// 同一排里图标宽度不一致 = 用户说的「4 大 2 小」。这里把实际宽度统计出来，
// 面板上显示成「45×4 / 64×2」—— 一眼就能确认修好没有。
static NSString *GP_frameConsistency(UIView *listView) {
    NSArray *views = GP_iconViewsOf(listView);
    if (views.count == 0) return @"";
    NSMutableDictionary<NSNumber *, NSNumber *> *sizes = [NSMutableDictionary dictionary];
    for (id view in views) {
        if (![view isKindOfClass:[UIView class]]) continue;
        CGFloat width = ((UIView *)view).bounds.size.width;
        if (width < 1.0) continue;
        NSNumber *key = @((NSInteger)lround((double)width));
        sizes[key] = @([sizes[key] integerValue] + 1);
    }
    if (sizes.count <= 1) return @"";
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSNumber *key in sizes.allKeys) {
        [parts addObject:[NSString stringWithFormat:@"%ld×%@", (long)key.integerValue, sizes[key]]];
    }
    return [NSString stringWithFormat:@"（宽度不一致 %@）", [parts componentsJoinedByString:@"/"]];
}

// 把尺寸推给每个图标视图，返回「没跟上」的个数（outTotal 是视图总数）。
static NSUInteger GP_pushIconSize(UIView *listView, CGFloat icon, NSUInteger *outTotal) {
    if (outTotal) *outTotal = 0;
    if (!listView || icon <= 0.5) return 0;

    GPDockIconImageInfo info;
    info.size = CGSizeMake(icon, icon);
    info.scale = 3.0;
    info.continuousCornerRadius = icon * 0.225;

    NSArray *views = GP_iconViewsOf(listView);
    NSUInteger mismatch = 0;
    NSUInteger applied = 0;
    for (id view in views) {
        BOOL ok = NO;
        @try {
            ok = GP_setIconInfo(view, @"setIconImageInfo:", info);
        } @catch (__unused NSException *exception) {
            ok = NO;
        }
        if (ok) applied++;
        // 推完再读一次：还是旧尺寸说明这个视图不吃 setIconImageInfo:，
        // 那就只能靠列表视图整排重建（下面 GP_forceRelayout 里做）。
        CGFloat now = GP_iconViewSize(view);
        if (now > 0.5 && fabs(now - icon) > 1.0) mismatch++;
        SEL needs = NSSelectorFromString(@"setNeedsLayout");
        if ([view respondsToSelector:needs]) {
            @try {
                ((void (*)(id, SEL))objc_msgSend)(view, needs);
            } @catch (__unused NSException *exception) {
            }
        }
    }
    if (outTotal) *outTotal = views.count;
    (void)applied;
    return mismatch;
}

// 1.7.61：排序压缩时把「图标尺寸」跟着格宽一起缩下去。
//
// IMG_6999 的根因：压缩只改了**喂给 provider 的配置**（9 列 / 图标 37.1），
// 系统按 41pt 一格把图标排好了，但已经存在的图标视图是自己把 iconImageInfo
// 记在实例里的 —— 它们还是 64pt。位置对、尺寸不对，视觉上就是整排图标叠成一坨。
// 这里只改尺寸、不碰坐标、不调 layoutIconsNow：拖拽中重排会跟系统的让位动画抢。
static void GP_syncReorderIconSize(UIView *listView, BOOL force) {
    if (!listView || !GP_reorderCompressed) return;
    static NSTimeInterval lastAt = 0;
    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
    if (!force && now - lastAt < 0.12) return;
    lastAt = now;
    NSUInteger perPage = GP_perPageIcons();
    if (perPage < 3 || perPage > 8) perPage = GP_nativeColumns > 0 ? GP_nativeColumns : 4;
    CGFloat pageW = GP_pageStride(listView);
    if (!(pageW > 100.0)) return;
    NSUInteger count = GP_dockIconCount();      // 含系统插的占位
    if (count == 0) return;
    GPDockMetrics m = GP_metricsForDock(count, perPage, pageW);
    if (!m.paged || m.icon <= 0.5) return;
    NSUInteger total = 0;
    NSUInteger mismatch = GP_pushIconSize(listView, m.icon, &total);
    static CGFloat loggedIcon = 0;
    if (fabs(m.icon - loggedIcon) > 0.5) {
        loggedIcon = m.icon;
        gusing_dockpager_log(@"[DockPager] 排序图标尺寸：%lu 个 → %.1f（格宽 %.1f，%lu 个视图，未跟随 %lu）",
                             (unsigned long)count, m.icon,
                             pageW / (CGFloat)count, (unsigned long)total,
                             (unsigned long)mismatch);
    }
}

// 最近一次重排的诊断信息（面板底部会显示，用户截图就能确认到底几列、图标多大）。
static NSString *GP_layoutDiag = nil;
static BOOL       GP_relayoutInside = NO;

NSString *gusing_dockpager_native_dock_layoutDiag(void) {
    return GP_layoutDiag;
}

static void GP_forceRelayoutDepth(UIView *listView, CGFloat icon);

// 重排节流：0.35 秒内最多一次。
// 2026-11-18 录屏（IMG_6179）里 Dock 图标一直缩放闪烁，就是 provider 与重排互相触发
// 形成的自激：每次重排都会让系统重新问一次布局，读数只要有一点点抖动就再排一次。
static void GP_forceRelayout(UIView *listView) {
    // 1.7.38：刚落进来的图标还在飞，这期间整排重排 = 把落位动画从中间掐断。
    // 记下来，等窗口结束由 GP_insertSettleStep 统一收尾（那时才动尺寸/列数）。
    if (GP_inInsertWindow()) {
        GP_needRelayout = YES;
        GP_scheduleInsertSettle(listView);
        return;
    }
    if (GP_dragSessionActive() || GP_dropSessionActive()
        || GP_anyIconDragging(listView) || GP_panActive) {
        // drop 当下几何本来就装得下（稳定单页：4→5 不换列数）时，系统会自己把图标
        // 落进第 5 格。这里再记一次重排，松手后 layoutIconsNow 会把刚放下的图标
        // 又摆一遍，和系统落位动画抢坐标 —— 那正是「放进去有一点错位」的来源。
        if (!(GP_appliedPaged && GP_dockIconCount() <= GP_appliedCount)) {
            GP_needRelayout = YES; // 留给退出编辑后的布局，不在拖拽/落位动画中重排。
        }
        return;
    }
    if (GP_dockIsBusyTransition(listView)) {
        // 开/关文件夹的缩放期间，推尺寸和写坐标都会跟系统抢同一批视图，
        // 表现为 Dock 闪一下或整排跳一格。而且文件夹的缩放是给桌面容器上 transform、
        // 不是上 CAAnimation，坐标已经被缩放过 —— 这时候推尺寸会把图标大小写错，
        // 收起文件夹后还是错的。等文件夹收起/动画结束由 settle 补。
        if (gusing_dockpager_folder_is_open()) GP_folderHeld = YES;
        GP_needRelayout = YES;
        GP_scheduleAnimationSettle(listView);
        return;
    }
    // 刚往 Dock 里放完图标：系统正在给新图标做落位动画（0.2~0.4 秒）。
    // 这一刻整排重排 = 把动画从中间掐断，用户看到的就是「拖进去闪一下」。
    // 拖第 perPage+1 个时列数确实要变（这是没办法的，列表必须装得下所有图标），
    // 但换布局和重新摆位交给系统自己完成，我们等它跑完再对齐就行。
    //
    // 判定用 GP_anyIconBeingMoved：编辑模式的抖动是无限循环动画，
    // 拿它当「还在动」会让这条分支在编辑模式里永远成立，重排要拖到 1.5 秒后才发生
    // —— 那时候用户已经看到动画结束，再整排挪一次就是「又闪一下」。
    // 0.6 秒硬窗口：再怎么判错也不会让 Dock 一直不重排（1.7.19 空白的教训）。
    {
        NSTimeInterval dropNow = [[NSProcessInfo processInfo] systemUptime];
        if (GP_lastDropAt > 0 && dropNow - GP_lastDropAt < 0.6
            && GP_anyIconBeingMoved(listView)) {
            GP_needRelayout = YES;
            GP_scheduleAnimationSettle(listView);
            return;
        }
    }
    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
    if (now - GP_lastRelayoutAt < 0.35) {
        GP_needRelayout = YES;
        // 不在这里预约下一轮：afterLayout 每次都会检查 GP_needRelayout 并重排，
        // 定时器接力只会在条件一直成立时变成永久的 0.35 秒循环。
        return;
    }
    // 新增/移除后系统未必重新询问 provider；主动取本轮布局，再统一推尺寸与位置。
    GP_cachedCountAt = 0;
    id provider = GP_layoutProvider;
    if (provider && GP_providerSelector && GP_providerLocation) {
        GP_hookProviderLayout(provider, GP_providerSelector, GP_providerLocation);
    }
    GP_needRelayout = NO;
    GP_lastRelayoutAt = now;
    GP_forceRelayoutDepth(listView, GP_appliedIcon);
}

// provider 里算出新列数后，等这一轮布局走完再重排（不能在 provider 里同步重排，会递归）。
static void GP_scheduleRelayout(void) {
    static BOOL scheduled = NO;
    if (scheduled) return;
    scheduled = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        scheduled = NO;
        if (!GP_takeover) return;
        UIView *listView = GP_dockListView;
        if (!listView) {
            // 还没认过 Dock 列表视图：从窗口里找一次。
            // 走 objc_msgSend 取 windows（直接点属性在 iOS 15+ 会被当成已弃用，编译报错）。
            UIApplication *app = UIApplication.sharedApplication;
            SEL windowsSelector = NSSelectorFromString(@"windows");
            if ([app respondsToSelector:windowsSelector]) {
                NSArray *windows = ((id (*)(id, SEL))objc_msgSend)(app, windowsSelector);
                if ([windows isKindOfClass:[NSArray class]]) {
                    for (UIWindow *window in windows) {
                        listView = GP_findDockListView(window);
                        if (listView) { GP_dockListView = listView; break; }
                    }
                }
            }
        }
        if (!listView) return;
        GP_forceRelayout(listView);
    });
}

// ---- 1.7.1 滑动的几何工具 ----------------------------------------------------

// 页宽（= 一页的步进）= Dock 底板的可视宽度。
//
// 不能用列表视图自己的 bounds.width：那份宽度是系统按我们喂进配置的
// 「算间距宽度」摆出来的（图标越多越宽），拿它当页宽会让翻页一次跳过一整排，
// 而且图标会排到 Dock 底板外面去（2026-11-18 IMG_6183 的错位）。
static CGFloat GP_pageStride(UIView *listView) {
    // 只读已提交几何，不在滑动计算过程中改页宽/pitch。
    // 1.7.66：缓存也可能是「列表自己」（旧逻辑兜底写进来的 430），先清掉再谈使用。
    {
        CGFloat screenW = UIScreen.mainScreen.bounds.size.width;
        CGFloat ownW = listView ? listView.bounds.size.width : 0.0;
        if (GP_visualWidth > 100.0 && GP_widthIsListItself(GP_visualWidth, ownW, screenW)) {
            gusing_dockpager_log(@"[DockPager] 缓存的页宽 %.0f 其实是列表宽，已作废", GP_visualWidth);
            GP_visualWidth = 0.0;
            if (GP_pageWidth > 100.0 && GP_widthIsListItself(GP_pageWidth, ownW, screenW)) {
                GP_pageWidth = 0.0;
            }
            GP_bgWidthCached = 0.0;
            GP_bgWidthOwner = NULL;
        }
    }
    if (GP_visualWidth > 100.0) return GP_visualWidth;
    // 1.7.51：还没量过底板时，先量一次圆角底板（列表常常是整屏宽，比底板宽 60pt）。
    // 这一步只在启动后的头几帧发生，量到就写进 GP_visualWidth，后面都是缓存命中。
    if (listView) {
        CGFloat background = GP_dockUsableWidth(listView);
        if (background > 100.0) {
            GP_visualWidth = background;
            if (GP_pageWidth < 100.0 || fabs(GP_pageWidth - background) > 1.5) {
                GP_pageWidth = background;
            }
            return background;
        }
    }
    // 1.7.66：列表宽只能当「列表本身也窄」时的页宽。
    // 整屏宽的列表一定是容器（底板在它里面），拿它当页宽 = pitch 86、首格 43、图标被切。
    if (listView) {
        CGFloat own = listView.bounds.size.width;
        CGFloat screen = UIScreen.mainScreen.bounds.size.width;
        if (own > 100.0 && own < 2000.0 && own <= screen + 1.0
            && !GP_widthIsListItself(own, own, screen)) {
            return own;
        }
        // 整屏宽列表：优先用已确认的页宽；没有就按 iPhone Dock 惯用边距估。
        if (GP_pageWidth > 100.0 && GP_pageWidth < own - 8.0) return GP_pageWidth;
        if (screen > 320.0) {
            CGFloat fallback = screen - 60.0;
            GP_pageWidth = fallback;
            return fallback;
        }
    }
    if (GP_pageWidth > 100.0) return GP_pageWidth;
    return UIScreen.mainScreen.bounds.size.width;
}

// 内容居中偏移 —— 1.7.52 的三张截图（4/5/6 个）全错在这一点上。
//
// 列表视图（SBDockIconListView）的 bounds 是**整屏宽**（430），而我们喂给布局配置的
// 「算间距宽度」只有 Dock 圆角底板那么宽（370）。系统会把这 370 宽的内容**整条居中**
// 摆进 430 的列表里 —— 也就是说，内容坐标的 0 点其实落在屏幕的 30 处
// （(430 − 370) / 2 = 30）。
//
// 以前的格位公式一律是 i×pitch + pitch/2，从内容坐标 0 起算，等于把这 30pt 的
// 居中偏移整个吃掉 —— 整排左移 30pt：4 个时第一个图标被底板圆角切掉一块、
// 6 个时最左边那个直接露在底板外、右边则空出一大截。这正是用户
// 2026-12-10 三张截图（设置 4 / 5 / 6）的共同现象。
//
// 列表本身就是底板宽（非整屏）时差值为 0，这里自动退回不偏移，老机型行为不变。
static CGFloat GP_rowInset(UIView *listView) {
    if (!listView) return 0.0;
    static void *cachedOwner = NULL;
    static CGFloat cachedListW = -1, cachedPageW = -1, cachedInset = 0;
    CGFloat listW = listView.bounds.size.width;
    CGFloat pageW = GP_pageStride(listView);
    if (!isfinite(listW) || !isfinite(pageW)) return 0.0;
    // 1.7.76：翻页接管时，整排宽度只有一个自洽答案 = 每页个数 × 格宽。
    //
    // 用缓存页宽（GP_pageStride）会抖：报告 23:02:23 那几拍它回到「整屏宽 430」，
    // inset 于是变 0，写入拦截全部落到 37,111,185,259…（正好是原生那份窄格的起手位置），
    // 整排忽然左移 30pt，再被布局拉回 67,141,215… —— 用户看到的
    // 「还是按 Dock 四个的位置显示 / 图标卡一下」就是这 30pt 在来回跳。
    // 格宽（GP_pitch）是稳的（74），每页个数是设置值，两者相乘才是真正的页宽。
    // 1.7.83：按设置里的「每页个数」算出来的页宽不再看 GP_takeover。
    //
    // 真机 1.7.82 报告开头 22:04:17.394~.471 满屏 `写入拦截 center：… → 37.0 / 111.0 / …`
    // 起点 37 = inset 0 的那套格，30 毫秒后才被布局拉回 67。原因就是冷启动头几拍
    // GP_takeover 还是 NO，这里跳过 geometric，pageW 退回整屏宽 430 ⇒ inset 0。
    // 格宽（GP_pitch）和每页个数这两个值在那时已经有了，算得出来就直接用。
    {
        // 用设置里的「每页个数」，不用 appliedPerPage —— 后者在 Dock 有 6 个图标时会变成 6，
        // 6×74=444 塞不进 430，几何这条路就失效了，又退回会抖的缓存页宽。
        NSUInteger per = GP_perPageIcons();
        if (per < 3 || per > 8) per = GP_appliedPerPage;
        CGFloat geometric = 0.0;
        if (per >= 3 && per <= 8) {
            if (GP_pitch > 20.0) geometric = (CGFloat)per * GP_pitch;
            else if (GP_pageWidth > 100.0) geometric = GP_pageWidth;   // 格宽还没算出来时用缓存页宽
        }
        // 1.7.80：算得出来就直接用，不再要求 geometric < listW。
        // 真机 23:57:00.99 那几十毫秒里 listW / GP_pageStride 还停在 430，
        // 5×74=370 被这条挡掉，pageW 退回 430 ⇒ inset 0 ⇒ 整排钉到 37,111,185…，
        // 三十毫秒后布局把它拉回 67,141,215…，一次 30pt 硬跳（开机/翻页那一下「闪」）。
        // geometric > listW 时下面 inset 会被钳成 0，跟原来一致，不会更糟。
        if (geometric > 100.0) pageW = geometric;
    }
    if (cachedOwner == (__bridge void *)listView
        && fabs(cachedListW - listW) < 0.5 && fabs(cachedPageW - pageW) < 0.5) {
        return cachedInset;
    }
    CGFloat inset = 0.0;
    if (listW > 100.0 && pageW > 100.0) {
        inset = (listW - pageW) * 0.5;
        if (inset < 0.5) inset = 0.0;        // 列表就是底板宽 → 不偏
        if (inset > 100.0) inset = 0.0;      // 异常值：宁可不偏，也不要整排飞走
    }
    cachedOwner = (__bridge void *)listView;
    cachedListW = listW;
    cachedPageW = pageW;
    cachedInset = inset;
    return inset;
}

// 把列表的可视区裁到「一页」那么宽。
//
// 列表是整屏宽（430），而我们一页只有底板宽（370）。不裁的话，翻页时窗口
// 会多露出相邻页的 60pt —— 用户 2026-12-10 那张「设置 4 个」的截图里，
// 右边贴着圆角那一小块蓝色就是第二页第一个图标露出的一角。
//
// 用 layer.mask 而不是改 bounds.size：改 bounds.size 会连带改 frame，
// 而系统正是按列表宽度算间距的 —— 那就是 1.7.7/1.7.8 自我喂养卡死的路。
// mask 只影响绘制，不参与任何几何计算。
//
// 每帧都要跟着 bounds.origin 一起移，否则翻页时裁剪框会跟着内容滑走。
// 当前内容有多宽（图标数 × 每格宽）。
//
// 1.7.54：和「页宽」分开记。页宽是 Dock 底板的可视宽，内容宽随图标数变；
// 只有内容宽 > 页宽 时才真的有「窗口外面还有图标」需要遮。
static CGFloat GP_contentWidth(UIView *listView) {
    NSUInteger count = GP_dockIconCount();
    if (count == 0) return 0.0;
    CGFloat pitch = GP_pitch;
    if (!(pitch > 20.0)) {          // pitch 还没算出来：按「页宽 / 每页个数」推一份
        NSUInteger perPage = GP_perPageIcons();
        if (perPage < 3 || perPage > 8) perPage = GP_nativeColumns > 0 ? GP_nativeColumns : 4;
        CGFloat stride = GP_pageStride(listView);
        if (!(stride > 100.0)) return 0.0;
        pitch = stride / (CGFloat)perPage;
    }
    return (CGFloat)count * pitch;
}

// 裁剪用的「可视区」= Dock 圆角底板在列表视图里的位置。
//
// 1.7.54：这是两张截图（IMG_6971 / IMG_6972）的共同根因。
// 以前这里按 [inset, inset + pageW] 算框，而 pageW 是**页宽**；
// 只要 pageW 被量成「内容宽」（不满一页时 listWidth 就是 5 格宽），
// 框就比底板窄 —— 系统把不足一页的那排居中摆，第一个图标正好落在框外面，
// 左半被切掉（IMG_6972）；偏移再残留一格时它整个消失（IMG_6971）。
//
// 真正该裁的边界是底板边缘，不是「一页内容」的边缘：底板内的一切都该可见，
// 底板外的（相邻页溢出）才该挡住。
static BOOL GP_dockClipRect(UIView *listView, CGRect *out) {
    if (!listView || !out) return NO;
    UIView *bg = GP_dockBackgroundView(listView);
    if (bg && bg != listView && ![bg isDescendantOfView:listView] && listView.window) {
        // 转场（文件夹缩放）期间坐标系是缩放过的，convertRect 出来的宽度不可信：
        // 那时宁可退回「按页宽推算」，也不要把裁剪框写歪。
        if (GP_ancestorIsTransformed(bg)) return NO;
        CGRect r = [bg convertRect:bg.bounds toView:listView];
        CGFloat pageW = GP_pageStride(listView);
        CGFloat listW = listView.bounds.size.width;
        CGFloat w = r.size.width;

        // 1.7.56：**只采用宽度，起点一律按居中算。**
        //
        // 1.7.54/1.7.55 这两版把实测的 r.origin.x 直接当成裁剪区起点，真机出现了
        // 「第一个图标被一条硬竖线切在正中间、放第六个时整个消失」
        // （IMG_6974，2026-12-11）：那条线就是 mask 的左边缘，落在 Dock 中段某处
        // （约 106pt），既不是底板边缘也不是页边缘 —— 说明那次 convertRect
        // 跨了坐标系（底板视图和我们不在同一个容器/窗口），原点换算出来是垃圾。
        //
        // 底板在任何机型上都是**水平居中**的，所以起点根本不用实测：
        // (列表宽 − 底板宽) / 2 就是答案。实测只用来确认「宽度」，且必须和页宽
        // 同量级（±20%）—— 差得远就说明量到的不是圆角底板（内部发光层/背景容器），
        // 这时退回页宽，宁可少裁一点也不要把 Dock 内部切掉。
        if (isfinite(w) && w > 100.0 && w <= listW + 1.0
            && fabs(w - pageW) < pageW * 0.2) {
            out->origin.x = (listW - w) * 0.5;
            out->origin.y = 0;
            out->size.width = w;
            out->size.height = listView.bounds.size.height;
            return YES;
        }
    }
    return NO;
}

// 这一屏到底有没有「窗口外的内容」需要挡。
//
// 1.7.56：判据从「内容宽 > 页宽」改成「图标数 > 每页个数」。
//
// 旧判据用的是 content = 图标数 × 我们自己算的 pitch。真机上系统经常按**它自己的**
// 原生间距排这一排（5 个图标 ≈ 54pt 一格，而我们按 页宽/设置值 算 ≈ 62pt），
// 于是单页时 content 也会被判成「比页宽大」→ 装上遮罩 → 把系统居中的第一个图标切掉。
// 图标数和每页个数是**整数事实**，和任何间距口径都无关，不会误判。
// 「要不要裁」的纯判据：图标数 > 每页个数。
// 抽成纯函数是为了能被 tools/test-dock-geometry.py 直接覆盖（含边界值）。
static BOOL GP_clipNeededForCount(NSUInteger count, NSUInteger perPage,
                                  CGFloat pageW, CGFloat listW) {
    if (!(pageW > 100.0) || listW <= pageW + 1.0) return NO;
    if (count == 0) return NO;
    if (perPage < 3 || perPage > 8) perPage = 4;
    return count > perPage;
}

// 1.7.57：页数 = 图标数 / 每页个数（向上取整）。纯函数，纯测试用。
static NSUInteger GP_pagesForCount(NSUInteger count, NSUInteger perPage) {
    if (perPage < 3 || perPage > 8) perPage = 4;
    if (count == 0) return 1;
    NSUInteger pages = (count + perPage - 1) / perPage;
    return pages < 1 ? 1 : pages;
}

static BOOL GP_needsContentClip(UIView *listView) {
    if (!listView) return NO;
    // 1.7.59：排序时 count 里含占位图标，别把它算成「有第二页」把整排裁掉。
    if (GP_reorderCompressed) return NO;
    CGFloat pageW = GP_pageStride(listView);
    CGFloat listW = listView.bounds.size.width;
    if (!(pageW > 100.0) || listW <= pageW + 1.0) return NO;
    // 口径优先级：设置里的「Dock 显示个数」→ 已生效的度量 → 原生列数。
    // 必须以设置为准：真正决定「有没有第二页」的是它，而不是我们这一轮有没有
    // 成功把度量写进布局（写不进时 appliedPerPage 会退回 0/原生 4）。
    NSUInteger perPage = GP_perPageIcons();
    if (perPage < 3 || perPage > 8) perPage = GP_appliedPerPage;
    if (perPage < 3 || perPage > 8) perPage = GP_nativeColumns > 0 ? GP_nativeColumns : 4;
    return GP_clipNeededForCount(GP_dockIconCount(), perPage, pageW, listW);
}

// 1.7.57：**现算页数**。
//
// GP_pagesTotal 是 provider 上次布局时写下来的账面值，只在
// 「启动 / 设置变化 / provider 安装」这三处重算。把 Dock 里的图标拖到桌面之后，
// 图标数从 6 变 5、从 5 变 4，列数没变，provider 不一定重跑 —— 账面值就一直是 2。
// 于是整排被当成「还有第二页」：
//   · 偏移保持在一页/一格的位置，整排相对底板横移（第一个图标被推到左边的窗口外）；
//   · 遮罩按多页状态安装，并被锚在那个残留偏移上（那條切掉第一个图标的竖线）。
// 用户 2026-12-11 的两张图（IMG_6975 设 5 放 4 第一个被整个隐藏 / IMG_6976 设 6 放 5
// 第一个只露一窄边）都是這個账面目睉；注销或改成 4 个会「恢复」，正是因为那两下会
// 重新走一遍 provider，账面值才被刷新。
//
// 所以：任何「单页还是多页」的判断都按**当前图标数**现算，不信账面值。
static NSUInteger GP_livePages(NSUInteger *countOut, NSUInteger *perPageOut) {
    NSUInteger count = GP_dockIconCount();
    NSUInteger perPage = GP_perPageIcons();
    if (perPage < 3 || perPage > 8) perPage = GP_appliedPerPage;
    if (perPage < 3 || perPage > 8) perPage = GP_nativeColumns > 0 ? GP_nativeColumns : 4;
    if (countOut) *countOut = count;
    if (perPageOut) *perPageOut = perPage;
    if (count == 0) return 1;
    // 1.7.59：排序拖拽期间占位图标会让 count 变 N+1，但这仍然是同一页 ——
    // 报成 2 页会让下游去归零/钳制偏移、还会打开裁剪，整排跟着横跳。
    if (GP_reorderCompressed) return 1;
    // 翻页关掉时（用户自己关的）永远是单页：整排按数量缩小铺在一条里。
    // 「每页个数」是硬限制（设置值大于原生列数且图标超了）时，即使翻页关着也要分页，
    // 否则多出来的图标会被挤成两行。
    if (!GP_pagingOn && !GP_perPageIsHardLimit(count, perPage)) return 1;
    return GP_pagesForCount(count, perPage);
}

static void GP_syncContentMask(UIView *listView) {
    if (!listView) return;
    static const void *kMaskKey = &kMaskKey;
    CGFloat listW = listView.bounds.size.width;
    CGFloat pageW = GP_pageStride(listView);
    CALayer *mask = (CALayer *)objc_getAssociatedObject(listView, kMaskKey);

    // 1.7.55：裁剪区的「要不要裁 + 起点 + 宽度」按几何缓存，0.5 秒到期才重量。
    //
    // 拖动时每一帧都会走到这里（GP_setOffset 里同步 mask）。旧代码每帧都做
    // convertRect + 沿祖先链查 transform + 数一遍图标，120Hz 下全是白烧的主线程时间 ——
    // 用户说的「跟手发顿」另一半就在这里。真正逐帧会变的只有 x（随 bounds.origin 平移），
    // 所以缓存命中时只改 frame.x。
    static void *clipOwner = NULL;
    static CGFloat clipListW = -1, clipPageW = -1, clipInset = 0, clipWidth = 0;
    static BOOL clipNeed = NO;
    static NSUInteger clipCount = 0;
    static NSTimeInterval clipAt = 0;
    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
    NSUInteger liveCount = GP_dockIconCount();
    BOOL geomSame = (clipOwner == (__bridge void *)listView
                     && fabs(clipListW - listW) < 0.5
                     && fabs(clipPageW - pageW) < 0.5
                     && clipCount == liveCount
                     && now - clipAt < 0.5);

    if (geomSame) {
        CGRect b = listView.bounds;
        // 1.7.57：不裁的时候**必须确保遮罩真的被摘掉**。
        //
        // 旧代码这里是 `if (!clipNeed) return;` —— 只要缓存说「不用裁」就直接返回，
        // 哪怕遮罩还在图层上挂着。缓存还有 0.5 秒有效期，于是「把图标拖出去、
        // 页数掉回 1」的那半秒里遮罩原地不动：它被锚在上一次的多页偏移上，
        // 就成了一条切掉第一个图标的硬竖线（IMG_6975 / IMG_6976）。
        if (!clipNeed) {
            if (mask) {
                [CATransaction begin];
                [CATransaction setDisableActions:YES];
                listView.layer.mask = nil;
                [CATransaction commit];
                objc_setAssociatedObject(listView, kMaskKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                gusing_dockpager_log(@"[DockPager] 单页不需要裁（%lu 个），撤销裁剪",
                                     (unsigned long)liveCount);
            }
            return;
        }
        // 起点永远按「居中」现算，不用缓存里的旧值 —— 缓存里那一份可能是在
        // 列表宽度/偏移都还不一样的那一拍记下来的（就是那条竖线的来源）。
        clipInset = (listW - clipWidth) * 0.5;
        if (clipInset < 0.0) clipInset = 0.0;
        CGRect want = CGRectMake(b.origin.x + clipInset, b.origin.y, clipWidth, b.size.height);
        if (mask && CGRectEqualToRect(mask.frame, want)) return;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        if (!mask) {
            mask = [CALayer layer];
            mask.backgroundColor = [UIColor blackColor].CGColor;
            mask.frame = want;
            listView.layer.mask = mask;
            objc_setAssociatedObject(listView, kMaskKey, mask, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        } else {
            mask.frame = want;
        }
        [CATransaction commit];
        return;
    }

    // 几何变了 / 缓存到期：完整重算一次。
    CGFloat content = GP_contentWidth(listView);
    // 1.7.56：这里不看 content，只看「图标数 vs 每页个数」。
    // 单页时整排本来就在可视区内，遮罩一装就是纯风险（IMG_6974 的硬竖线）。
    BOOL need = GP_needsContentClip(listView);
    CGFloat clipIn = 0, clipW = pageW;
    if (need) {
        CGRect r;
        if (GP_dockClipRect(listView, &r)) {
            clipIn = r.origin.x;
            clipW = r.size.width;
        } else {
            clipIn = GP_rowInset(listView);
            clipW = pageW;
        }
    }
    clipOwner = (__bridge void *)listView;
    clipListW = listW;
    clipPageW = pageW;
    clipInset = clipIn;
    clipWidth = clipW;
    clipNeed = need;
    clipCount = liveCount;
    clipAt = now;

    if (!need) {
        if (mask) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            listView.layer.mask = nil;
            [CATransaction commit];
            objc_setAssociatedObject(listView, kMaskKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            gusing_dockpager_log(@"[DockPager] 单页不需要裁（%lu 个 / 每页 %lu），撤销裁剪",
                                 (unsigned long)liveCount, (unsigned long)GP_appliedPerPage);
        }
        return;
    }
    CGRect b = listView.bounds;
    CGRect want = CGRectMake(b.origin.x + clipIn, b.origin.y, clipW, b.size.height);
    BOOL installed = NO;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (!mask) {
        mask = [CALayer layer];
        mask.backgroundColor = [UIColor blackColor].CGColor;
        mask.frame = want;
        listView.layer.mask = mask;
        objc_setAssociatedObject(listView, kMaskKey, mask, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        installed = YES;
    } else if (!CGRectEqualToRect(mask.frame, want)) {
        mask.frame = want;
    }
    [CATransaction commit];
    if (installed) {
        gusing_dockpager_log(@"[DockPager] 已把 Dock 可视区裁到 %.0f（%@，页宽 %.0f，内容 %.0f）",
                             want.size.width,
                             (fabs(clipW - pageW) < 0.5 ? @"按页宽推算" : @"底板实测"),
                             pageW, content);
    }
}

// 能滑到的最右偏移。
//
// 1.7.37：回到「平移」语义 —— 内容宽 = 图标数 × pitch，
// 最右偏移 = 最后一个图标的右边缘贴住 Dock 右边缘 = count×pitch - 页宽。
//
// 1.7.28~1.7.36 曾经把它写成 (页数-1)×页宽（整页翻页）：那是"一次翻一整页"，
// 滑不到两页之间的位置。用户 2026-12-08 明确要回 1.7.27 的手感：
// 「继续用平移的方法，不用翻页的方法」。
//
// count×pitch - 页宽 一定是 pitch 的整数倍（页宽 = perPage×pitch），
// 所以按 pitch 吸附时最后一格正好右对齐，不会停在半格上、也不会露空白。
//
// 图标数现读（provider 的 GP_pagesTotal 可能滞后一两帧）：
// 拖动结束、刚拖进第 6 个图标的那一刻要按新内容算边界，
// 否则刚插进来的图标会被算到窗口外面（1.7.18 的"拖进去不见了"）。
static CGFloat GP_maxOffset(UIView *listView) {
    if (!GP_pagingOn || GP_pitch <= 0.0) return 0.0;
    CGFloat stride = GP_pageStride(listView);
    if (stride < 100.0) return 0.0;
    NSUInteger count = GP_dockIconCount();
    if (count == 0) return 0.0;
    CGFloat content = (CGFloat)count * GP_pitch;
    return MAX(0.0, content - stride);
}

// 头尾阻尼：越界之后只跟 0.35 的位移，松手会弹回来。
static CGFloat GP_rubber(CGFloat x, CGFloat max) {
    if (x < 0.0) return x * 0.35;
    if (x > max) return max + (x - max) * 0.35;
    return x;
}

// 只写 bounds.origin.x（= UIScrollView 内部的滚动方式）：
// frame 一点不动，Dock 底板宽度、命中测试、长按菜单都不受影响。
static void GP_setOffset(UIView *listView, CGFloat x) {
    if (!listView) return;
    CGRect b = listView.bounds;
    if (fabs(b.origin.x - x) < 0.05) return;
    // 1.7.50：写 bounds 必须显式关掉隐式动画。
    //
    // SpringBoard 的图层树经常处在动画事务里（Dock 抬起 / 文件夹缩放 / 让位动画），
    // 那时每一笔 bounds 变化都可能被 CoreAnimation 补上 0.25s 的默认动画；
    // 拖动时每帧写一次，动画就会层层叠加 —— 手指已经走到 300pt，画面还停在 120pt，
    // 观感就是「黏、卡、跟不上手」。UIScrollView 自己滚动时也是这么做的。
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    listView.bounds = CGRectMake(x, 0, b.size.width, b.size.height);
    // 裁剪框是相对 bounds 的，翻页时必须跟着一起挪，否则可视区会跟着内容滑走。
    GP_syncContentMask(listView);
    [CATransaction commit];
}

// 1.7.54：偏移收口。
//
// 图标被拖出 Dock 之后，内容变短、maxOffset 随之变小，但 bounds.origin 常常还停在
// 上一份内容的位置上（甚至停在「最后一页」的偏移）。系统不会自己把它归零 ——
// 整排于是整体左移一格/一页：第一个图标被底板左边缘切掉一半，再多一格就整个消失。
// 用户 2026-12-10 的两张截图（IMG_6971「第一个图标卡没了」/ IMG_6972「显示一半」）
// 都是这个偏移残留，而不是图标坐标算错：其余五个图标相对位置完全正常。
//
// 这里把窗口钳回 [0, maxOffset]。不足一页时 maxOffset = 0，正好回到系统居中那一版。
// 只在稳定态动手：手势、拖拽、落位窗口期间一律不碰（那些时刻的偏移是「正在动」）。
static void GP_settleOffset(UIView *listView) {
    if (!listView || !GP_takeover) return;
    if (GP_panActive || GP_dragSessionActive() || GP_inInsertWindow()) return;
    if (GP_pitch < 20.0) return;
    CGFloat x = listView.bounds.origin.x;
    if (!isfinite(x)) return;
    // 1.7.57：页数**现算**，不信 GP_pagesTotal。
    // 图标被拖出 Dock 之后 provider 不重跑，账面值会一直停在多页，
    // 于是这里既不肯把偏移归零、也不肯摘掉遮罩 —— 第一个图标就被切掉了。
    NSUInteger livePages = GP_livePages(NULL, NULL);
    // 稳定单页、且窗口本来就在 0 上 —— 这是最常见的一帧。
    // 直接收工，不必再遍历整排图标问 isDragging（那是 30~40 次消息发送）。
    if (livePages <= 1 && fabs(x) < 0.5) {
        GP_offsetValid = NO;
        GP_syncContentMask(listView);   // 顺手确保单页时没有遮罩残留
        return;
    }
    if (GP_anyIconDragging(listView)) return;
    CGFloat maxOff = 0.0;
    if (livePages > 1) {
        maxOff = GP_maxOffset(listView);
        // 翻页开关关着但「每页个数」仍是硬限制时，GP_maxOffset 会返回 0
        // （它只认 GP_pagingOn）。这里按内容宽自己算一遍，免得把窗口强行归零。
        CGFloat stride = GP_pageStride(listView);
        CGFloat content = GP_contentWidth(listView);
        if (content > stride + 1.0 && content - stride > maxOff) maxOff = content - stride;
    }
    CGFloat want = MAX(0.0, MIN(x, maxOff));
    if (fabs(want - x) < 0.5) {
        if (livePages <= 1) GP_offsetValid = NO;
        GP_syncContentMask(listView);
        return;
    }
    GP_offsetX = want;
    GP_offsetValid = (livePages > 1);
    GP_setOffset(listView, want);
    // 账面值跟实际对齐，后面的判断不再被它带偏。
    GP_pagesTotal = livePages;
    static NSTimeInterval lastSettleLog = 0;
    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
    if (now - lastSettleLog > 0.5) {
        lastSettleLog = now;
        gusing_dockpager_log(@"[DockPager] 偏移收口：%.1f → %.1f（%lu 个图标，%lu 页，最多 %.1f）",
                             x, want, (unsigned long)GP_dockIconCount(),
                             (unsigned long)livePages, maxOff);
    }
}

// 系统每次 layoutSubviews 之后调（Hooks 里的 SBDockIconListView 钩子）。
//
// 这是 1.7.1 手感的关键：以前系统一布局就把 bounds.origin 归零，
// 拖动过程中被归零 → 用户的感觉就是「拖不动、松手才跳一页」。
// 现在每趟布局结束都把我们当前的偏移写回去，系统改不动它。
// 记录当前 Dock 的样子：每个图标的 center + 列表显示窗口偏移。
// 正常布局跑完后调用；打开文件夹期间系统怎么改都不管，收起时按这份精确写回。
static void GP_captureDockSnapshot(UIView *listView) {
    if (!listView) { GP_folderSnapshotValid = NO; return; }
    id icons = GP_send(listView, @"icons");
    SEL byIcon = NSSelectorFromString(@"iconViewForIcon:");
    if (!icons || ![listView respondsToSelector:byIcon]) { GP_folderSnapshotValid = NO; return; }
    NSUInteger count = 0;
    if ([icons respondsToSelector:@selector(count)]) {
        count = ((NSUInteger (*)(id, SEL))objc_msgSend)(icons, @selector(count));
    }
    if (count == 0) { GP_folderSnapshotValid = NO; return; }
    NSMutableArray<NSValue *> *centers = [NSMutableArray arrayWithCapacity:count];
    for (NSUInteger i = 0; i < count; i++) {
        id object = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(icons, @selector(objectAtIndex:), i);
        id raw = ((id (*)(id, SEL, id))objc_msgSend)(listView, byIcon, object);
        if (![raw isKindOfClass:[UIView class]]) { GP_folderSnapshotValid = NO; return; }
        CGPoint c = [(UIView *)raw center];
        if (!isfinite(c.x) || !isfinite(c.y)) { GP_folderSnapshotValid = NO; return; }
        [centers addObject:[NSValue valueWithCGPoint:c]];
    }
    GP_folderCenters = centers;
    GP_folderIconCount = count;
    GP_folderOffsetX = listView.bounds.origin.x;
    GP_folderSnapshotValid = YES;
}

// 按快照写回。数量不一致（期间真往 Dock 里加/删了图标）就放弃，交给正常重排。
static BOOL GP_restoreDockSnapshot(UIView *listView) {
    if (!GP_folderSnapshotValid || !listView) return NO;
    id icons = GP_send(listView, @"icons");
    SEL byIcon = NSSelectorFromString(@"iconViewForIcon:");
    if (!icons || ![listView respondsToSelector:byIcon]) return NO;
    NSUInteger count = 0;
    if ([icons respondsToSelector:@selector(count)]) {
        count = ((NSUInteger (*)(id, SEL))objc_msgSend)(icons, @selector(count));
    }
    if (count != GP_folderIconCount) return NO;
    // 页数变少（快照偏移超出当前可滑范围）就放弃：说明 Dock 内容真的变了，
    // 硬写回去会让图标停在半页上，不如交给正常重排。
    if (GP_pagingOn && GP_folderOffsetX > 0.5
        && GP_maxOffset(listView) + 0.5 < GP_folderOffsetX) return NO;
    [UIView performWithoutAnimation:^{
        for (NSUInteger i = 0; i < count; i++) {
            id object = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(icons, @selector(objectAtIndex:), i);
            id raw = ((id (*)(id, SEL, id))objc_msgSend)(listView, byIcon, object);
            if (![raw isKindOfClass:[UIView class]]) continue;
            UIView *iconView = (UIView *)raw;
            iconView.center = [GP_folderCenters[i] CGPointValue];
        }
        CGRect b = listView.bounds;
        listView.bounds = CGRectMake(GP_folderOffsetX, b.origin.y, b.size.width, b.size.height);
    }];
    gusing_dockpager_log(@"[DockPager] 文件夹收起：按快照恢复 %lu 个图标（偏移 %.1f）",
                         (unsigned long)count, GP_folderOffsetX);
    return YES;
}

// 文件夹开着时唯一允许做的写入：把「显示窗口」守回原来的位置。
//
// 开文件夹会让系统重新布局 Dock 并把 bounds.origin 归零 —— 若这里直接 return，
// 原本平移到第 3、4 个图标位置的 Dock 会当场跳回最左边，用户看到的就是
// 「打开文件夹，Dock 动一下」。
// 图标坐标仍旧一个不碰（那是缩放过的坐标系，写进去收不回来），
// 但显示窗口只是「从第几个图标开始看」，与缩放无关，守它是安全的。
//
// 1.7.37：平移模式下不把偏移对齐到整页 —— 保持用户松手时的位置即可。
static void GP_holdPageOffset(UIView *listView) {
    if (!listView || !GP_pagingOn || GP_pagesTotal <= 1) return;
    CGFloat width = GP_pageStride(listView);
    if (width < 100.0) return;
    CGFloat maxOff = GP_maxOffset(listView);
    if (maxOff <= 0.0) return;
    CGFloat target = GP_offsetValid ? GP_offsetX : 0.0;
    if (target < 0.0) target = 0.0;
    if (target > maxOff) target = maxOff;
    GP_offsetX = target;
    GP_offsetValid = YES;
    GP_page = (NSUInteger)llround(target / width);
    if (fabs(listView.bounds.origin.x - target) > 0.5) {
        GP_setOffset(listView, target);
        gusing_dockpager_log(@"[DockPager] 文件夹打开：守住偏移 %.1f", target);
    }
}

void gusing_dockpager_native_dock_afterLayout(UIView *listView) {
    if (!listView || !GP_takeover) return;
    // 只认 Dock 那一个列表视图：桌面页 / 文件夹的列表绝对不能改 bounds。
    if (GP_dockListView) {
        if (listView != GP_dockListView) return;
    } else if (![NSStringFromClass([listView.superview class]) containsString:@"Dock"]) {
        return;
    }
    // 1.7.44：诊断节拍（内部限频：实时报告 15 秒一刷、巡检 2 秒一次、手动触发 1 秒一查）。
    gusing_dockpager_diag_tick();
    // 1.7.70：Dock 内换位在部分系统版本上不走 dragInteraction（GP_dragSession 一直是 NO），
    // 那种情况下让位驱动在这挂起来 —— 列表里有图标 isDragging 就开，松手没有 dragging 自己停。
    if (!GP_dragGapLink && GP_anyIconDragging(listView)) GP_dragGapTickerStart();
    // 1.7.61：排序压缩期间把图标尺寸跟格宽同步（只改尺寸，不碰坐标）。
    // 不这么做的话：位置按 41pt 一格、图标还是 64pt，整排叠成一坨（IMG_6999）。
    GP_syncReorderIconSize(listView, NO);
    {
        static NSTimeInterval GP_lastLayoutEventAt = 0;
        NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
        if (now - GP_lastLayoutEventAt >= 0.25) {
            GP_lastLayoutEventAt = now;
            gusing_dockpager_diag_event(@"布局：%lu 个图标 / %lu 列 / 图标 %.1f / 高 %.0f / 偏移 %.0f",
                                         (unsigned long)GP_dockIconCount(),
                                         (unsigned long)GP_appliedCount, GP_appliedIcon,
                                         listView.bounds.size.height, listView.bounds.origin.x);
        }
    }
    // 1.7.29：起一次「整排对账」循环。系统在文件夹收起时把图标写成 i*pitch 之后
    // 不会自己再排一趟，只能由我们定期看一眼、发现偏了借系统布局修回来。
    GP_startVerifyWatch();
    // 1.7.38：每轮布局比对图标数 —— 有人被拖进 Dock 就开一个落位窗口，
    // 窗口内 bounds / center 一个字节都不写（详见文件头的说明）。
    GP_noteInsertIfNeeded(listView);
    // 桌面上开着文件夹：一个字节都不写。
    //
    // 开文件夹时系统给整个桌面（含 Dock）做缩放转场，坐标是缩放过的；而且这段动画
    // 挂在文件夹控制器自己的容器上，不在 Dock 的祖先链里 ——
    // GP_hasAnimatingAncestor 看不到，afterLayout 会照旧把每个图标的 center
    // 按 i*pitch 写死，值就留在缩放空间里。收起文件夹后表现为：图标变大、
    // 整排比屏幕宽、两头被切、Dock 底板也不见了（2026-11-27 IMG_6544）。
    // 这里直接让开，等文件夹收起后再整体重排一次。
    if (gusing_dockpager_folder_is_open()) {
        GP_folderHeld = YES;
        // 1.7.32：诊断日志（只在状态真的变化时打一条）。
        // 1.7.30/31 两版都栽在「以为走进了文件夹分支、其实没走」这种判断上，
        // 而日志里一条痕迹都没有，只能靠猜。现在进入这个分支一定留痕：
        // 打印判据、页号、内容偏移，下次对着时间戳就能看出走的是哪条路。
        static CGFloat loggedOffset = -1;
        static BOOL loggedOnce = NO;
        CGFloat nowOffset = listView.bounds.origin.x;
        if (!loggedOnce || fabs(nowOffset - loggedOffset) > 1.0) {
            loggedOnce = YES;
            loggedOffset = nowOffset;
            gusing_dockpager_log(@"[DockPager] 文件夹分支：animating=%d，当前偏移 %.1f，页 %lu/%lu，图标 %lu 个",
                                 GP_folderIsAnimating() ? 1 : 0,
                                 nowOffset,
                                 (unsigned long)(GP_page + 1), (unsigned long)GP_pagesTotal,
                                 (unsigned long)GP_dockIconCount());
        }
        GP_holdPageOffset(listView);
        // 1.7.48：这个分支里**无条件**同帧对账。
        // 1.7.47 还要求 !GP_folderIsAnimating()，而这面旗在文件夹打开后往往一直是 YES，
        // 结果同帧对账一次都没跑过，只能靠 0.3 秒巡检 —— 用户看到的那一帧错位就是它。
        GP_syncRowX(listView);
        return;
    }
    if (GP_folderHeld) {
        // 刚收起：系统的缩放转场可能还没结束，这时候写 center 会跟动画抢，
        // 表现就是收起瞬间图标被硬拽一下。等动画彻底停干净再来。
        if (GP_hasAnimatingAncestor(listView) || GP_ancestorIsTransformed(listView)) {
            GP_scheduleAnimationSettle(listView);
            return;
        }
        GP_folderHeld = NO;
        GP_cachedCountAt = 0;
        // 优先按快照精确恢复：图标数量没变就一个像素都不动。
        // 以前这里无条件「按 i*pitch 重算一遍」，只要页宽有一点漂移，
        // 收起文件夹时整排就会挪一下 —— 用户说的「打开文件夹，Dock 动一下」。
        if (GP_restoreDockSnapshot(listView)) {
            CGFloat w = GP_pageStride(listView);
            if (w > 1.0) GP_page = (NSUInteger)llround(GP_folderOffsetX / w);
            GP_offsetX = GP_folderOffsetX;
            GP_offsetValid = YES;
            if (GP_expectedColumns(GP_dockIconCount()) != GP_appliedCount) {
                GP_needRelayout = YES;
                GP_scheduleRelayout();
            }
            return;
        }
        GP_needRelayout = YES;
        GP_scheduleAnimationSettle(listView);
        return;
    }
    // 系统拖拽会话期间不写 bounds、不写图标 center：
    // 拖一个桌面 App 经过 Dock 时，翻页手势会被当成横向滑动，整排跟着手指滚走；
    // 松手后 drop 的重排又会和系统落位动画抢同一份坐标。两头都不碰，会话结束再收尾。
    if (GP_dragSessionActive()) {
        // 不在这里置 GP_needRelayout：只是把桌面图标挪个位置也会走到这，
        // 没必要让 Dock 跟着重排一次。真正拖入/移出时，applyNow 与
        // 下面的容量比对会自己把 GP_needRelayout 置上。
        //
        // 但有一件事必须做：把可视窗口外的图标挡住。开文件夹那次闪，就是裁剪被关掉、
        // 第 2 页的图标露到 Dock 外面；拖放期间被搬回第 2 页的图标同样不能外露。
        if (!GP_didClip) {
            GP_originalClip = listView.clipsToBounds;
            GP_didClip = YES;
        }
        if (GP_needsContentClip(listView) && !listView.clipsToBounds) listView.clipsToBounds = YES;
        // 拖拽期间也要把整排摆回一行：provider 的「就地改配置」在这台机器上
        // 不进布局（自检读回 0 列），系统会按原生 4 列把 5 个以上的图标折成两行。
        // 正在被手指拖的图标、正在做让位/落位动画的图标由 GP_applyPagingFrames
        // 逐个跳过 —— 只跳过「正在动的」，不动「已经站好的」。
        GP_applyPagingFrames(listView, YES);
        return;
    }
    // 1.7.50：**滑动轻量路径**（手指拖动 + 松手后的惯性）。
    //
    // 滑动时 bounds.origin 每帧都在变，系统每帧都会走一趟 layoutSubviews。
    // 旧代码在这条路上照旧干全套：量可视宽（convertRect）、遍历 icons 算行基准、
    // 给每个图标重写一遍 center、再守一遍偏移、最后拍一份 Dock 快照 ——
    // 全是「值本来就没变」的重复写入：每帧 5~8 次 setCenter + 一次数组分配。
    // 用户反馈的「Dock 滑动卡卡的、不丝滑」就是这笔开销：滚动本身只该改 bounds。
    //
    // 现在滑动期间只守两件真正会变的事：裁剪、显示窗口。图标坐标一个字节都不写
    // （center 是列表自己的内容坐标系，滚动不改变它）。手势结束那一下由
    // stepScroll 的收尾 / GP_scheduleVerify 做一次完整对账，足够。
    // 1.7.55：这里不再每帧遍历整排图标问 isDragging。
    // 拖图标的那一拍 GP_panActive 本来就是 NO（Began 时判过、中途也复核过），
    // 所以「panActive」本身已经足够说明「这一拍只是滚动」。
    if (GP_panActive) {
        // 1.7.56：先记下「原来的裁剪状态」再开裁剪。
        // 以前这里直接置 YES，若恰好发生在 didClip 记账之前，GP_originalClip 就会
        // 被记成 YES —— 等回到单页该恢复时永远恢复不到 NO，整排继续被切。
        if (!GP_didClip) {
            GP_originalClip = listView.clipsToBounds;
            GP_didClip = YES;
        }
        if (!listView.clipsToBounds && GP_needsContentClip(listView)) {
            listView.clipsToBounds = YES;
        }
        if (GP_offsetValid && !GP_inInsertWindow()) GP_setOffset(listView, GP_offsetX);
        return;
    }
    GP_cachedCountAt = 0; // 本轮系统布局后模型已可能变化，不能沿用拖入前的0.4秒快照。
    NSUInteger count = GP_dockIconCount();
    // 列数口径必须和 provider（GP_expectedColumns）完全一致，否则每轮布局都以为列数不对。
    NSUInteger desired = GP_expectedColumns(count);
    if (desired != GP_appliedCount) GP_needRelayout = YES;
    if (GP_needRelayout && !GP_panActive && !GP_anyIconDragging(listView)) GP_scheduleRelayout();
    if (GP_livePages(NULL, NULL) <= 1 && GP_appliedCount <= GP_nativeColumns && count <= GP_nativeColumns) {
        // 1.7.32：打开文件夹的转场里系统正在改写 offset，这条分支会把 offset 写 0、
        // 再把这一刻存成「打开前的快照」—— 关掉文件夹后就回不来了。转场里直接让开。
        if (GP_folderIsAnimating()) return;
        if (GP_didClip) listView.clipsToBounds = GP_originalClip;
        GP_setOffset(listView, 0.0);
        // 1.7.57：偏移本来就是 0 时 GP_setOffset 会短路，遮罩就没人摘 —— 这里补一刀。
        GP_syncContentMask(listView);
        GP_offsetX = 0.0;
        GP_offsetValid = NO;
        GP_captureDockSnapshot(listView);
        return;
    }
    if (GP_afterLayoutInside) return;
    GP_afterLayoutInside = YES;
    @try {
        // 不改 frame 或 bounds.size，不与系统布局形成反馈循环。
        // 转场动画期间不量宽度：convertRect 会把缩放算进去，pitch 一偏，
        // 整排图标就被按错误间距重排 —— 用户看到的就是「开完文件夹，下面图标挪了」。
        BOOL animating = GP_hasAnimatingAncestor(listView);
        if (!animating && GP_refreshVisualWidth(listView)) GP_needRelayout = YES;
        CGFloat stride = GP_pageStride(listView);
        if (stride < 100.0) return;
        if (!GP_didClip) {
            GP_originalClip = listView.clipsToBounds;
            GP_didClip = YES;
        }
        // 转场期间一个字节都不碰。以前这里把 Dock 列表和最多 5 层祖先的
        // clipsToBounds 全部关掉，分页窗口外的图标就会露到 Dock 圆角外，
        // 动画结束再收回 —— 用户看到的就是「打开文件夹时 Dock 闪一下」。
        if (animating) {
            GP_scheduleAnimationSettle(listView);
            return;
        }
        BOOL dragging = GP_anyIconDragging(listView);
        // 需要裁剪的那几帧（真有第 2 页）**始终**裁剪，不看 dragging：
        // drop 刚松手、GP_dragSessionActive() 已翻成 NO、但图标还认 isDragging 的那几帧，
        // 裁剪被临时关掉的话，第 2 页的图标会从 Dock 右侧露出来。
        //
        // 1.7.56：裁剪只由「图标数 vs 每页个数」决定。
        //
        // 以前这里是 `(pagesTotal > 1) || GP_appliedPaged`，而 GP_appliedPaged 在
        // 「设置 6 个、只放 5 个」时也是 YES —— 于是一个根本没有第二页的 Dock
        // 也一直开着 clipsToBounds。只要 bounds.origin 残留一点（或者遮罩被装歪），
        // 整排就被切在 Dock 中段：IMG_6974「第一个图标只剩一半 / 放第六个就没了」。
        BOOL needClip = GP_needsContentClip(listView);
        listView.clipsToBounds = needClip ? YES : GP_originalClip;
        // 图标拖拽和文件夹布局都保持当前偏移，不再还原到粗略页号。
        CGFloat target = GP_offsetValid ? GP_offsetX : 0.0;
        // 1.7.57：单页判断改成**现算**（GP_livePages），不再看账面值 GP_pagesTotal。
        // 把图标拖出 Dock 之后 provider 不重跑，账面值一直是 2，于是这里永远不肯把
        // 偏移归零 —— 整排横移一格，第一个图标被推出左边窗口。
        NSUInteger livePagesNow = GP_livePages(NULL, NULL);
        if (livePagesNow <= 1) target = 0.0;
        // 把账面值刷新成现算值：下游所有「单页 / 多页」判断（手势、摆位、裁剪、
        // 事件拦截）都读这一个变量，源头一改，它们全部立刻跟着回到单页口径。
        GP_pagesTotal = livePagesNow;
        if (!GP_panActive || dragging) {
            CGFloat maxOff = GP_maxOffset(listView);
            target = MAX(0.0, MIN(target, maxOff));
            // 1.7.37：平移模式不再把偏移对齐到整页边界。
            // 系统每趟布局都可能把 offset 归零（文件夹转场时最明显），
            // 这里把记住的偏移原样写回去即可。半格现在不是错误，
            // 而是正常的滚动位置 —— 正是 1.7.27 的手感。
            CGFloat w = GP_pageStride(listView);
            GP_page = (w > 1.0) ? (NSUInteger)llround(target / w) : 0;
        }
        GP_offsetX = target;
        GP_offsetValid = YES;
        // 1.7.38：落位窗口内不写显示窗口。系统正带着整排做落位动画，
        // 这时把 bounds.origin 改一下 = 整排横向硬跳（就是「拉扯一下」）。
        // 窗口结束后 GP_glideIconsIntoPlace 会用 0.22 秒把窗口滑回去。
        if (!GP_inInsertWindow()) GP_setOffset(listView, target);
        // 1.7.57：**每趟布局都同步一次遮罩**，不再只在「真的写了偏移」时才同步。
        //
        // 旧路径里 GP_setOffset 有个 0.05pt 的短路：偏移没变就直接返回，连带跳过了
        // 遮罩同步。于是系统自己把 bounds.origin 改掉的那些帧（drop 落位、转场）
        // 没有任何人重新对齐遮罩 —— 遮罩留在旧锚点上，成了一条切掉第一个图标的竖线。
        // 同步本身很便宜：几何没变时只比对一次 frame，变了才写一个 x。
        if (GP_inInsertWindow()) GP_syncContentMask(listView);
        // 每轮系统布局：守显示窗口，并把整排图标摆回「第 i 个占第 i 格」。
        //
        // 这一步不能省。实测（2026-11-26，1.7.19）：provider 那份「就地改配置」
        // 在 iOS 16.5 上根本不进布局 —— 自检读回 0 列，系统照旧按原生 4 列排，
        // 7 个图标直接排成 4×2 两行、整体跑到 Dock 上下外面，Dock 看着是空的。
        // 真正让图标站在一行的就是这里。
        // 唯一的例外是「系统正在做 drop 落位动画」：那一刻不碰 center（见函数内部）。
        GP_applyPagingFrames(listView, YES);
        // 1.7.32：同帧对账（函数内部只在「稳定态、非文件夹」时才动手）。
        GP_syncRowX(listView);
        // 1.7.54：窗口钳回内容范围（拖出图标后 offset 残留 = 第一个图标被切）。
        GP_settleOffset(listView);
        // 布局稳定后留一份快照：打开文件夹期间系统随便改，收起时按它精确写回。
        //
        // 1.7.32：存快照前必须确认「文件夹没开、也没有转场」。
        // 打开文件夹最初几帧 folder_is_open 还是 NO，流程会一路走到这里，
        // 而系统此刻已经把整排写坏、offset 归零 —— 旧代码会把这一瞬间存成
        // 「打开前的状态」，关掉文件夹再照它写回，于是永远回不来。
        if (!GP_anyIconDragging(listView) && !GP_justDropped() && !GP_inInsertWindow()
            && !gusing_dockpager_folder_is_open() && !GP_folderIsAnimating()) {
            GP_captureDockSnapshot(listView);
        }
    } @catch (__unused NSException *exception) {
    } @finally {
        GP_afterLayoutInside = NO;          // return 也不能把闸门留在「关」上
    }
}

// 按「第 i 个图标占第 i 个格子」把图标摆好，并把列表视图的显示窗口挪到当前页。
//
// 只改 bounds.origin（= UIScrollView 内部的做法），frame 一点不动：
// Dock 底板宽度、命中测试、长按菜单全都不受影响。图标本身位置不对时才写 frame，
// 位置对就一个字节都不碰（避免和系统自己的布局打架、闪）。
// 拖放期间系统还在用上一份布局时，多出来的图标会被折到第二行（Dock 下方）。
// 这里只把「已经掉到第一行下面」的图标搬回第一行，其余一个都不碰：
// 它们的水平位置正由系统的拖放动画带着，写进去就是把动画掐断、落点又偏。
static void GP_fixWrappedIcons(UIView *listView) {
    if (!listView || GP_pitch <= 1.0) return;
    id icons = GP_send(listView, @"icons");
    SEL byIcon = NSSelectorFromString(@"iconViewForIcon:");
    if (!icons || ![listView respondsToSelector:byIcon]) return;

    NSUInteger count = 0;
    if ([icons respondsToSelector:@selector(count)]) {
        count = ((NSUInteger (*)(id, SEL))objc_msgSend)(icons, @selector(count));
    }
    if (count == 0) return;

    CGFloat icon = GP_appliedIcon > 0.5 ? GP_appliedIcon : (GP_pitch - GP_appliedGap);
    CGFloat left = (GP_pitch - icon) * 0.5 + GP_rowInset(listView);
    // 1.7.45：行基准取「下中位数」。理由同 GP_applyPagingFrames ——
    // 折行时多数图标还在第一行，中位数就是第一行的 y；少数派带着 min 跑。
    CGFloat ys[64];
    NSUInteger yn = 0;
    for (NSUInteger i = 0; i < count && yn < 64; i++) {
        id object = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(icons, @selector(objectAtIndex:), i);
        id raw = ((id (*)(id, SEL, id))objc_msgSend)(listView, byIcon, object);
        if (![raw isKindOfClass:[UIView class]]) continue;
        if ([raw respondsToSelector:NSSelectorFromString(@"isDragging")]
            && ((BOOL (*)(id, SEL))objc_msgSend)(raw, NSSelectorFromString(@"isDragging"))) continue;
        // 正在飞的图标（落位/让位动画）不能当行高基准：它可能还在屏幕中间，
        // y 比 Dock 里的图标小得多，拿它当第一行就会把整排搬上去。
        if (GP_viewIsDroppingIntoPlace((UIView *)raw)) continue;
        CGFloat y = [(UIView *)raw center].y;
        if (isfinite(y)) ys[yn++] = y;
    }
    if (yn == 0) return;
    for (NSUInteger a = 1; a < yn; a++) {
        CGFloat key = ys[a];
        NSInteger b = (NSInteger)a - 1;
        while (b >= 0 && ys[b] > key) { ys[b + 1] = ys[b]; b--; }
        ys[b + 1] = key;
    }
    CGFloat rowCenter = ys[(yn - 1) / 2];
    // 1.7.53：不满一页时系统把这一排居中摆，第 i 个图标落在「偏移 + i」格。
    // 搬回第一行时也要带上同样的偏移，否则会把它从居中的位置拽到左边。
    CGFloat offsetCols = 0.0;
    if (GP_pagesTotal <= 1 && GP_appliedPerPage >= 3 && count < GP_appliedPerPage) {
        offsetCols = ((CGFloat)GP_appliedPerPage - (CGFloat)count) * 0.5;
    }

    for (NSUInteger i = 0; i < count; i++) {
        id object = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(icons, @selector(objectAtIndex:), i);
        id raw = ((id (*)(id, SEL, id))objc_msgSend)(listView, byIcon, object);
        if (![raw isKindOfClass:[UIView class]]) continue;
        UIView *view = (UIView *)raw;
        if ([view respondsToSelector:NSSelectorFromString(@"isDragging")]
            && ((BOOL (*)(id, SEL))objc_msgSend)(view, NSSelectorFromString(@"isDragging"))) continue;
        CGPoint center = view.center;
        // 折行是一整行的高度（几十 pt）；这里给 8pt 容差，只处理真正掉下去的那个，
        // 系统落位动画里的轻微上下弹动不碰。
        if (!isfinite(center.y) || center.y - rowCenter <= 8.0) continue;
        CGFloat targetX = ((CGFloat)i + offsetCols) * GP_pitch + left + icon * 0.5;
        GP_setViewCenter(view, CGPointMake(targetX, rowCenter));
        gusing_dockpager_log(@"[DockPager] 第 %lu 个图标被折到第二行，搬回第一行",
                             (unsigned long)(i + 1));
    }
}

// 这个图标视图上是不是正跑着「落位动画」。
//
// 判定见下面 GP_viewIsBeingMoved；这里额外加一层「按图标各记一份」的超时兜底，
// 免得某个常驻动画让整排永远不许摆位 —— 1.7.19 就是这么把 Dock 摆空的。
static const void *kGPDropFirstSeenKey = &kGPDropFirstSeenKey;

// 系统是不是正在「动」这个图标。
//
// 1.7.25 以前这里只认「CABasicAnimation + keyPath 含 position + 不循环」。
// 但 iOS 16 的落位既不一定是 CABasicAnimation，也不一定挂在 position 上：
// 常见的是 CASpringAnimation、CAKeyframeAnimation，或者整个包进 CAAnimationGroup
// 挂在 transform / bounds 上。判定漏掉的图标就会被我们按 i*pitch 就地写死，
// 系统的落位动画下一帧又把它拉回去 —— 用户看到的就是
// 「放入 app 后，那个 app 往中间闪一下，然后又回复」（2026-11-27 IMG_6543）。
//
// 所以这里放宽成：只要这个图层上挂着**有限时长、播完自动摘掉**的动画，
// 就认为系统在动它，一个字节都不碰，等它自己停。
// 编辑模式的抖动是「无限循环 + 播完不摘」，必须排除，否则永远不许我们摆位
// （1.7.19 把 Dock 摆空就是踩了这个）。
static BOOL GP_viewIsBeingMoved(UIView *view) {
    NSArray *keys = view.layer.animationKeys;
    if (keys.count == 0) return NO;
    for (NSString *key in keys) {
        CAAnimation *animation = [view.layer animationForKey:key];
        if (!animation) continue;
        if (isinf(animation.repeatCount) || animation.repeatCount > 0.5) continue;
        if (!animation.removedOnCompletion) continue;
        return YES;
    }
    return NO;
}

static BOOL GP_viewIsDroppingIntoPlace(UIView *view) {
    // 兜底：正常的落位动画只有 0.2~0.4 秒。要是「正在落位」超过 1.2 秒还没结束，
    // 说明判断错了（比如某个常驻动画恰好长得像）—— 立刻放行，
    // 宁可多摆一次位，也不能让 Dock 一直空白（1.7.19 的教训）。
    //
    // 计时必须**按图标各记一份**。1.7.21 用的是文件级 static firstSeen，
    // 遍历时第一个「没有动画」的图标就会把它清成 0 —— 于是每个有动画的图标
    // 都被当成「刚开始落位」，1.2 秒的兜底永远到不了；反过来，只要整排里
    // 有一个图标常驻着类似动画，Dock 就再也不摆位了。
    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
    BOOL looksLikeDrop = GP_viewIsBeingMoved(view);
    NSNumber *firstSeen = objc_getAssociatedObject(view, kGPDropFirstSeenKey);
    if (!looksLikeDrop) {
        if (firstSeen) objc_setAssociatedObject(view, kGPDropFirstSeenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return NO;
    }
    if (!firstSeen) {
        objc_setAssociatedObject(view, kGPDropFirstSeenKey, @(now), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return YES;
    }
    if (now - firstSeen.doubleValue > 1.2) {
        objc_setAssociatedObject(view, kGPDropFirstSeenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return NO;
    }
    return YES;
}

// 刚把图标放进 Dock 之后的一小段（0.6 秒）。
// 这段时间系统的落位动画可能还在跑，我们对「列表末尾那个」图标一个字节都不写。
static BOOL GP_justDropped(void) {
    if (GP_lastDropAt <= 0) return NO;
    return ([[NSProcessInfo processInfo] systemUptime] - GP_lastDropAt) < 0.6;
}

// 写图标坐标的唯一入口。
//
// 平时必须关掉隐式动画（我们是「对账」，不是「表演」，开动画会拖尾一帧）；
// 只有在落位收尾（GP_writesAnimated）时才让 UIView 动画接管 —— 那一次
// 差多少都只滑 0.22 秒，不会有硬位移。
static void GP_setViewCenter(UIView *view, CGPoint center) {
    if (!view) return;
    if (GP_writesAnimated) {
        view.center = center;
        return;
    }
    [UIView performWithoutAnimation:^{
        view.center = center;
    }];
}

static void GP_applyPagingFrames(UIView *listView, BOOL repositionIcons) {
    if (!listView || GP_applyingFrames) return;
    // 1.7.38：刚落进一个新图标时不写显示窗口 —— 系统正带着整排做落位动画，
    // 这时写 bounds.origin 就是整排横向硬跳一下。
    //
    // 1.7.46：**只挡住窗口，不再挡住图标位置**。以前这里直接 return，
    // 于是「拖 App 经过 Dock / 刚放下」的 0.55 秒里，第 6 个图标被系统按
    // 430 宽居中摆成半截在屏幕外，没人管（IMG_6868）。
    // 图标位置现在照摆：写的是「i×pitch」这个唯一答案，落位动画的终点
    // 因此第一帧就是对的，不存在「先弹下去再拉回」。
    BOOL inserting = GP_inInsertWindow();
    BOOL landing = inserting || GP_justDropped();
    CGFloat width = GP_pageStride(listView);
    if (width < 100.0) return;
    // 转场（开/关文件夹、Dock 缩放）期间连 bounds 都不写：
    // 系统正在缩放列表，这时候改显示窗口 = 动画中途整排横跳一下。
    // 落位统一交给 GP_scheduleAnimationSettle 在动画结束后补。
    // 开着文件夹时同样一个字都不写：那会儿坐标系是被缩放过的，
    // 写进去的值收完文件夹也不会自己回来（2026-11-27 IMG_6544 就是这么坏的）。
    BOOL busy = GP_dockIsBusyTransition(listView);
    // 1.7.47：**静态**开着文件夹不再算忙碌。
    //
    // center / bounds.origin 写的都是列表自己的内容坐标系，祖先那层缩放
    // （文件夹打开时桌面被整体缩放）不参与 —— 1.7.34 已在真机上验证过。
    // 旧代码把「文件夹开着」整段当成忙碌，于是系统在打开文件夹时把整排
    // 居中成 -43 时我们一个字节都不写，只能等关掉之后靠自愈补回：
    // 用户看到的就是「打开文件夹 Dock 往前移动一个 app，然后又恢复」。
    // 现在只挡真正的转场动画（hasAnimatingFolder / 祖先链上的 CAAnimation）。
    if (busy && gusing_dockpager_folder_is_open() && !GP_folderIsAnimating()) {
        busy = NO;
    }
    if (busy) {
        // 1.7.46：拖拽 / 落位期间，祖先链上一直挂着「Dock 抬起」的 scale 动画，
        // 于是这里以前整段时间都让开 —— 而第 6 个图标被系统按 430 宽居中摆成
        // 两头各切一半（IMG_6868 的 7.8s / 13.0s）正是那时候。
        // 祖先缩放不影响列表里的坐标（center 写的是列表自己的坐标系），
        // 所以这两个状态只挡「文件夹缩放」，不挡「Dock 抬起」。
        BOOL dragLike = GP_dragSessionActive() || GP_dropSessionActive()
            || GP_justDropped() || GP_inInsertWindow();
        BOOL folderLike = gusing_dockpager_folder_is_open() || GP_folderIsAnimating();
        if (!dragLike || folderLike) return;
        busy = NO;
    }

    BOOL paging = (GP_pagesTotal > 1);
    // 翻页几何（每格 P 宽）和「单页均分」是两套完全不同的摆法：
    // 前者每格等宽、图标居中在格子里；后者从内边距 35 开始按图标+间距累加。
    // 用错一套就是「图标整体偏左/偏右、最后一格被切」。
    BOOL grid = (paging || GP_appliedPaged);
    if (!paging) {
        if (fabs(listView.bounds.origin.x) > 0.5) {
            CGRect b = listView.bounds;
            listView.bounds = CGRectMake(0, 0, b.size.width, b.size.height);
        }
        // 稳定单页（固定 perPage 列）交给系统摆：系统会把不足一页的那几个图标
        // 整排居中，我们按 i*pitch 从左往右摆反而会把整排推到左边，
        // 4 个图标时就比原生偏半格 —— 拖入第 5 个时又要再挪一次，正是错位的来源。
        if (GP_appliedPaged) return;
        // 单页但「我们改过列数」时，也按算好的几何摆一次：系统对
        // 「内边距 + 算间距宽度」的处理不一定和我们一致，摆一遍最稳。
        // 只在「我们主动重排」之后摆（repositionIcons），系统自己那趟布局不碰 ——
        // 两边各摆一次就是你看到的图标抖动。
        if (!repositionIcons || (GP_appliedCount <= GP_nativeColumns && GP_dockIconCount() <= GP_nativeColumns)
            || GP_appliedIcon <= 0.5) return;
    }

    GP_applyingFrames = YES;
    @try {
        // 1. 显示窗口（多页才需要）
        if (paging) {
            CGFloat targetX = GP_offsetValid ? GP_offsetX : 0.0;
            // 1.7.37：平移模式只把偏移钳进内容范围，不对齐整页。
            // 系统自己那趟布局会把 offset 归零，这里写回我们记住的位置；
            // 任意格位置都是合法落点 —— 这正是 1.7.27 的平移手感。
            // Dock 内原生拖拽时，icons 数组会短暂包含/移除占位项。
            // GP_maxOffset 直接按这一帧的数组个数计算，可能瞬间缩小一整格；
            // 若把临时上限写回 GP_offsetX，后续系统布局便会把用户拖动前的页偏移
            // 锁在错误位置（iOS 16.5 实测：临时 6 项把 maxOffset 变成 74，随后归零）。
            // 拖动与落位期间保持已保存偏移不变；等最终模型稳定后再按真实数量钳制。
            BOOL holdDragOffset = GP_dragSessionActive() || GP_dropSessionActive()
                || GP_dockReorderOngoing() || GP_justDropped() || GP_inInsertWindow();
            if (!GP_panActive && !holdDragOffset) {
                CGFloat maxOff = GP_maxOffset(listView);
                targetX = MAX(0.0, MIN(targetX, maxOff));
                GP_page = (width > 1.0) ? (NSUInteger)llround(targetX / width) : 0;
            }
            if (!busy && !landing && !holdDragOffset) GP_setOffset(listView, targetX);
            if (!holdDragOffset) {
                GP_offsetX = targetX;
                GP_offsetValid = YES;
            }
        }

        // 仅显式重排后校正水平方向；普通滑动绝不改图标视图。
        if (!repositionIcons) return;
        // 转场动画（开/关文件夹、Dock 缩放）期间不写图标 center：
        // 此时坐标系被缩放，写进去就是把整排拽偏，动画结束后也回不来。
        // 拖拽/落位不算转场（见 GP_dockIsBusyTransition）。
        if (busy) return;
        // 1.7.59：Dock 内排序期间不写 center —— 系统的让位/掉头动画要完整跑完。
        if (GP_reorderCompressed) return;
        // 1.7.82：Dock 内排序期间（含拖动中）整段不按模型下标写图标 center。
        // 真机 1.7.81 报告 21:50:49.341 起采样里 `363, 511, 363`、`289…289`、`215…215`
        // 两两重叠：被拖的源视图系统并不隐藏（显/1.0，isDragging=NO），
        // 它在这里被按「模型下标 i × pitch」写到 363 → 289 → 215，
        // 正好压到我们钉在让位目标上的邻居身上。
        if (GP_dockReorderOngoing()) return;
        // 1.8.0：系统原生落位动画（0.6 秒窗口）期间整排一个字节都不写 —— 让它的动画自己跑完。
        if (GP_justDropped()) return;
        // 1.7.80：落位静默窗口里整排一个字节都不写 —— 那 0.2 秒归位动画正在跑，
        // 这里再硬写一遍就是把它从中间掐断（用户说的「闪一下」有一半来自这里）。
        if (GP_inDropSettle()) return;
        // 有图标正被系统动画搬进新格子（drop 的落位动画）：这一个图标不碰，
        // 逐个跳过。系统的落位动画要跑 0.2~0.4 秒，中间会插进好几趟 layoutSubviews；
        // 以前每趟都按 i*pitch 把整排写死 —— 动画被从中间掐断，就是「错乱一下」。
        // 注意是「逐个跳过」而不是「整排跳过」：整排跳过会让 8 个图标在拖拽期间
        // 被系统按原生 4 列折成两行（那台机器的 provider 配置不进布局）。
        // 2. 图标落位（顺序取 icons 数组，iconViewMap 的 key 顺序不可靠）
        id icons = GP_send(listView, @"icons");
        SEL byIcon = NSSelectorFromString(@"iconViewForIcon:");
        NSUInteger count = 0;
        if (icons && [listView respondsToSelector:byIcon]) {
            count = ((NSUInteger (*)(id, SEL))objc_msgSend)(icons, @selector(count));
            CGFloat pitch = GP_pitch > 1.0 ? GP_pitch : (width / 4.0);
            CGFloat icon = GP_appliedIcon > 0.5 ? GP_appliedIcon : (pitch - GP_appliedGap);
            // 1.7.58：图标宽绝不能超过一格。页宽一旦被量小（编辑模式的容器），
            // GP_appliedIcon 还停在 60 而 pitch 只有 44，按 i*pitch 落位就是整排互相压住。
            // 这里封顶到「格宽−2」，宁可图标小一圈，也不让它们叠在一起。
            if (icon > pitch - 2.0) icon = MAX(20.0, pitch - 2.0);
            // 1.7.52：内容居中偏移。列表是整屏宽（430），而内容只有底板宽（370），
            // 系统把内容整条居中 —— 内容坐标 0 点落在屏幕 30 处。所有格位都要从这里起算，
            // 否则整排左移 30pt（4/5/6 个时第一个图标露出底板，2026-12-10 三张截图）。
            CGFloat rowInset = GP_rowInset(listView);
            CGFloat left = (grid ? (pitch - icon) * 0.5 : GP_INSET) + rowInset;
            // 取系统第一行的中心，不把图像尺寸误当成SBIconView高度。
            // 只统计「已经停稳」的图标：正在被手指拖的、正在做落位/让位动画的都不算。
            // 以前只排除 isDragging，而 drop 松手后 isDragging 会**先**翻成 NO、
            // 落位动画还要再跑 0.2~0.4 秒。那几帧里新图标还悬在屏幕中间往下飞，
            // 它的 y 就成了整排最低值 —— 整排（包括它自己）被瞬间搬到它当时的 y 上，
            // 下一帧又被系统动画拉回 Dock。这就是「往中间闪一下再回复」的另一半。
            // 1.7.45：行基准取**下中位数**，不取最小值、也不取平均。
            //
            // 只要有一个图标不在这一行（拖入第 6 个时的折行中间态、系统把某个图标
            // 往上/往下带了一格），min 就会被那一个带跑：22:54 那次整排掉到屏幕下沿，
            // 就是行基准读到了「野」的那一个。中位数对「少数派」免疫：
            //   5 个在 53、1 个在 10  → 53（对）
            //   5 个在 10、1 个在 96  → 10（对，此时第一行就是 10）
            CGFloat ys[64];
            NSUInteger yn = 0;
            for (NSUInteger i = 0; i < count && yn < 64; i++) {
                id object = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(icons, @selector(objectAtIndex:), i);
                id raw = ((id (*)(id, SEL, id))objc_msgSend)(listView, byIcon, object);
                if (![raw isKindOfClass:[UIView class]]) continue;
                if ([raw respondsToSelector:NSSelectorFromString(@"isDragging")]
                    && ((BOOL (*)(id, SEL))objc_msgSend)(raw, NSSelectorFromString(@"isDragging"))) continue;
                if (GP_viewIsDroppingIntoPlace((UIView *)raw)) continue;
                CGFloat y = [(UIView *)raw center].y;
                if (!isfinite(y)) continue;
                ys[yn++] = y;
            }
            CGFloat rowCenter = NAN;
            if (yn > 0) {
                for (NSUInteger a = 1; a < yn; a++) {          // 插入排序，n ≤ 64
                    CGFloat key = ys[a];
                    NSInteger b = (NSInteger)a - 1;
                    while (b >= 0 && ys[b] > key) { ys[b + 1] = ys[b]; b--; }
                    ys[b + 1] = key;
                }
                rowCenter = ys[(yn - 1) / 2];                  // 下中位数
            }
            // 第一行的 y 必须落在列表自己的可视范围里。
            //
            // 系统一旦把这排折成两行，两行会被垂直居中到 106pt 高的列表里：
            // 第一行跑到 y<0、第二行压到列表下沿。照抄第一行的 y 就等于把整排
            // 图标搬到 Dock 上方 —— 2026-11-27 截图 IMG_6541「最后只显示半截」
            // 就是这里把负的 y 当成了整排基准。折行的根因已在度量层修掉
            // （单页分支的 listWidth），这里再加一道：宁可落在中线，也不落视口外。
            CGFloat listHeight = listView.bounds.size.height;
            if (isfinite(rowCenter) && listHeight > 20.0
                && (rowCenter < 1.0 || rowCenter > listHeight - 1.0)) {
                CGFloat middle = listHeight * 0.5;
                gusing_dockpager_log(@"[DockPager] 第一行 y=%.1f 跑到可视范围外（高 %.0f），改按中线 %.1f 落位",
                                     rowCenter, listHeight, middle);
                rowCenter = middle;
            }
            for (NSUInteger i = 0; i < count; i++) {
                id iconObject = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(icons, @selector(objectAtIndex:), i);
                if (!iconObject) continue;
                id raw = ((id (*)(id, SEL, id))objc_msgSend)(listView, byIcon, iconObject);
                if (![raw isKindOfClass:[UIView class]]) continue;
                UIView *view = (UIView *)raw;
                // 正在被拖动的图标不碰（不然拖到一半会被拽回格子里）
                if ([view respondsToSelector:NSSelectorFromString(@"isDragging")]) {
                    BOOL dragging = ((BOOL (*)(id, SEL))objc_msgSend)(view, NSSelectorFromString(@"isDragging"));
                    if (dragging) continue;
                }
                // 1.7.46：落在末尾的那个不再跳过。
                // 以前「刚放完的 0.6 秒内不碰末尾图标」，本意是别打断系统的落位动画，
                // 但那份动画的终点就是错的（系统按 430 宽把 6 列居中算的），
                // 让开等于让错位多存在半秒。现在第一帧就按格位摆正。
                // 1.7.38：新插进来的那些图标（可能在中间，不只末尾）在**松手之后**
                // 不动，交给系统的落位动画；拖拽途中（还只是一个占位）照摆，
                // 否则它就一直停在系统居中算出来的位置，和邻居叠在一起。
                if (!GP_dragSessionActive() && GP_insertedIcons && GP_insertedIcons.count > 0) {
                    NSValue *pointer = [NSValue valueWithPointer:(__bridge const void *)iconObject];
                    if ([GP_insertedIcons containsObject:pointer]) continue;
                }
                // 正在做落位/让位动画的图标不碰：那是系统在把它挪进新格子，
                // 这一刻写 center 就是把动画掐断（drop 后「错乱一下」的根源）。
                if (GP_viewIsDroppingIntoPlace(view)) continue;
                CGFloat x = grid ? ((CGFloat)i * pitch + left)
                                 : (left + (CGFloat)i * (icon + GP_appliedGap));
                // SBIconView 不是图像本身：保留系统的高度、纵坐标、bounds 和 transform。
                // 强写 icon×icon 会把容器截短，拖入/抖动动画期间尤其容易错位。
                CGPoint center = view.center;
                // 没有任何「停稳」的图标可参照时（整排都在动画里），不猜行高：
                // 只校正横向，纵坐标保持系统给的值，免得把整排搬到某个飞行中的 y 上。
                CGFloat rowY = isfinite(rowCenter) ? rowCenter : center.y;
                CGFloat targetX = x + icon * 0.5;
                if (fabs(center.x - targetX) > 1.5 || fabs(center.y - rowY) > 1.5) {
                    GP_setViewCenter(view, CGPointMake(targetX, rowY));
                }
            }
        }
    } @catch (__unused NSException *exception) {
    } @finally {
        GP_applyingFrames = NO;
        // 布局收尾时对一次裁剪框：offset 没变（早退）时也能装上/更新 mask。
        GP_syncContentMask(listView);
    }
}

// 主动向系统要一次 Dock 布局。
//
// provider 的 hook 只在「系统自己来问」的时候才会记录 provider/location，
// 并顺手造出我们的专用布局对象。注销后，Dock 视图是拿系统缓存的那份布局建起来的，
// 系统不会再问 provider —— 于是我们的几何永远进不去，第一轮重排只能按原生 4 列排
// （7 个图标折成两行），这就是「注销后 Dock 错位」的另一半原因。
// 这里主动调一次，把三元组和布局对象补齐，后面的重排才有一份正确的布局可用。
static void GP_primeLayoutProvider(UIView *listView) {
    if (GP_layoutProvider && GP_providerSelector && GP_providerLocation) return;
    id provider = nil;
    id manager = GP_iconManager();
    for (NSString *name in @[@"listLayoutProvider", @"iconListLayoutProvider", @"layoutProvider"]) {
        provider = GP_send(manager, name);
        if (provider) break;
    }
    if (!provider) return;
    Class providerClass = objc_getClass("SBHDefaultIconListLayoutProvider");
    if (providerClass && ![provider isKindOfClass:providerClass]) {
        // 不是我们装过钩子的那个类：不冒险调，留给系统下次自己问。
        return;
    }
    id location = listView ? GP_send(listView, @"iconLocation") : nil;
    if (!location) location = @"SBIconLocationDock";
    SEL selector = NSSelectorFromString(@"layoutForIconLocation:");
    if (![provider respondsToSelector:selector]) return;
    @try {
        GP_hookProviderLayout(provider, selector, location);
        gusing_dockpager_log(@"[DockPager] 主动向 provider 要了一次 Dock 布局（注销后首轮）");
    } @catch (__unused NSException *exception) {
    }
}

static void GP_forceRelayoutDepth(UIView *listView, CGFloat icon) {
    if (!listView || GP_relayoutInside) return;
    // 开文件夹的缩放期间推尺寸 = 把图标尺寸写进缩放后的坐标系，
    // 收起文件夹也不会自己回来（2026-11-27 IMG_6544：Dock 图标变大、整排比屏幕宽、
    // 两头被切）。这里再兜一道，任何调用方都绕不过去。
    if (GP_dockIsBusyTransition(listView)) {
        if (gusing_dockpager_folder_is_open()) GP_folderHeld = YES;
        GP_needRelayout = YES;
        return;
    }
    GP_relayoutInside = YES;
    @try {

    // 0. 注销/冷启动后系统不会再问 provider：主动补一次，
    //    否则下面 setLayout 拿到的是原生 4 列布局，重排等于白排。
    GP_primeLayoutProvider(listView);

    // 1. 把列表视图的 layout 钉成我们造的那个对象（只在这个对象换过时才设）。
    //    provider 只影响「之后新要布局的人」，列表视图自己缓存的那份才是它排图标时用的。
    if (GP_targetLayout && GP_lastSetLayout != GP_targetLayout) {
        SEL setLayout = NSSelectorFromString(@"setLayout:");
        if ([listView respondsToSelector:setLayout]) {
            @try {
                ((void (*)(id, SEL, id))objc_msgSend)(listView, setLayout, GP_targetLayout);
                GP_lastSetLayout = GP_targetLayout;
            } @catch (__unused NSException *exception) {
            }
        }
    }

    // 2. 尺寸推给已经存在的图标视图（这是「4 大 2 小」的正解）。
    NSUInteger total = 0;
    NSUInteger mismatch = GP_pushIconSize(listView, icon, &total);

    // 3. 让列表视图整排重排一次。
    for (NSString *name in @[@"setIconsNeedLayout", @"setNeedsLayout"]) {
        SEL selector = NSSelectorFromString(name);
        if (![listView respondsToSelector:selector]) continue;
        @try {
            ((void (*)(id, SEL))objc_msgSend)(listView, selector);
        } @catch (__unused NSException *exception) {
        }
    }
    SEL selector = NSSelectorFromString(@"layoutIconsNow");
    if ([listView respondsToSelector:selector]) {
        @try {
            ((void (*)(id, SEL))objc_msgSend)(listView, selector);
        } @catch (__unused NSException *exception) {
        }
    }

    // 4. 重排后视图可能被重建过，再推一次（便宜、幂等）。
    NSUInteger total2 = 0;
    NSUInteger mismatch2 = GP_pushIconSize(listView, GP_appliedIcon > 0.5 ? GP_appliedIcon : icon, &total2);
    if (total2 > total) total = total2;
    if (mismatch2 > 0) mismatch = mismatch2;

    // 5. 翻页 / 单页：窗口位置 + 图标落位（这是我们主动重排之后，摆一遍最稳）。
    GP_applyPagingFrames(listView, YES);

    // 6. 以前这里还有一段 removeAllIconViews 整排重建（1.6.2 加的）。
    //    真机录屏证明它每重排一次就把图标重新创建一遍，图标自带的出现动画连着播，
    //    看起来就是「乱闪」。图标尺寸现在由 SBDockIconListView 的尺寸钩子统一回答，
    //    不需要重建，整段删掉。

    GP_layoutDiag = [NSString stringWithFormat:@"%@ · %lu 列 · 图标 %.0f · 视图 %lu 个%@",
                     GP_layoutClassName ?: @"?",
                     (unsigned long)(GP_appliedCount > 0 ? GP_appliedCount : GP_nativeColumns),
                     icon, (unsigned long)total,
                     GP_frameConsistency(listView)];
    if (GP_pagesTotal > 1) {
        GP_layoutDiag = [GP_layoutDiag stringByAppendingFormat:@" · 偏移 %.0f（共 %lu 个）",
                         GP_offsetX, (unsigned long)total];
    }

    gusing_dockpager_log(@"[DockPager] 重排：%@（%@，图标视图 %lu 个，未跟随 %lu 个）",
                         GP_layoutDiag,
                         GP_cachedLayout ? @"专用布局对象" : @"原生布局",
                         (unsigned long)total, (unsigned long)mismatch);
    } @catch (__unused NSException *exception) {
        gusing_dockpager_log(@"[DockPager] 重排异常：%@", exception.reason);
    }
    GP_relayoutInside = NO;
}

#pragma mark - 左右滑动

// 1.7.1：真·滑动。
//
// 1.7.0 的手感是「松手跳一页」：拖动时只要系统调过一次 layoutSubviews，
// bounds.origin 就被归零，用户看到的就是「拖不动、松手才翻」。
// 现在三件事一起改：
//   · 手指拖动 = 逐帧写 bounds.origin.x，完全跟手（头尾有阻尼）；
//   · 松手 = 先按速度做 0.25 秒投影，决定落到哪一页，再用 CADisplayLink
//     每帧弹簧逼近，位移是连续的，不是跳；
//   · 系统每次布局结束都把偏移写回去（见 gusing_dockpager_native_dock_afterLayout），
//     系统再也改不动窗口位置。
@interface GPDockPanTarget : NSObject
+ (instancetype)shared;
- (void)handlePan:(UIPanGestureRecognizer *)pan;
- (void)stepScroll:(CADisplayLink *)link;
@end

static CGFloat GP_dragOrigin = 0;   // 按下那一刻窗口的偏移
static BOOL    GP_panBlocked   = NO;  // 这次拖动其实是「在拖图标」，不要翻页
// 1.7.55：按下时算一次边界，拖动过程中复用。
// 以前每帧都调 GP_maxOffset（读图标数组 + 算内容宽），30~40 个图标时
// 每帧多出好几次消息发送 —— 用户说的「跟手发顿」有一半在这里。
static CGFloat GP_panMax = 0;

// 正在拖图标（长按排序 / 拖出 Dock）时，手势和系统的拖拽是同时识别的
// （delegate 里 shouldRecognizeSimultaneously 返回 YES，否则压在图标上就滑不动）。
// 代价是必须自己判断：只要有一个图标是 dragging，这次滑动就交给系统，不翻页。
static BOOL GP_anyIconDragging(UIView *listView) {
    // 编辑态不等于正在拖拽。把 isEditing 当拖拽会导致抖动模式下永远滑不动。
    id icons = GP_send(listView, @"icons");
    SEL byIcon = NSSelectorFromString(@"iconViewForIcon:");
    if (!icons || ![listView respondsToSelector:byIcon]) return NO;
    NSUInteger n = ((NSUInteger (*)(id, SEL))objc_msgSend)(icons, @selector(count));
    if (n > 40) n = 40;
    SEL isDrag = NSSelectorFromString(@"isDragging");
    for (NSUInteger i = 0; i < n; i++) {
        id icon = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(icons, @selector(objectAtIndex:), i);
        if (!icon) continue;
        id view = ((id (*)(id, SEL, id))objc_msgSend)(listView, byIcon, icon);
        if (view && [view respondsToSelector:isDrag]
            && ((BOOL (*)(id, SEL))objc_msgSend)(view, isDrag)) {
            return YES;
        }
    }
    return NO;
}

// 开/关文件夹时，Dock 的祖先视图会做缩放转场（transform 动画）。
// 这期间：
//   · convertRect 到 window 得到的宽度是被 transform 缩过的，不能用来算 pitch；
//   · 图标自己的 center 也在按动画被改写，这时候写 center 就是跟系统抢方向盘。
// 两者都会表现为「开完文件夹，下面图标整体挪了、边缘也对不齐」。
//
// 桌面上是不是正开着文件夹。
//
// 1.7.29：判据换成 SBHIconManager。
//
// 1.7.27/1.7.28 问的是 SBIconController 的 openedFolderController /
// _openedFolderController —— 2026-12-07 真机 frida 实测：这台 iOS 上
// **两个选择子都不存在**（respondsToSelector 全为 NO），于是这个函数永远返回 NO：
// 「文件夹开着就冻结 Dock」这条保护从来没生效过。系统在文件夹缩放转场里改写
// 图标坐标时我们照旧按 i*pitch 往回写，值就留在缩放空间里；收起后整排少半格
// （首格 0 而不是 43），第一个图标被切掉一半。
//
// 正确来源是 SBIconController.sharedInstance.iconManager（SBHIconManager）：
//   · openedFolderController —— 开着时返回 SBFloatyFolderController，收起后 nil；
//   · hasAnimatingFolder    —— 转场还在跑。
// 仍要确认 view 真的铺在屏幕上（挡住缓存残影），否则会永久冻结。
static id GP_iconController(void) {
    static Class controllerClass;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        controllerClass = objc_getClass("SBIconController");
    });
    if (!controllerClass) return nil;
    SEL sharedSelector = NSSelectorFromString(@"sharedInstance");
    if (![controllerClass respondsToSelector:sharedSelector]) return nil;
    @try {
        return ((id (*)(id, SEL))objc_msgSend)((id)controllerClass, sharedSelector);
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

static id GP_iconManager(void) {
    return GP_send(GP_iconController(), @"iconManager");
}

// 文件夹控制器的 view 是否真的在屏幕上（挡掉「上次开过、已经缩回去」的残影）。
static BOOL GP_folderViewIsOnScreen(id folder) {
    id raw = GP_send(folder, @"view");
    if (![raw isKindOfClass:[UIView class]]) return NO;
    UIView *view = (UIView *)raw;
    if (!view.window) return NO;
    if (view.hidden || view.alpha < 0.01) return NO;
    // 真正的文件夹覆盖层几乎占满屏宽；缓存残影会低于 30%。
    CGFloat screen = UIScreen.mainScreen.bounds.size.width;
    if (screen > 100.0 && view.bounds.size.width < screen * 0.3) return NO;
    return YES;
}

// 文件夹的放大/收起转场还在跑吗（SBHIconManager 自己记着）。
static BOOL GP_folderIsAnimating(void) {
    id manager = GP_iconManager();
    SEL selector = NSSelectorFromString(@"hasAnimatingFolder");
    if (!manager || ![manager respondsToSelector:selector]) return NO;
    @try {
        return ((BOOL (*)(id, SEL))objc_msgSend)(manager, selector);
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

BOOL gusing_dockpager_folder_is_open(void) {
    // 1) 正路：SBHIconManager.openedFolderController（iOS 16 实测可用）
    id manager = GP_iconManager();
    if (manager) {
        id folder = GP_send(manager, @"openedFolderController");
        if (folder && GP_folderViewIsOnScreen(folder)) return YES;
    }
    // 2) 兜底：别的系统版本把这份状态挂在 SBIconController 上
    id controller = GP_iconController();
    for (NSString *name in @[@"openedFolderController", @"_openedFolderController"]) {
        id folder = GP_send(controller, name);
        if (folder && GP_folderViewIsOnScreen(folder)) return YES;
    }
    return NO;
}

static BOOL GP_hasAnimatingAncestor(UIView *view) {
    UIView *node = view;
    for (NSUInteger depth = 0; node && depth < 6; depth++, node = node.superview) {
        if (node.layer.animationKeys.count > 0) return YES;
    }
    return NO;
}

// 祖先链上有没有人带着**非单位变换**（被缩放/平移过）。
//
// 开文件夹时系统是给整个桌面容器上 transform，而不是上 CAAnimation：
// animationKeys 一个都读不到，但坐标已经被缩放了。这时候写 center，
// 值就留在缩放空间里 —— 收起文件夹后 Dock 整排比屏幕宽、两头被切。
// 这条判据和具体类名无关，任何版本的缩放转场都躲不掉。
static BOOL GP_ancestorIsTransformed(UIView *view) {
    UIView *node = view;
    for (NSUInteger depth = 0; node && depth < 7; depth++, node = node.superview) {
        CGAffineTransform t = node.transform;
        if (isfinite(t.a) && isfinite(t.d)
            && (fabs(t.a - 1.0) > 0.002 || fabs(t.d - 1.0) > 0.002
                || fabs(t.b) > 0.002 || fabs(t.c) > 0.002)) {
            return YES;
        }
    }
    return NO;
}

// 「现在不要碰 Dock」：转场中、或桌面上开着文件夹。
// 这两个状态都会让 Dock 的坐标/宽度不可信，写完就回不来。
static BOOL GP_dockIsBusyTransition(UIView *listView) {
    if (gusing_dockpager_folder_is_open()) return YES;
    // 文件夹的放大/收起动画：SBHIconManager 自己记着，比扫祖先链可靠。
    // 收起动画的最后几帧祖先 transform 已经回到单位值，扫链会漏掉。
    if (GP_folderIsAnimating()) return YES;

    if (GP_hasAnimatingAncestor(listView)) return YES;
    if (GP_ancestorIsTransformed(listView)) return YES;
    return NO;
}

#pragma mark - 1.7.29 几何对账（自愈）

// 1.7.28 真机抓包（2026-12-07，frida）：
//   收起文件夹后系统把 6 个图标写成 0/86/172/258/344/430（= i*pitch，少了半个格子），
//   正确值是 43/129/215/301/387/473。此后系统**不再重排**，插件也没有第二眼去看，
//   于是一直错到下一次系统重排 —— 用户看到的就是「第一个被切一半、最后一个顶到边」。
//   同一时刻对同一个列表调 layoutIconsNow，立刻回到 43/129/... ——
//   说明系统自己的布局是**对的**，错的是那一次写入，缺的是「事后对一次账」。
//
// 对账的不变量是 **首格中心 = pitch/2**（内容坐标）。
// 它对两套几何都成立（翻页每格 pitch；单页均分 pitch = 页宽/列数，首格同样在 pitch/2）。
// 判定还要求：实测间距 == pitch、首格落在格线上（或整排占满列数）——
// 这样「系统把不满一页的图标整排居中」这类正常摆法不会被误判。
static BOOL GP_rowGeometryIsOff(UIView *listView, CGFloat *firstOut, NSUInteger *countOut) {
    if (!listView || GP_pitch < 20.0) return NO;
    if (GP_reorderCompressed) return NO;
    id icons = GP_send(listView, @"icons");
    SEL byIcon = NSSelectorFromString(@"iconViewForIcon:");
    if (!icons || ![listView respondsToSelector:byIcon]) return NO;
    NSUInteger count = 0;
    @try {
        count = ((NSUInteger (*)(id, SEL))objc_msgSend)(icons, @selector(count));
    } @catch (__unused NSException *exception) {
        return NO;
    }
    if (count < 2) return NO;
    // 1.7.64：列表里还有残留占位时这一段不判 —— 那一格本来就该是空的，
    // 由 GP_rowHasSlotGap 专门认（否则「首格正好在格线上」会被当成缺半格，反复修）。
    {
        const uint8_t *phMask = NULL;
        NSUInteger phTotal = 0;
        if (GP_placeholderMask(listView, &phMask, &phTotal) && phMask && phTotal == count) {
            for (NSUInteger k = 0; k < count; k++) {
                if (phMask[k]) return NO;
            }
        }
    }
    SEL isDraggingSel = NSSelectorFromString(@"isDragging");
    CGFloat first = NAN, prev = NAN;
    BOOL uniform = YES;
    NSUInteger seen = 0;
    for (NSUInteger i = 0; i < count; i++) {
        id object = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(icons, @selector(objectAtIndex:), i);
        if (!object) continue;
        id raw = ((id (*)(id, SEL, id))objc_msgSend)(listView, byIcon, object);
        if (![raw isKindOfClass:[UIView class]]) continue;
        UIView *view = (UIView *)raw;
        // 正在被拖、正在做落位/让位动画的：这排本来就不在稳定态，不判。
        if ([view respondsToSelector:isDraggingSel]
            && ((BOOL (*)(id, SEL))objc_msgSend)(view, isDraggingSel)) return NO;
        if (GP_viewIsDroppingIntoPlace(view)) return NO;
        CGFloat x = view.center.x;
        if (!isfinite(x)) return NO;
        if (!isfinite(first)) first = x;
        if (isfinite(prev) && fabs((x - prev) - GP_pitch) > 1.5) uniform = NO;
        prev = x;
        seen++;
    }
    if (seen < 2 || !uniform) return NO;
    // 1.7.53：不满一页（列数固定 perPage、图标更少）时，系统居中摆，
    // 首格本来就不在 pitch/2 —— 那不是错，自愈不能去「纠正」它，
    // 否则就会把居中的一排硬推成左对齐（IMG_6967 的另一半成因）。
    if (GP_pagesTotal <= 1 && GP_appliedPaged && GP_appliedPerPage >= 3
        && seen < GP_appliedPerPage) return NO;
    if (firstOut) *firstOut = first;
    if (countOut) *countOut = seen;
    // 1.7.52：期望首格 = 内容居中偏移 + 半个格。以前只看 pitch/2，
    // 一旦补上偏移，这里会把「已经摆正」的排误判成偏了，然后自己跟自己打架。
    CGFloat rowInset = GP_rowInset(listView);
    if (fabs(first - (rowInset + GP_pitch * 0.5)) <= 2.0) return NO;   // 正常
    // 判「偏了」还要认得出是哪种偏法，否则会误伤「系统把不满一页的图标整排居中」：
    //   · 首格正好落在格线上（0、pitch、2*pitch…）= 少了半格的经典签名 → 必修；
    //   · 或者这一排把列数占满了（左侧贴边开始），那首格也只能在 pitch/2 → 必修。
    // 居中摆法（例如 2 个图标占 4 列，首格在 1.5 个 pitch）两种情况都不满足，直接放过。
    CGFloat nearestGrid = rowInset + GP_pitch * floor((first - rowInset) / GP_pitch + 0.5);
    BOOL onGrid = fabs(first - nearestGrid) < 2.0;
    BOOL rowFull = (GP_appliedCount > 0 && seen >= GP_appliedCount);

    // 1.7.33 / 1.7.37：多页（可平移）时「整排居中」本身就是错的，必须无条件算偏。
    //
    // 真机实测（frida 连续采样，2026-12-08）：7 个图标、pitch 86、列表宽 430，
    // 系统把这一排放成 -43 / 43 / 129 / … / 473 —— 正好是 (430 - 6*86)/2 = -43，
    // 也就是把「不满一行的图标按 bounds 宽整排居中」。第一个图标被顶到屏幕外，
    // 用户看到的就是「往前顶掉一个 app」。
    //
    // 而上面那两道判据都放过了它：首格 -43 不在格线上（onGrid=NO），
    // 7 < 10 列也不算占满（rowFull=NO）—— 于是既不修、也不打日志，状态永久冻结。
    // 翻页几何里首格只允许在 pitch/2；只要间距是 pitch 而首格不是，就是错的。
    if (GP_pagesTotal > 1) return YES;

    // 单页：只有「这一排把列数占满」时才允许判定缺半格。
    // 不满列数时系统按原生方式把整排居中，首格本来就会落在 pitch 的整数倍上
    // （4 个图标 / 5 列 → 首格 = pitch = 86）。那不是 bug，
    // 若当成 bug 去"修"，会把原生居中硬推成左对齐 —— 用户会觉得 Dock 变歪了。
    return (onGrid && rowFull);
}

// 1.7.64：整排里有没有「空档」——相邻图标间距是 pitch 的整数倍、且跳了 ≥1 格。
//
// 用户 IMG_7005 / IMG_7006：编辑模式下 Dock 只剩 4 个图标，却摆在 1、2、3、5 格，
// 第 4 格空着，最后一个被顶到最右边，「滑一下」才回去。
// 旧的 GP_rowGeometryIsOff 见到「间距不均匀」直接 return NO，所以这种状态
// 永远没人管。这里单独认它：间距 74、74、148 —— 148 = 2 × 74，就是空了一格。
static BOOL GP_rowHasSlotGap(UIView *listView, NSUInteger *gapSlotOut) {
    if (!listView || GP_pitch < 20.0) return NO;
    if (GP_reorderCompressed) return NO;
    if (GP_panActive || GP_dragSessionActive() || GP_inInsertWindow() || GP_justDropped()) return NO;
    id icons = GP_send(listView, @"icons");
    SEL byIcon = NSSelectorFromString(@"iconViewForIcon:");
    if (!icons || ![listView respondsToSelector:byIcon]) return NO;
    NSUInteger count = 0;
    @try {
        count = ((NSUInteger (*)(id, SEL))objc_msgSend)(icons, @selector(count));
    } @catch (__unused NSException *exception) {
        return NO;
    }
    if (count < 3 || count > 64) return NO;
    SEL isDraggingSel = NSSelectorFromString(@"isDragging");
    CGFloat prevX = NAN, firstY = NAN;
    NSUInteger slot = 0, seen = 0, gapSlot = NSNotFound;
    for (NSUInteger i = 0; i < count; i++) {
        id object = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(icons, @selector(objectAtIndex:), i);
        if (!object) continue;
        id raw = ((id (*)(id, SEL, id))objc_msgSend)(listView, byIcon, object);
        if (![raw isKindOfClass:[UIView class]]) continue;
        UIView *view = (UIView *)raw;
        if ([view respondsToSelector:isDraggingSel]
            && ((BOOL (*)(id, SEL))objc_msgSend)(view, isDraggingSel)) return NO;
        if (GP_viewIsDroppingIntoPlace(view)) return NO;
        CGFloat x = view.center.x;
        if (!isfinite(x)) return NO;
        if (!isfinite(firstY)) firstY = view.center.y;
        if (fabs(view.center.y - firstY) > GP_pitch * 0.5) return NO;   // 折行了，不是空档
        if (isfinite(prevX)) {
            CGFloat steps = (x - prevX) / GP_pitch;
            CGFloat rounded = round(steps);
            if (rounded < 1.0) return NO;
            if (fabs(steps - rounded) > 0.08) return NO;    // 不是整格倍数 → 不是空档
            if (rounded >= 2.0 && gapSlot == NSNotFound) gapSlot = slot;
            slot += (NSUInteger)rounded;
        }
        prevX = x;
        seen++;
    }
    if (seen < 3 || gapSlot == NSNotFound) return NO;
    if (gapSlotOut) *gapSlotOut = gapSlot;
    return YES;
}

// 把整排按「第 i 格中心」直接写死（保留系统给的 y / bounds / transform）。
static void GP_writeRowCenters(UIView *listView) {
    if (!listView || GP_pitch < 20.0) return;
    // 1.7.59：排序拖拽期间不重写整排（含占位图标时按下标摆会把格子挤错）。
    if (GP_reorderCompressed) return;
    // 1.7.82：Dock 内排序整段（拖动中 / 落位窗口前）都不按模型下标重写整排 ——
    // 同上，源视图没有被系统隐藏，按下标写会把它塞进邻居的格子里造成重叠。
    if (GP_dockReorderOngoing()) return;
    // 1.8.0：原生落位动画期间不重写整排。
    if (GP_justDropped()) return;
    id icons = GP_send(listView, @"icons");
    SEL byIcon = NSSelectorFromString(@"iconViewForIcon:");
    if (!icons || ![listView respondsToSelector:byIcon]) return;
    NSUInteger count = 0;
    @try {
        count = ((NSUInteger (*)(id, SEL))objc_msgSend)(icons, @selector(count));
    } @catch (__unused NSException *exception) {
        return;
    }
    // 1.7.53：不满一页时系统居中摆，不要按 i×pitch 重写 —— 见 GP_pinnedCenterX。
    if (GP_pagesTotal <= 1 && GP_appliedPaged && GP_appliedPerPage >= 3
        && count < GP_appliedPerPage) return;
    // 1.7.52：格位一律从「内容居中偏移」起算（列表整屏宽、内容只占底板宽）。
    CGFloat rowInset = GP_rowInset(listView);
    for (NSUInteger i = 0; i < count; i++) {
        id object = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(icons, @selector(objectAtIndex:), i);
        if (!object) continue;
        id raw = ((id (*)(id, SEL, id))objc_msgSend)(listView, byIcon, object);
        if (![raw isKindOfClass:[UIView class]]) continue;
        UIView *view = (UIView *)raw;
        CGPoint center = view.center;
        // 1.7.64：整排一律以钉格位为唯一答案 —— 那里会剔掉残留占位、按真实个数居中；
        // 这里再写一遍 i×pitch 会和它打架（剔了占位又被写回去）。
        CGFloat targetX = GP_pinnedCenterX(view);
        if (!isfinite(targetX)) targetX = rowInset + (CGFloat)i * GP_pitch + GP_pitch * 0.5;
        if (fabs(center.x - targetX) <= 0.5) continue;
        GP_setViewCenter(view, CGPointMake(targetX, center.y));
    }
}

// 1.7.32：稳定态下的「同帧对账」。
//
// 系统的坏值（首格落在格线上 = 整排少了半格）是在它自己的 layoutSubviews 里写进去的；
// 本函数就挂在同一次 layoutSubviews 之后、本帧绘制之前，所以在这里补齐，
// 用户看不到那一帧的错位 —— 交给 0.3 秒的定时器就会看到「跳一下才回来」。
//
// 只在**稳定态**用：文件夹开着、转场中、拖动中、翻页弹簧中一律不碰
// （那些状态下缓存 pitch 与系统当前几何未必一致，按公式写会把整排推走）。
static void GP_syncRowX(UIView *listView) {
    if (!listView || !GP_takeover) return;
    if (GP_panActive || GP_dragSessionActive() || GP_dockReorderOngoing() || GP_justDropped()) return;
    if (GP_inInsertWindow()) return;   // 1.7.38：刚落位，让系统把动画跑完
    if (GP_anyIconDragging(listView)) return;
    // 1.7.48：文件夹开着（连转场一起）也要对账，只挡真正在动的（拖拽/翻页/落位）。
    // 1.7.47 这里还挡 GP_folderIsAnimating()，可 folder 一开这面旗可能整段时间都是 YES，
    // 对账被一直挡住，错位只能等 0.3 秒巡检 —— 用户看到的就是「闪一下再回来」。
    if (!GP_rowGeometryIsOff(listView, NULL, NULL)) return;
    static NSUInteger syncHits = 0;
    if (syncHits < 3) {
        syncHits++;
        gusing_dockpager_log(@"[DockPager] 同帧对账：整排缺半格，就地补齐（第 %lu 次）",
                             (unsigned long)syncHits);
    }
    GP_writeRowCenters(listView);
}

#pragma mark - 写入拦截（1.7.36）

// 系统摆放 Dock 图标，最后一定会走 -[UIView setCenter:]。
//
// 真机实测（2026-12-08，frida 在 onEnter 改参数验证）：把这一处的 x 换成
// 「该图标应有的格中心」，系统无论走哪条布局路径（文件夹转场、动画布局、
// 拖放结束）都不会再把整排写成 -43 / 居中 —— 那一帧根本不存在，
// 也就不需要事后补、不会有「闪一下再恢复」。
//
// 只在稳定态改写：手势中、拖拽会话中、落位动画中一律放过。
// 那些时刻系统给的是临时位置（跟随手指 / 让位 / 落位），改了就是和动画抢。
static IMP GP_originalSetCenter = NULL;
static Class GP_dockListClass = Nil;
static NSUInteger GP_centerGuardFixes = 0;
static IMP GP_originalSetFrame  = NULL;
static NSUInteger GP_frameGuardFixes  = 0;

// 图标在 Dock 里的**顺序号**（模型顺序），不是 subviews 下标。
//
// 1.7.39 的关键修复。以前这里取的是 view 在 listView.subviews 里的位置，
// 而 subviews 的顺序由「视图创建先后 + 复用 + z-order」决定，和模型顺序并不一致：
//   · 拖一个 App 进 Dock，新图标视图是后来才创建的，subviews 里排在末尾；
//   · 但它在 Dock 里应该排在你放下的那个位置（可能在第 2 位）。
// 于是「第 i 个子视图 → 第 i 格」把整排按错误的顺序重排 —— 用户看到的就是
// 「放入 App 后排序乱了」。开一次文件夹，系统按模型顺序重排一遍就恢复；
// 再滑动一下 Dock，系统重新布局又经过 setCenter，于是又乱。
//
// 模型顺序从 listView.icons 取（系统就是按这个数组排格子的），
// 再用 iconViewForIcon: 反查视图，指针相等即为同一个。
static NSUInteger GP_iconOrderIndex(UIView *listView, UIView *view) {
    if (!listView || !view) return NSNotFound;
    id icons = GP_send(listView, @"icons");
    SEL byIcon = NSSelectorFromString(@"iconViewForIcon:");
    if (!icons || ![listView respondsToSelector:byIcon]) return NSNotFound;
    NSUInteger count = 0;
    @try {
        count = ((NSUInteger (*)(id, SEL))objc_msgSend)(icons, @selector(count));
    } @catch (__unused NSException *exception) {
        return NSNotFound;
    }
    if (count > 64) count = 64;   // Dock 最多 18 格，这里只是防御
    for (NSUInteger i = 0; i < count; i++) {
        id iconObject = nil;
        id raw = nil;
        @try {
            iconObject = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(icons, @selector(objectAtIndex:), i);
            if (!iconObject) continue;
            raw = ((id (*)(id, SEL, id))objc_msgSend)(listView, byIcon, iconObject);
        } @catch (__unused NSException *exception) {
            continue;
        }
        if (raw == view) return i;
    }
    return NSNotFound;
}

// 子视图下标只用于诊断「顺序对不对」，不再参与格位计算。
static NSUInteger GP_subviewIndex(UIView *listView, UIView *view) {
    if (!listView || !view) return NSNotFound;
    NSArray<UIView *> *subviews = listView.subviews;
    NSUInteger n = subviews.count;
    if (n > 64) n = 64;
    for (NSUInteger i = 0; i < n; i++) {
        if (subviews[i] == view) return i;
    }
    return NSNotFound;
}

#pragma mark - 格位现算（1.7.41）

// 真机现象（2026-12-08 22:4x）：把第 5/6 个 App 拖进 Dock，图标会先「弹」到第二行再回来。
//
// 根因不是坐标没补，而是**落点是用旧列数算出来的**：
//   · 我们的平移几何里，列数 = 图标数；插入一个跨页的图标时列数会从 perPage 变成
//     perPage+1（例：4 个/页 → 第 5 个，或 5 个/页 → 第 6 个）；
//   · 系统的这次 drop 拿的是**插入前**那份布局对象（还是旧列数），第 5/6 个图标按
//     旧列数算坐标 → 落在第二行；我们下一拍才换布局把它拉回来 —— 那一拍就是
//     「弹一下」。
// 事后写 center 只能改已经算错的位置，改不了「系统是拿旧列数算的」这件事。
//
// 青叶那版（com.qingye.dock）没有这个问题，因为它的位置是**现算**的：系统每次问
// 「第 i 个图标在哪」，它都按当下的几何直接回答，不经过任何列数缓存。
// 1.7.42：把 1.7.41 加的三处「格位现算」方法钩子全部撤掉。
//
// 那一版想学青叶在列表视图这一层现算格位，但 iOS 16.5 的系统类并不实现
// -centerForIconAtIndex: 这一族（日志里只会打「系统没有 -…，跳过」）；
// 青叶真正用的是 -originForIconAtCoordinate:numberOfIcons:（符号表里能看到），
// 它带一个 C 结构体参数，签名猜错就是 SpringBoard 崩 —— 这版不冒这个险。
// 折行改由写入拦截「只掐 y」解决（见 GP_setCenterGuard）。

static BOOL GP_isViewDragging(UIView *view);   // 定义在下方「拖拽会话」一节

// 1.7.46：现在是「多页条带」几何吗？
//
// 图标数超过一页时，系统拿到的是「列数 × pitch」宽的内容（例如 6×86=516），
// 而列表只有 430 宽。它不是左对齐，而是把整条**居中**进去 —— 于是：
//   第一个图标中心落在 0（左半被切）、最后一个落在 430（右半被切），
//   中间还和邻居叠着。此时系统算出来的落位动画终点也是这份居中坐标，
//   所以「先弹错、再拉回」永远差半格。
//
// 唯一正确的答案是 i×pitch + pitch/2。判断只图标数 + pitch，不看
// 拖拽/落位/动画状态 —— 那些状态恰好就是错位发生的时刻。
//
// 1.7.48：原来的 GP_stripPaged() 删掉了。它把「实时图标数 > 每页数」当门槛，
// 文件夹开合那几拍实时值会失真，拦截跟着整段失效。现在的门槛写在
// GP_pinnedCenterX 里：只看「开了翻页 + pitch 有效 + 账面上还是多格几何」。

static NSUInteger GP_stripPins = 0;   // 钉住过多少次（诊断用）

// 1.7.43：GP_iconViewClass / GP_liveCentersActive / GP_dockRowAnchorY 一并删除。
// 它们只服务于「事后搬 y」那套写法，现在已经没有任何调用者。

// ---------------------------------------------------------------------------
// 1.7.47：这个 Dock 图标该站在哪一格
//
// 1.7.46 及以前只拦 -[UIView setCenter:]。23:46 的日志证明系统还有第二条写入路径：
// 7 个图标时整排被写成 -43 / 43 / …（把 602pt 宽的内容居中进 430pt 的列表），
// 而「写入拦截」一条日志都没有 —— 说明那一笔根本没走 setCenter:。
// 于是只能靠 0.3 秒巡检事后补，补完系统下一次布局又居中一次：
// 用户看到的就是「闪一下、又回到老样子」，日志里 1.5 秒一轮的「整排偏了」。
//
// 系统改图标位置不止一个方法：setCenter: 是一路，setFrame: 是另一路
// （SBIconView 自己布局、重设尺寸都走 frame）。两条一起拦，
// 才谈得上「那一帧根本不存在」，也就不用事后补、不会再闪。
//
// 返回 NAN = 这一拍不管它。
// ---------------------------------------------------------------------------
// 1.7.64：列表里哪些条目是「占位图标」——0.15 秒缓存一份，别在 setFrame 里每次现扫。
//
// 拖完 / 拖出 Dock 之后，系统可能把一个没有图案的占位条目留在列表里。它占一格、
// 看不见，于是 4 个真实图标被摆成第 1、2、3、5 格，最后一个顶到最右边
// （用户 IMG_7005 / IMG_7006，滑一下才回去）。判格位时必须把它剔掉。
static BOOL GP_placeholderMask(UIView *listView, const uint8_t **maskOut, NSUInteger *countOut) {
    if (!listView) return NO;
    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
    static UIView *__unsafe_unretained cachedList = nil;
    static NSTimeInterval cachedAt = 0;
    static NSUInteger cachedCount = 0;
    static uint8_t cachedMask[64];
    if (cachedList == listView && cachedCount > 0 && now - cachedAt < 0.15) {
        if (maskOut) *maskOut = cachedMask;
        if (countOut) *countOut = cachedCount;
        return YES;
    }
    id icons = GP_send(listView, @"icons");
    if (!icons || ![icons respondsToSelector:@selector(count)]
        || ![icons respondsToSelector:@selector(objectAtIndex:)]) return NO;
    NSUInteger count = 0;
    @try {
        count = ((NSUInteger (*)(id, SEL))objc_msgSend)(icons, @selector(count));
    } @catch (__unused NSException *exception) {
        return NO;
    }
    if (count == 0 || count > 64) return NO;
    memset(cachedMask, 0, sizeof(cachedMask));
    for (NSUInteger i = 0; i < count; i++) {
        id icon = nil;
        @try {
            icon = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(icons, @selector(objectAtIndex:), i);
        } @catch (__unused NSException *exception) {
            return NO;
        }
        if (icon && GP_iconIsPlaceholder(icon)) cachedMask[i] = 1;
    }
    cachedList = listView;
    cachedAt = now;
    cachedCount = count;
    if (maskOut) *maskOut = cachedMask;
    if (countOut) *countOut = count;
    return YES;
}

// 1.7.64：把「残留占位」从格位里剔掉后的连续格序号。
// 返回 NSNotFound 表示没法算（这时上层照旧按下标摆）。
static NSUInteger GP_compactPinIndex(UIView *listView, NSUInteger rawIndex,
                                     NSUInteger *realOut, NSUInteger *totalOut) {
    const uint8_t *mask = NULL;
    NSUInteger count = 0;
    if (!GP_placeholderMask(listView, &mask, &count) || !mask) return NSNotFound;
    if (rawIndex >= count) return NSNotFound;
    NSUInteger real = 0;
    NSUInteger result = NSNotFound;
    for (NSUInteger i = 0; i < count; i++) {
        if (mask[i]) continue;              // 占位不吃格子
        if (i == rawIndex) result = real;
        real++;
    }
    if (realOut) *realOut = real;
    if (totalOut) *totalOut = count;
    return result;
}

// ---------------------------------------------------------------------------
// 1.7.68：手指现在在「列表内容坐标系」的哪个 x
//
// 被拖起来的那个图标视图中心就是手指（系统让它跟着手指跑）。拖拽期间这个视图
// 可能被系统挪进别的容器，所以一律做一次坐标换算，不能直接拿 center.x 当列表坐标。
// 1.7.71：问系统要手指位置（换算到列表自己的内容坐标系）。
//
// 先问拖拽会话（UIDragInteraction 那侧），再问落点会话（UIDropInteraction 的
// sessionDidUpdate: 那侧）—— 两个都是系统自己用来判格的坐标，不带半格偏差。
// 拿到就缓存一份：松手那一拍会话可能已经放了，落点还要用这份实测值。
static CGFloat GP_sessionFingerX(UIView *listView) {
    if (!listView) return NAN;
    id sessions[2] = { GP_dragSessionObject, GP_dropSessionObject };
    SEL loc = @selector(locationInView:);
    for (int i = 0; i < 2; i++) {
        id session = sessions[i];
        if (!session || ![session respondsToSelector:loc]) continue;
        @try {
            CGPoint point = ((CGPoint (*)(id, SEL, UIView *))objc_msgSend)(session, loc, listView);
            if (isfinite(point.x)) {
                GP_dragFingerSession = point.x;
                return point.x;
            }
        } @catch (__unused NSException *exception) {
        }
    }
    return NAN;
}

// 1.7.74：所有手指读数都从这里过一遍。见上面 GP_dragFingerAccepted 的说明。
//
// 只做两件事：
//   · 手已经离开屏幕（Frozen）→ 一律返回冻结值；
//   · 单帧跳变 > 2 格宽且间隔 < 120ms → 判脏、丢弃、继续用上一次实测。
// 不做「重复出现的脏值就采纳」那种兜底：会话回吐的旧坐标恰恰会稳定重复，
// 一旦给它开口子，松手落位就又回到 1.7.73 的老路。
static CGFloat GP_gateDragFinger(CGFloat candidate) {
    if (!isfinite(candidate)) return isfinite(GP_dragFingerAccepted) ? GP_dragFingerAccepted : NAN;
    if (GP_dragFingerFrozen && isfinite(GP_dragFingerAccepted)) return GP_dragFingerAccepted;
    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
    if (isfinite(GP_dragFingerAccepted) && GP_dragFingerAcceptedAt > 0) {
        CGFloat pitch = (GP_pitch > 20.0) ? GP_pitch : 74.0;
        CGFloat jump = fabs(candidate - GP_dragFingerAccepted);
        NSTimeInterval dt = now - GP_dragFingerAcceptedAt;
        if (jump > pitch * 2.0 && dt < 0.12) {
            static NSTimeInterval lastJumpDiag = 0;
            if (now - lastJumpDiag > 0.3) {
                lastJumpDiag = now;
                gusing_dockpager_log(@"[DockPager] 手指跳变已拦：%.1f → %.1f（%.0f ms）",
                                     GP_dragFingerAccepted, candidate, dt * 1000.0);
                gusing_dockpager_diag_event(@"手指跳变已拦：%.1f → %.1f（%.0f ms）",
                                             GP_dragFingerAccepted, candidate, dt * 1000.0);
            }
            return GP_dragFingerAccepted;
        }
    }
    GP_dragFingerAccepted = candidate;
    GP_dragFingerAcceptedAt = now;
    return candidate;
}

static CGFloat GP_dragFingerX(UIView *listView) {
    if (!listView) return NAN;
    // 1.7.70：先问系统真实手指位置。
    //
    // 被拎起来的图标中心 ≠ 手指：iOS 把它换成快照拖，原视图原地不动，
    // 拿它的 center 当手指等于「手指永远压在源格上」，want 恒等于源格 ——
    // 让位表算出来谁都不动，预览就正好压在第二个图标身上（IMG_7047 / IMG_7048）。
    //
    // 1.7.71：三条来源，按「离手指的远近」排优先级：
    //   ① 窗口发下来的触摸事件（就是手指本身，最准，见 GP_sendEventGuard）；
    //   ② 系统拖拽/落点会话的 locationInView:；
    //   ③ 上面两条都断了的场合才退回图标中心（并靠 GP_dragLiveX 兜底）。
    // 1.7.74：不管来自哪一条，最后都过 GP_gateDragFinger —— 松手之后会话会回吐旧坐标。
    if (GP_dragFingerFrozen && isfinite(GP_dragFingerAccepted)) return GP_dragFingerAccepted;
    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
    if (isfinite(GP_dragFingerTouch) && now - GP_dragFingerTouchAt < 0.4) {
        return GP_gateDragFinger(GP_dragFingerTouch);
    }
    CGFloat sessionX = GP_sessionFingerX(listView);
    if (isfinite(sessionX)) return GP_gateDragFinger(sessionX);
    // 会话已经放了（松手那一刻就是如此）：用最后一拍实测值，
    // 绝不退回图标中心 —— 那是「原地不动」的错值。
    if (isfinite(GP_dragFingerSession)) return GP_gateDragFinger(GP_dragFingerSession);
    CGFloat fallback = GP_dragLiveX;
    UIView *source = GP_dragSourceView;          // weak：图标被销毁也只是 nil
    if (GP_dragGapLastTickAt > 0 && isfinite(fallback)) return GP_gateDragFinger(fallback);
    CGPoint center;
    @try {
        center = source.center;
    } @catch (__unused NSException *exception) {
        return GP_gateDragFinger(isfinite(fallback) ? fallback : NAN);
    }
    if (!isfinite(center.x)) return GP_gateDragFinger(isfinite(fallback) ? fallback : NAN);
    UIView *superview = source.superview;
    if (!superview || superview == listView) return GP_gateDragFinger(center.x);
    if (superview.window && listView.window) {
        @try {
            CGPoint point = [superview convertPoint:center toView:listView];
            if (isfinite(point.x)) return GP_gateDragFinger(point.x);
        } @catch (__unused NSException *exception) {
        }
    }
    return GP_gateDragFinger(isfinite(fallback) ? fallback : NAN);
}

// 1.7.70：现在是不是「在 Dock 里挪 Dock 自己的图标」。
//
// 1.7.68/69 只认 UIDragInteraction 会话（GP_dragSession）。但 Dock 内换位在部分系统
// 版本上根本不走 dragInteraction（用的是列表自己的重排），会话一直是 NO，
// 于是整段让位代码一次都没跑过 —— 用户截图 IMG_7047「拖的时候还是压着第二个图标」。
// 现在两条路都认：
//   · 有会话：看它是不是从 Dock 图标上开始的（原有口径，不动）；
//   · 没会话：只要 Dock 列表里有图标 isDragging，就当排序（靠 ticker 存在来限流，
//     平时 GP_dragGapLink 为 nil，这个函数一次消息都不发）。
static BOOL GP_dockReorderOngoing(void) {
    UIView *list = GP_dockListView;
    if (!list || !GP_takeover || GP_panActive) return NO;
    if (GP_dragSession) return GP_dragDockInternal;
    if (!GP_dragGapLink) return NO;
    return GP_anyIconDragging(list);
}

// 把「现在被拎起来的那个」的中心换算到列表坐标系，写进 GP_dragLiveX。
// 顺带在没会话时把 GP_dragSourceView 认下来 —— 让位表要靠它剔掉手指下那个。
static void GP_updateDragFinger(UIView *listView) {
    if (!listView) return;
    id icons = GP_send(listView, @"icons");
    SEL byIcon = NSSelectorFromString(@"iconViewForIcon:");
    if (!icons || ![listView respondsToSelector:byIcon]) return;
    NSUInteger count = 0;
    @try {
        count = ((NSUInteger (*)(id, SEL))objc_msgSend)(icons, @selector(count));
    } @catch (__unused NSException *exception) {
        return;
    }
    if (count == 0 || count > 64) return;
    UIView *found = nil;
    for (NSUInteger i = 0; i < count; i++) {
        id icon = nil, raw = nil;
        @try {
            icon = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(icons, @selector(objectAtIndex:), i);
            if (!icon) continue;
            raw = ((id (*)(id, SEL, id))objc_msgSend)(listView, byIcon, icon);
        } @catch (__unused NSException *exception) {
            continue;
        }
        if (![raw isKindOfClass:[UIView class]]) continue;
        if (!GP_isViewDragging((UIView *)raw)) continue;
        found = (UIView *)raw;
        if (!GP_dragSourceView) GP_dragSourceView = found;
        if (found == GP_dragSourceView) break;
    }
    if (!found) return;
    CGPoint center;
    @try {
        center = found.center;
    } @catch (__unused NSException *exception) {
        return;
    }
    if (!isfinite(center.x)) return;
    UIView *superview = found.superview;
    if (superview && superview != listView && superview.window && listView.window) {
        @try {
            CGPoint point = [superview convertPoint:center toView:listView];
            if (isfinite(point.x)) {
                GP_dragLiveX = point.x;
                return;
            }
        } @catch (__unused NSException *exception) {
        }
    }
    GP_dragLiveX = center.x;
}

// 1.7.69：拖动开始那一拍，把「每一格的中心 x」实测下来。
//
// 为什么必须实测，而不是 rowInset + k × pitch 算出来：
//   · 图标数少于「每页个数」时（4 个 / 每页 5 个），系统把这一排**居中**摆，
//     第一格中心还要再往右挪 (perPage − N) × pitch ÷ 2；
//   · 分页容器 / 圆角底板的宽度换算各带一点误差，整排也会偏。
// 算出来的格位一偏，让出来的空档就不在手指底下 —— 拎起来的图标正好压在隔壁身上，
// 也就是用户说的「拖的时候重叠到第二个图标上」。实测格位没有这个问题。
// 只在拖拽刚开始、模型还没被系统插占位时调用一次。
static void GP_captureDragSlots(UIView *listView) {
    GP_dragSlotCount = 0;
    GP_dragSourceSlot = -1;
    if (!listView) return;
    id icons = GP_send(listView, @"icons");
    SEL byIcon = NSSelectorFromString(@"iconViewForIcon:");
    if (!icons || ![listView respondsToSelector:byIcon]) return;
    NSUInteger count = 0;
    @try {
        count = ((NSUInteger (*)(id, SEL))objc_msgSend)(icons, @selector(count));
    } @catch (__unused NSException *exception) {
        return;
    }
    if (count == 0 || count > 64) return;
    const uint8_t *mask = NULL;
    NSUInteger maskCount = 0;
    if (!GP_placeholderMask(listView, &mask, &maskCount) || maskCount != count) mask = NULL;
    UIView *source = GP_dragSourceView;
    // 1.7.76：格号 = **屏幕左右顺序**，不是模型下标。先收齐再按 x 排序，
    // 这样「源第几格」和「want」用的是同一套编号（报告里两者差一格的病根就在这）。
    UIView *tmpViews[64];
    CGFloat tmpX[64];
    NSUInteger tmpCount = 0;
    for (NSUInteger i = 0; i < count && tmpCount < 64; i++) {
        if (mask && mask[i]) continue;
        id icon = nil;
        id raw = nil;
        @try {
            icon = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(icons, @selector(objectAtIndex:), i);
            if (!icon) continue;
            raw = ((id (*)(id, SEL, id))objc_msgSend)(listView, byIcon, icon);
        } @catch (__unused NSException *exception) {
            continue;
        }
        if (![raw isKindOfClass:[UIView class]]) continue;
        CGPoint center = ((UIView *)raw).center;
        if (!isfinite(center.x)) continue;
        tmpViews[tmpCount] = (UIView *)raw;
        tmpX[tmpCount] = center.x;
        tmpCount++;
    }
    for (NSUInteger a = 1; a < tmpCount; a++) {          // 插入排序：最多 8~16 个
        UIView *kv = tmpViews[a];
        CGFloat kx = tmpX[a];
        NSInteger b = (NSInteger)a - 1;
        while (b >= 0 && tmpX[b] > kx) {
            tmpViews[b + 1] = tmpViews[b];
            tmpX[b + 1] = tmpX[b];
            b--;
        }
        tmpViews[b + 1] = kv;
        tmpX[b + 1] = kx;
    }
    for (NSUInteger k = 0; k < tmpCount; k++) {
        if (source && tmpViews[k] == source) GP_dragSourceSlot = (NSInteger)k;
        GP_dragSlotViews[k] = (__bridge void *)tmpViews[k];
        GP_dragSlotX[k] = tmpX[k];
    }
    GP_dragSlotCount = tmpCount;
    if (GP_dragSlotCount > 0) {
        gusing_dockpager_log(@"[DockPager] 拖动格位快照：%lu 格，首格 %.1f，格宽 %.1f，源第 %ld 格",
                             (unsigned long)GP_dragSlotCount, GP_dragSlotX[0],
                             GP_dragSlotCount > 1 ? GP_dragSlotX[1] - GP_dragSlotX[0] : 0.0,
                             (long)(GP_dragSourceSlot + 1));
        // 1.7.71：这行也进诊断面板。格位快照是所有让位计算的地基，
        // 一旦它没抓好（源格没认出来、格数跟图标数不一致），后面怎么算都是错的。
        gusing_dockpager_diag_event(@"格位快照：%lu 格 / 首格 %.1f / 格宽 %.1f / 源第 %ld 格",
                                     (unsigned long)GP_dragSlotCount, GP_dragSlotX[0],
                                     GP_dragSlotCount > 1 ? GP_dragSlotX[1] - GP_dragSlotX[0] : 0.0,
                                     (long)(GP_dragSourceSlot + 1));
    }
}

static void GP_clearDragGap(void) {
    GP_dragGapTickerStop();          // 1.7.70：让位驱动必须跟着一起停
    [GP_dropEdgeTimer invalidate];
    GP_dropEdgeTimer = nil;
    GP_dropSessionToken++;
    GP_dropSessionObject = nil;
    GP_dropSessionLive = NO;
    GP_dropSessionBeganAt = 0;
    GP_dropEdgeDirection = 0;
    GP_dropEdgeSince = 0;
    GP_dropLastFlipAt = 0;
    GP_dropPagedDuringDrag = NO;
    GP_dragSessionObject = nil;      // 1.7.71：强引用，这里必须显式放掉
    GP_dropSessionObject = nil;
    GP_dragFingerSession = NAN;
    GP_dragFingerTouch = NAN;
    GP_dragFingerTouchAt = 0;
    // 1.7.74：锁存量跟着这次拖拽一起作废（下次拖拽从干净状态开始）。
    // GP_dragDropWant / GP_dragCommitted **不清**：它们在松手落位之后还要被
    // GP_finishDragSession 读一次，真正的清零点在 note_drag_source（下一次拖拽开始）。
    GP_dragFingerAccepted = NAN;
    GP_dragFingerAcceptedAt = 0;
    GP_dragFingerFrozen = NO;
    GP_dragDockInternal = NO;
    GP_dragLiveX = NAN;
    GP_dragWantSlot = -1;
    GP_dragSourceReal = -1;
    GP_dragRealCount = 0;
    GP_dragOrderCount = 0;
    GP_dragSlotCount = 0;
    GP_dragSourceSlot = -1;
    GP_dragVisualIcons = nil;        // 1.7.76：屏幕顺序快照跟这次拖拽一起作废
    GP_dragVisualSource = -1;
    GP_dragAppliedWant = -2;
    GP_dragAppliedSource = -2;
    GP_dragAppliedCount = 0;
}

// 1.7.73：这一拍让位用多宽的格 —— 就是 GP_pitch。
//
// 1.7.69~1.7.72 会优先用「快照前两格之差」，而快照本身可能是脏的（见 GP_dragSortCenterX
// 上方说明），拿脏值当格宽等于把误差放大到整排。真机报告里 8 次拖拽的格宽恒为 74.0，
// 跟 GP_pitch 完全一致，没有用它替代的必要。
static CGFloat GP_dragSlotPitch(void) {
    return GP_pitch;
}

// 第 slot 格的中心 x：纯公式，不再读快照。
// 1.7.73：这里以前优先返回 GP_dragSlotX[slot]（实测）。真机报告证明实测会脏：
// 拖动开始那一拍照，系统正在挪图标，第 7 格量到 400（应为 511），
// 而 400 跟上一格的 363 只差 37 = 半格 —— 两个图标叠一半，就是用户说的重叠。
static CGFloat GP_dragSlotCenter(NSInteger slot, CGFloat gridStart, CGFloat pitch) {
    if (slot < 0) slot = 0;
    return gridStart + (CGFloat)slot * pitch + pitch * 0.5;
}

// 手指压在第几格：取离手指最近的那一格，带一点迟滞（差不到 6% 格宽就不换）。
// 以前用的是 floor((finger - start) / pitch)，start 一旦偏半格，判出来的格号就整体错一格。
static NSInteger GP_dragSlotForX(CGFloat finger, NSInteger count, CGFloat gridStart,
                                 CGFloat pitch, NSInteger previous) {
    if (count <= 0) return -1;
    NSInteger best = 0;
    CGFloat bestDistance = INFINITY;
    for (NSInteger slot = 0; slot < count; slot++) {
        CGFloat center = GP_dragSlotCenter(slot, gridStart, pitch);
        CGFloat distance = fabs(finger - center);
        if (distance < bestDistance) {
            bestDistance = distance;
            best = slot;
        }
    }
    if (previous >= 0 && previous < count && previous != best) {
        CGFloat previousCenter = GP_dragSlotCenter(previous, gridStart, pitch);
        CGFloat previousDistance = fabs(finger - previousCenter);
        // 还没明显越过中线：留在原来那一格，免得手指一抖空档来回跳。
        if (bestDistance > previousDistance - pitch * 0.06) return previous;
    }
    return best;
}

// 1.7.71：这个视图原本站第几格（指针反查「拖动开始那一刻」的快照）。
//
// 这一步是整个让位的地基。以前是按「让位表里的序号」当格号用，而让位表是
// **紧凑**的（被拖的那个不进表）—— 拖动一开始系统把源视图搬走，表就从 8 项变 7 项，
// 表序号和真实格号整体错开一位，最后两格被摆到同一个中心上，屏幕上就是
// 「两个图标精确重叠成一张」。现在一律用「原本第几格」，重启不重叠。
static NSInteger GP_origSlotForView(UIView *view) {
    if (!view) return -1;
    void *ptr = (__bridge void *)view;
    for (NSUInteger i = 0; i < GP_dragSlotCount; i++) {
        if (GP_dragSlotViews[i] == ptr) return (NSInteger)i;
    }
    return -1;
}

// 重算「让位表」：每个真实图标这一拍该站在哪一格。
//
// 全部在**槽位空间**里算（0..N-1 就是拖动开始那一刻每一格的实际位置）：
//   · 手指压在第 want 格，被拖的那个原本在第 src 格；
//   · src 左边、且槽号 ≥ want 的，整体右移一格；
//   · src 右边、且槽号 ≤ want 的，整体左移一格。
// 这样第 want 格必然空出来，而且每个图标的目标格唯一 —— 不会再出现两个图标同格。
// 被拖的那个自己跟手，不进表。
static void GP_refreshDragGap(UIView *listView, BOOL force) {
    if (!listView) return;
    static NSTimeInterval lastAt = 0;
    static void *lastList = NULL;
    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
    if (!force && lastList == (__bridge void *)listView && now - lastAt < 0.03) return;
    lastList = (__bridge void *)listView;
    lastAt = now;

    NSInteger previousWant = GP_dragWantSlot;
    GP_dragOrderCount = 0;
    GP_dragSourceReal = -1;
    GP_dragWantSlot = -1;
    GP_dragRealCount = 0;

    CGFloat pitch = GP_dragSlotPitch();
    if (!(pitch > 20.0)) return;
    // 1.7.73：不再要求快照至少 2 格 —— 坐标已经是纯公式，快照只用来认「谁原本在哪格」，
    // 少一格不该让整段（含落点用的源格）失效。
    id icons = GP_send(listView, @"icons");
    SEL byIcon = NSSelectorFromString(@"iconViewForIcon:");
    if (!icons || ![listView respondsToSelector:byIcon]) return;
    NSUInteger count = 0;
    @try {
        count = ((NSUInteger (*)(id, SEL))objc_msgSend)(icons, @selector(count));
    } @catch (__unused NSException *exception) {
        return;
    }
    if (count == 0 || count > 64) return;
    const uint8_t *mask = NULL;
    NSUInteger maskCount = 0;
    if (!GP_placeholderMask(listView, &mask, &maskCount) || maskCount != count) mask = NULL;
    UIView *source = GP_dragSourceView;
    for (NSUInteger i = 0; i < count; i++) {
        if (mask && mask[i]) continue;                 // 残留占位不占格
        id icon = nil, raw = nil;
        @try {
            icon = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(icons, @selector(objectAtIndex:), i);
            if (!icon) continue;
            raw = ((id (*)(id, SEL, id))objc_msgSend)(listView, byIcon, icon);
        } @catch (__unused NSException *exception) {
            continue;
        }
        if (![raw isKindOfClass:[UIView class]]) continue;
        UIView *view = (UIView *)raw;
        if (source && view == source) {                 // 手指底下那个：不钉
            GP_dragSourceReal = (NSInteger)i;
            continue;
        }
        NSInteger orig = GP_origSlotForView(view);
        if (orig < 0) continue;                         // 认不出原本在哪格：不碰
        GP_dragOrderViews[GP_dragOrderCount] = (__bridge void *)view;
        GP_dragOrderOrig[GP_dragOrderCount] = orig;
        GP_dragOrderCount++;
    }
    if (GP_dragOrderCount == 0) return;
    // 1.7.73：真实图标总数 = 表项 + 1（源永远占一格，认不出也占）。
    // 以前写成「源认出来才 +1」，而源被系统搬进拖拽容器后就认不出了 ——
    // 总数少 1 → want 的合法范围缩一格 → 最后一格永远判不到，松手落点跟着偏。
    // 1.7.75：改成直接数模型里有多少个真实图标。
    // 报告里 22:51:56.718 出现过「表 5 → 表 4」：拖动中途系统换掉了某个邻居视图，
    // 它在快照里认不出来就被跳过了，表项少 1 → 真实总数 5 → want 在第 5 格和第 4 格
    // 之间来回跳，空档跟着跳（用户看到的「错位」）。真实总数不该取决于表项能不能认全。
    {
        NSUInteger realIcons = 0;
        for (NSUInteger i = 0; i < count; i++) {
            if (mask && mask[i]) continue;
            id icon = nil;
            @try {
                icon = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(icons, @selector(objectAtIndex:), i);
            } @catch (__unused NSException *exception) {
                continue;
            }
            if (!icon || GP_iconIsPlaceholder(icon)) continue;
            realIcons++;
        }
        if (realIcons > 0 && realIcons <= 64) GP_dragRealCount = realIcons;
        else GP_dragRealCount = GP_dragOrderCount + 1;
    }

    // 源在第几格：快照记下的优先（系统把源视图搬进拖拽容器后此处已认不出人）。
    NSInteger srcSlot = GP_dragSourceSlot;
    if (srcSlot < 0 && source) srcSlot = GP_origSlotForView(source);
    if (srcSlot >= 0) GP_dragSourceReal = srcSlot;   // 统一用槽位空间，落点判断才一致

    CGFloat finger = GP_dragFingerX(listView);
    CGFloat start = GP_rowInset(listView);
    NSInteger want = -1;
    if (isfinite(finger)) {
        // 1.7.84：按格位中线判定（最近格 + 6% 迟滞），不再数「中心在手指左边的邻居」。
        // 旧法在源格与相邻格之间有一整格宽的盲区，1.7.83 报告里手指 266 还没越过
        // 邻居中心 289 就换不了格，7 次拖拽全部弹回原位（用户：「图标都挪不动了」）。
        want = GP_wantFromScreen(listView, finger, previousWant);
        if (want < 0) {
            want = GP_dragSlotForX(finger, (NSInteger)GP_dragRealCount, start, pitch, previousWant);
        }
    }
    GP_dragWantSlot = want;
    // 1.7.74：把「这一拍真真实实看到的空档」锁存下来 —— 松手就用它落位。
    // 屏幕上的空档开在哪一格，松手就落在哪一格（所见即所得）。
    // 以前是松手那一刻**重算**一次，而那一拍手指往往已经被回吐成旧坐标（见
    // GP_gateDragFinger 的说明），重算出来的 want 等于源格，于是「不用挪」、
    // 连一行落点都不记 —— 用户看到的就是「挪过去又弹回原位」。
    if (want >= 0 && isfinite(finger)) {
        GP_dragDropWant = want;
        GP_dragDropFinger = finger;
    }

    // 1.7.77：这条诊断改成和**真正生效的算法**同源（让位公式 target = r < want ? r : r + 1），
    // r 取快照里按 x 排序后的邻居排名（源自己跳过）。
    // 以前这里是另算一份（GP_dragOrderOrig + 按 GP_dragRealCount 钳制），
    // 会打出「目标 67,215,215」这种重复值 —— 屏幕上明明是好的，报告却像在重叠，
    // 白白把排查引到错地方（1.7.76 就是这样多绕了一轮）。
    static NSInteger lastDiagWant = -99;
    if (want != lastDiagWant && want >= 0 && srcSlot >= 0) {
        lastDiagWant = want;
        NSMutableString *line = [NSMutableString string];
        NSUInteger shown = 0;
        NSInteger total = (NSInteger)GP_dragSlotCount;
        for (NSInteger k = 0; k < total; k++) {
            if (k == srcSlot) continue;                 // 源自己跟手，不进目标表
            NSInteger r = (k < srcSlot) ? k : k - 1;
            NSInteger t = (r < want) ? r : r + 1;
            if (t < 0) t = 0;
            if (t > total - 1) t = total - 1;
            [line appendFormat:@"%@%.0f", (shown ? @"," : @""),
             GP_dragSlotCenter(t, start, pitch)];
            shown++;
        }
        gusing_dockpager_diag_event(@"摆位：want %ld / 源格 %ld / 目标 %@（%lu 个邻居）",
                                     (long)want, (long)srcSlot, line, (unsigned long)shown);
    }
}

// 当前模型里的真实图标顺序（剔除占位）。
static NSArray *GP_currentDockOrder(UIView *listView) {
    id icons = GP_send(listView, @"icons");
    SEL countSel = @selector(count), atSel = @selector(objectAtIndex:);
    if (!icons || ![icons respondsToSelector:countSel] || ![icons respondsToSelector:atSel]) return nil;
    NSUInteger n = 0;
    @try {
        n = ((NSUInteger (*)(id, SEL))objc_msgSend)(icons, countSel);
    } @catch (__unused NSException *exception) {
        return nil;
    }
    if (n == 0 || n > 64) return nil;
    NSMutableArray *order = [NSMutableArray arrayWithCapacity:n];
    for (NSUInteger i = 0; i < n; i++) {
        id icon = nil;
        @try {
            icon = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(icons, atSel, i);
        } @catch (__unused NSException *exception) {
            return nil;
        }
        if (!icon || GP_iconIsPlaceholder(icon)) continue;
        [order addObject:icon];
    }
    return order.count ? order : nil;
}

// ---- 1.7.77：按「模型顺序」把整排视图钉回格位 ------------------------------
//
// 1.7.76 的教训：把「屏幕顺序」当成落位的基准，会把**上一次的残留错位**当成真顺序。
// 报告 23:17:09.129 有一行 `✗ 巡检发现错位：第 3 个 x=141.0，应为 215.0`：
// 上一次重建后某个视图没归位；下一次拖动开始时按 center.x 拍快照，就把它当成
// 「源在第 2 格」，于是 want == 源格也被算成「要挪一格」，顺序被搅一次。
// 每拖一次搅一次，模型越搅越乱，用户看到的就是「第一次能挪，后面挪不动，要回桌面才恢复」。
//
// 所以拖动开始前先把视图按**模型下标**钉回格位：屏幕顺序从此恒等于模型顺序，
// 「第几格」只剩一个答案。落位之后再钉一次，残留错位活不到下一次拖动。
static void GP_alignViewsToModel(UIView *listView, BOOL animated) {
    if (!listView || !GP_takeover) return;
    if (!(GP_pitch > 20.0)) return;
    id icons = GP_send(listView, @"icons");
    SEL byIcon = NSSelectorFromString(@"iconViewForIcon:");
    if (!icons || ![listView respondsToSelector:byIcon]) return;
    NSUInteger count = 0;
    @try {
        count = ((NSUInteger (*)(id, SEL))objc_msgSend)(icons, @selector(count));
    } @catch (__unused NSException *exception) {
        return;
    }
    if (count == 0 || count > 64) return;
    // 有占位图标时一律不钉：占位本来就占一格，按「真实图标序号」钉会把整排挤到别人身上。
    const uint8_t *mask = NULL;
    NSUInteger maskCount = 0;
    if (GP_placeholderMask(listView, &mask, &maskCount)) {
        for (NSUInteger i = 0; i < maskCount; i++) {
            if (mask[i]) return;
        }
    }
    CGFloat start = GP_rowInset(listView);
    // 静态存储期：block 里不能捕获 C 数组（编译器直接报错），这段只在主线程跑。
    static UIView *moved[64];
    static CGFloat targetX[64];
    NSUInteger movedCount = 0;
    NSUInteger real = 0;
    for (NSUInteger i = 0; i < count; i++) {
        id icon = nil, raw = nil;
        @try {
            icon = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(icons, @selector(objectAtIndex:), i);
            if (!icon) continue;
            raw = ((id (*)(id, SEL, id))objc_msgSend)(listView, byIcon, icon);
        } @catch (__unused NSException *exception) {
            continue;
        }
        if (![raw isKindOfClass:[UIView class]]) continue;
        if (GP_iconIsPlaceholder(icon)) continue;
        UIView *view = (UIView *)raw;
        NSUInteger slot = real++;
        if (GP_isViewDragging(view)) continue;       // 被拖那个自己跟手，绝不抢
        CGFloat x = start + (CGFloat)slot * GP_pitch + GP_pitch * 0.5;
        if (!isfinite(x)) continue;
        CGFloat now = view.center.x;
        if (!isfinite(now) || fabs(now - x) <= 0.5) continue;
        if (movedCount >= 64) break;
        moved[movedCount] = view;
        targetX[movedCount] = x;
        movedCount++;
    }
    if (movedCount == 0) return;
    NSUInteger total = movedCount;
    void (^applyBlock)(void) = ^{
        for (NSUInteger k = 0; k < total; k++) {
            UIView *v = moved[k];
            if (!v) continue;
            CGPoint center = v.center;
            v.center = CGPointMake(targetX[k], center.y);
        }
    };
    if (animated) {
        [UIView animateWithDuration:0.20
                              delay:0
                            options:UIViewAnimationOptionCurveEaseOut
                                  | UIViewAnimationOptionBeginFromCurrentState
                                  | UIViewAnimationOptionAllowUserInteraction
                         animations:applyBlock
                         completion:nil];
    } else {
        applyBlock();
    }
    gusing_dockpager_diag_event(@"对齐模型：%lu 个视图按模型顺序归位%@",
                                 (unsigned long)movedCount, animated ? @"（0.2s 动画）" : @"");
}

// 1.8.0：落位收尾 —— 不再当场摆任何视图。
//
// 以前（1.7.80~1.7.84）松手这里立刻开 0.2 秒动画把整排滑到格位（甚至 0.18s/0.50s 滑两遍），
// 系统自己的落位动画也还在跑 —— 两份动画叠在一起就是用户说的「闪 / 卡一下」。
// 现在系统的布局度量和屏幕格完全一致，拖拽和落下都由它原生完成，我们只留一个
// 0.6 秒后的「静默校核」：那时落位窗口（GP_justDropped）已经过去，如果确实有图标
// 不在格上（差 > 0.5）就无动画补齐；正常情况 0 个视图要动、一行日志都不会多。
static void GP_settleDockAfterDrop(UIView *listView) {
    if (!listView) return;
    __weak UIView *weakList = listView;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.60 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (GP_dragSessionObject || GP_dragSessionActive()) return;
        UIView *list = weakList;
        if (!list) return;
        GP_alignViewsToModel(list, NO);
    });
}

// 1.7.80：落位静默窗口。整个窗口里写入拦截一个字节都不写 —— 谁在播动画谁说了算。
static BOOL GP_inDropSettle(void) {
    if (GP_dropSettleUntil <= 0) return NO;
    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
    if (now >= GP_dropSettleUntil) {
        GP_dropSettleUntil = 0;
        return NO;
    }
    return YES;
}

// ---- 1.7.84：want 按「格位中线」判定（最近格 + 6% 迟滞）--------------------
//
// 1.7.78~1.7.83 用的是「数屏幕上除源之外、center.x 比手指小的邻居有几个」。
// 它有一个整格宽的盲区：源在 215（第 3 格）时，右边的邻居站在 289，
// 手指得**拖过 289** 这个邻居中心才会被数进去；手指到 266（已经越过两格中线 252）
// 仍然数出 want=2。真机 1.7.83 报告（22:50:21）就是这么卡死的：
//   让位：手指 215.7 → 218.3 → 252.7 → 255.3 → 264.7，want 一直是 2
//   落点：第 3 格（屏幕空档就在这，系统已经放对）   ← 原地弹回
// 用户看到的「图标都挪不动了」。
//
// 现在改为：按我们屏幕上的格位（start = GP_rowInset，格心 = start + k×pitch + pitch/2）
// 取离手指最近的那一格，并带 6% 格宽迟滞（GP_dragSlotForX）。
// 越过相邻两格中线（如 252）空档就换过去 —— 手指拖到下一个图标身上之前就已经开始让位，
// 和系统原生拖拽的手感一致。生效网格就是屏幕上真实摆的 74 网格（设置里的每页个数），
// 不是系统那套 4 列，所以不存在「按 4 个判断」的问题。
// 只有在 pitch 还没算出来的极早时刻，才退回旧的「数左边邻居」兜底。
static NSInteger GP_wantFromScreen(UIView *listView, CGFloat finger, NSInteger previous) {
    if (!isfinite(finger)) return -1;
    NSArray *frozen = GP_dragVisualIcons;
    if (!frozen || frozen.count == 0) return -1;
    NSInteger total = (NSInteger)frozen.count;
    if (total < 1) return -1;
    if (listView && GP_pitch > 20.0) {
        CGFloat start = GP_rowInset(listView);
        NSInteger slot = GP_dragSlotForX(finger, total, start, GP_pitch, previous);
        if (slot >= 0) {
            if (slot < 0) slot = 0;
            if (slot > total - 1) slot = total - 1;
            return slot;
        }
    }
    UIView *source = GP_dragSourceView;
    NSInteger left = 0;
    for (UIView *v in frozen) {
        if (!v) continue;
        if (source && v == source) continue;         // 源自己跟手/被隐藏，位置不可信
        CGFloat x = v.center.x;
        if (!isfinite(x)) continue;
        if (x < finger) left++;
    }
    if (left < 0) left = 0;
    if (left > total - 1) left = total - 1;
    return left;
}

// 拖动开始那一刻「屏幕上从左到右」的顺序（含被拖的那个）。
//
// 这是整段拖拽里唯一的格号来源，必须在系统插占位/改模型之前拍（跟 GP_captureDragSlots
// 同一拍）。存的是视图本身（强引用）：系统中途把源搬进拖拽容器、甚至换掉某个邻居的
// 视图，这份序列也不会跟着散 —— 而按模型数组重新读就一定散。
static void GP_captureVisualOrder(UIView *listView) {
    GP_dragVisualIcons = nil;
    GP_dragVisualSource = -1;
    if (!listView) return;
    id icons = GP_send(listView, @"icons");
    SEL byIcon = NSSelectorFromString(@"iconViewForIcon:");
    if (!icons || ![listView respondsToSelector:byIcon]) return;
    NSUInteger count = 0;
    @try {
        count = ((NSUInteger (*)(id, SEL))objc_msgSend)(icons, @selector(count));
    } @catch (__unused NSException *exception) {
        return;
    }
    if (count == 0 || count > 64) return;
    NSMutableArray *views = [NSMutableArray arrayWithCapacity:count];
    for (NSUInteger i = 0; i < count; i++) {
        id icon = nil, raw = nil;
        @try {
            icon = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(icons, @selector(objectAtIndex:), i);
            if (!icon) continue;
            raw = ((id (*)(id, SEL, id))objc_msgSend)(listView, byIcon, icon);
        } @catch (__unused NSException *exception) {
            continue;
        }
        if (![raw isKindOfClass:[UIView class]]) continue;
        if (GP_iconIsPlaceholder(icon)) continue;
        CGFloat x = ((UIView *)raw).center.x;
        if (!isfinite(x)) continue;
        [views addObject:raw];
    }
    if (views.count == 0) return;
    [views sortUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
        CGFloat ax = a.center.x, bx = b.center.x;
        if (ax < bx) return NSOrderedAscending;
        if (ax > bx) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    GP_dragVisualIcons = [views copy];
    UIView *source = GP_dragSourceView;
    if (source) {
        NSUInteger at = [views indexOfObjectIdenticalTo:source];
        if (at != NSNotFound) GP_dragVisualSource = (NSInteger)at;
    }
    // 源认不出来（系统已经把它搬走）时，用「快照里量到的源格」对齐 —— 两者现在是同一套格号。
    if (GP_dragVisualSource < 0 && GP_dragSourceSlot >= 0
        && GP_dragSourceSlot < (NSInteger)views.count) {
        GP_dragVisualSource = GP_dragSourceSlot;
    }
    NSMutableArray *names = [NSMutableArray arrayWithCapacity:views.count];
    for (UIView *v in views) {
        id icon = GP_send(v, @"icon");
        [names addObject:icon ? GP_iconToken(icon) : @"?"];
    }
    gusing_dockpager_log(@"[DockPager] 屏幕顺序：%lu 个 / 源第 %ld 格 / %@",
                         (unsigned long)views.count, (long)(GP_dragVisualSource + 1),
                         [names componentsJoinedByString:@","]);
    gusing_dockpager_diag_event(@"屏幕顺序：%lu 个 / 源第 %ld 格",
                                 (unsigned long)views.count, (long)(GP_dragVisualSource + 1));
    if (GP_dragVisualSource < 0) {
        // 源认不出来 = 这一版算不出格号（会让位全程 NAN、屏幕不动），必须在报告里看得见。
        gusing_dockpager_diag_event(@"屏幕顺序：源没认出来（这一拖不让位，交给系统）");
    }
}

// 拖动开始那一刻拍一份（GP_captureVisualOrder 之后调）。
//
// 1.7.76 曾改成「从屏幕顺序取」，那是错的：屏幕上带着上一次的残留错位，
// 拍下来当基准 ⇒ 每拖一次就把顺序搅一次（报告 23:17:09 那行巡检错位就是源头）。
// 1.7.77：落位基准只能读**模型顺序**（系统最终按它渲染）；
// 屏幕顺序只用来算「每个邻居该摆到哪一格」，两者靠 GP_alignViewsToModel 对齐成同一套。
static void GP_captureDragOrder(UIView *listView) {
    NSArray *order = GP_currentDockOrder(listView);
    GP_dragOrder0 = order.count ? [order copy] : nil;
}

static BOOL GP_ordersEqual(NSArray *a, NSArray *b) {
    if (!a || !b) return NO;
    if (a.count != b.count) return NO;
    for (NSUInteger i = 0; i < a.count; i++) {
        if (a[i] != b[i]) return NO;
    }
    return YES;
}

// 顺序的可读文本（诊断用，最多 14 个）。
static NSString *GP_orderText(NSArray *order) {
    if (!order) return @"—";
    NSUInteger n = MIN(order.count, (NSUInteger)14);
    NSMutableArray *parts = [NSMutableArray arrayWithCapacity:n];
    for (NSUInteger i = 0; i < n; i++) [parts addObject:GP_iconToken(order[i])];
    return [parts componentsJoinedByString:@","];
}

// ---- 1.7.74：松手落位的唯一入口 -------------------------------------------
//
// 1.7.73 有两条路能落位：
//   · 有 dragInteraction 会话 → GP_finishDragSession（轮询 isDragging 变 NO 之后才跑）；
//   · 没会话                  → ticker 的 !active 分支（只认 !GP_dragSession）。
//
// 1.7.75~1.7.78 这里一律按「拖动开始的顺序 GP_dragOrder0 + 我们的 want」把模型重建一遍，
// 想法是「系统的判定不参与决策」。真机跑下来证明这条思路是错的，原因很具体：
//
//   拖动期间整段放手之后（1.7.78 起），屏幕上那道空档是**系统**画的；它对模型的改动
//   也已经在拖动过程中逐帧做完了。而我们的 want 当时是**网格公式**算的（用原生 4 列
//   那套窄格），比系统的窄格恰好迟一档，于是经常算成 want == 源格 ⇒ 重建 =
//   拿开始顺序把系统做对的那一下**原样撤销**。
//
//   真机 1.7.78 报告（23:46:19 ~ 23:47:49）满屏都是证据：
//     `排序重建：第 4 格（源第 4 格，手指 x 280.3）改 1 步`   ← want == 源格，却改了顺序
//     `排序重建：第 3 格（源第 3 格，手指 x 238.3）改 1 步`
//     `排序重建：第 2 格（源第 2 格，手指 x 182.0）改 1 步`
//   手指明明拖过去了，屏幕上立刻跳回来 —— 用户说的「只有第一次能挪，后面挪不动」。
//
// 1.7.79/80 于是完全反过来，采纳系统顺序。但真机 1.7.80 报告又暴露了另一半问题：
// 系统插位用的是**它自己的原生 4 列**，而不是屏幕上那 5 格 —— 用户 00:16 说的
// 「放入第五个图标后，挪动图标还是从四个的时候判断位置」。所以 1.7.81 取中间：
// want 用「屏幕上数手指左边有几个图标」（1.7.78 的好东西），落位一律按 want，
// 不再让系统的 4 列口径决定顺序。
static void GP_commitDockReorder(UIView *listView, UIView *source, NSInteger want,
                                 NSInteger srcSlot, CGFloat finger) {
    if (!listView) return;
    if (GP_dragCommitted) return;
    if (!source) {
        gusing_dockpager_diag_event(@"落位跳过：源视图已释放（want 第 %ld 格）", (long)(want + 1));
        return;
    }
    GP_dragCommitted = YES;

    // ---- 1.7.81：判据回到「设置里的每页个数」这套屏幕格 ------------------
    //
    // 用户 00:16 的原话：「逻辑依然是默认四个图标，放入第五个图标后，要是挪动图标，
    // 要从四个的时候判断位置然后改 —— 不要这样子，设置里面设置几个就几个开始判断。」
    //
    // 报告坐实了这一点：系统在拖动中把被拖的图标挪到 104 / 178 / 252 / 326 这些 x 上，
    // 那是「4 个图标居中」的格（(370−4×74)/2 = 37，首格 67+37 = 104），
    // 也就是系统的插法用的是它自己的原生 4 列，而不是屏幕上摆的 5 格 × 74 格宽。
    // 1.7.79/80 「采纳系统顺序」等于用 4 那个口径定顺序 —— 正是用户要去掉的。
    //
    // 屏幕上的空档只由「手指左边有几个图标」决定，这个数就是屏幕上真正摆着的那些，
    // 与系统内部用几列算无关（GP_wantFromScreen）。所以：
    //   · want < 0（快照没拍到，例如从桌面拖进来）→ 才退回采纳系统；
    //   · want 有效 → 目标就是 want。系统已经放对就不动，放错了按 want 搬一次；
    //   · 0.15 秒后再对一次账 —— 系统的落位提交可能晚半拍，会把我们搬的又插走。
    NSArray *start = GP_dragOrder0;                       // 拖动开始那一刻的模型顺序
    NSArray *now = GP_currentDockOrder(listView);
    id sourceIcon = GP_send(source, @"icon");

    if (want < 0) {
        if (start && now && start.count == now.count && !GP_ordersEqual(start, now)) {
            gusing_dockpager_diag_event(@"落点：没拿到 want，采纳系统顺序（%@ → %@；手指 x %.1f）",
                                         GP_orderText(start), GP_orderText(now), finger);
        } else {
            gusing_dockpager_diag_event(@"落位跳过：want %ld / 源格 %ld（这一拍没拿到落点）",
                                         (long)want, (long)srcSlot);
        }
        GP_cachedCountAt = 0;
        // 1.8.0：原生拖拽自己已经落好，没拿到 want 也不去动视图。
        return;
    }

    NSInteger target = want;
    NSInteger where = -1;                                  // 系统把它放在第几格（-1 = 认不出）
    if (sourceIcon && now) {
        for (NSUInteger i = 0; i < now.count; i++) {
            if (now[i] == sourceIcon) { where = (NSInteger)i; break; }
        }
    }
    // 1.8.1：拖拽结束后完全信任 SpringBoard 的原生落位结果。
    //
    // 1.8.0 虽然已经把拖动中的 center 写入拦截关掉了，但这里还会拿自算的
    // want（按 DockPager 网格）去二次 moveIcon:toIndex:。系统原生用的是自己的
    // 真实命中区域，两个口径只要差半格，就会出现「画面已经落好，模型又被搬走」；
    // 下一轮 layout 再把图标拉回来，看起来就是错位、回弹、不丝滑。
    // 原生引擎负责：命中、让位、模型顺序、落位动画。插件只做静默校核，绝不再改模型。
    if (where != target) {
        gusing_dockpager_log(@"[DockPager] 原生落点第 %ld 格，插件网格估算第 %ld 格；不二次搬动",
                             (long)(where + 1), (long)(target + 1));
        gusing_dockpager_diag_event(@"原生落点优先：系统第 %ld 格 / 估算第 %ld 格，不改模型",
                                     (long)(where + 1), (long)(target + 1));
    } else {
        gusing_dockpager_diag_event(@"落点：第 %ld 格（原生落位）",
                                     (long)(target + 1));
    }
    GP_cachedCountAt = 0;
    GP_settleDockAfterDrop(listView);
    return;

    // 下面保留旧的模型修正代码，仅作历史参考；当前版本不可达。
    // 1.8.0 之前这里会把系统原生落位再搬一次，正是错位回弹的来源。
    if (where == target) {
        gusing_dockpager_diag_event(@"落点：第 %ld 格（系统原生拖拽已放对；手指 x %.1f）",
                                     (long)(target + 1), finger);
        GP_cachedCountAt = 0;
        GP_settleDockAfterDrop(listView);
        return;
    }

    // 1.7.82：这里不再有「want 还停在源格 → 采纳系统」那一支。
    // 真机 1.7.81 报告（21:50:35 ~ 21:50:59）它连着四次把图标扔到别的格：
    //   源第 2 格、手指 150~167（没越过任何邻居，want 1）→ 系统把它放在第 4 格 → 采纳 → 跳右两格
    //   源第 5 格、手指 347      → 系统把它放在第 3 格 → 采纳 → 跳左两格
    // 系统那个「放在第 N 格」就是它 4 列口径的产物，采纳它 = 又回到按四个判断。
    // 现在的规则只剩一句：**目标恒等于 want**（手指左边有几个图标就落第几格），
    // 系统已经在那就不动，不在就搬过去 —— 包括 want == 源格（搬回原位）。
    gusing_dockpager_diag_event(@"落点：第 %ld 格（源第 %ld 格 / 系统放在第 %ld 格；按屏幕空档改模型；手指 x %.1f）",
                                 (long)(target + 1), (long)(srcSlot + 1), (long)(where + 1), finger);
    gusing_dockpager_log(@"[DockPager] 落位：按设置口径第 %ld 格（源第 %ld 格，系统第 %ld 格，手指 %.1f）",
                         (long)(target + 1), (long)(srcSlot + 1), (long)(where + 1), finger);
    // 1.8.0：只改模型顺序（一步 moveIcon），视图动画交给系统按同一套 74 格布局自己补；
    // 不再由我们另开一份 0.2s 归位动画去覆盖系统的落位动画。
    GP_moveDockIconToSlot(listView, source, (NSUInteger)target);
    GP_cachedCountAt = 0;
    GP_settleDockAfterDrop(listView);

    // 系统的落位提交有时比我们晚半拍：0.3 秒后只核对模型顺序，还不在 want 就再改一次模型；
    // 视图仍不碰（GP_justDropped 窗口内写入拦截整段放行，系统自己会摆）。
    __weak UIView *weakList = listView;
    __weak UIView *weakSource = source;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.30 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UIView *list = weakList;
        UIView *src = weakSource;
        if (!list || !src) return;
        if (GP_dragSessionObject || GP_dragSessionActive()) return;
        id iconNow = GP_send(src, @"icon");
        NSArray *orderNow = GP_currentDockOrder(list);
        if (!iconNow || !orderNow) return;
        NSInteger at = -1;
        for (NSUInteger i = 0; i < orderNow.count; i++) {
            if (orderNow[i] == iconNow) { at = (NSInteger)i; break; }
        }
        if (at == target) return;
        gusing_dockpager_diag_event(@"落点二次校正：第 %ld 格 → 第 %ld 格（系统晚半拍又插了一刀）",
                                     (long)(at + 1), (long)(target + 1));
        GP_moveDockIconToSlot(list, src, (NSUInteger)target);
        GP_cachedCountAt = 0;
    });
}

// ---- 1.7.70：让位的独立驱动 ----------------------------------------------
//
// 见文件上方的 1.7.70 说明：让位表原来只在「别人写 center」时顺带刷新，
// 而系统在 Dock 内排序时可能整段不写邻居的 center。这个 60fps 的 ticker
// 每帧自己算一遍、自己摆一遍，松手立刻销毁（不会常驻，不违反「无全树扫描」）。
@interface GPDragGapTicker : NSObject
+ (instancetype)shared;
- (void)tick:(CADisplayLink *)link;
@end

static GPDragGapTicker *GP_dragGapTickerShared = nil;

@implementation GPDragGapTicker

+ (instancetype)shared {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        GP_dragGapTickerShared = [[GPDragGapTicker alloc] init];
    });
    return GP_dragGapTickerShared;
}

- (void)tick:(CADisplayLink *)link {
    UIView *list = GP_dockListView;
    BOOL active = (list && GP_takeover && GP_dockReorderOngoing());
    if (!active) {
        // 1.7.74：松手这一帧统一落位，不再分「有没有 dragInteraction 会话」。
        // 用**锁存**的 GP_dragDropWant（最后一拍真实看到的空档），不在这里重算。
        NSTimeInterval stopAt = [[NSProcessInfo processInfo] systemUptime];
        BOOL recent = (GP_dragGapLastTickAt > 0 && stopAt - GP_dragGapLastTickAt < 0.6);
        if (recent && list) {
            GP_commitDockReorder(list, GP_dragSourceView, GP_dragDropWant,
                                 GP_dragSourceReal, GP_dragDropFinger);
        }
        GP_clearDragGap();
        return;
    }
    GP_dragGapTicks++;
    GP_dragGapLastTickAt = [[NSProcessInfo processInfo] systemUptime];
    GP_updateDragFinger(list);
    // 手指位置每帧缓存一份：松手那一刻会话对象可能已经没了，
    // 落点还要用最后一拍的实测值（见 GP_dragFingerX）。
    {
        CGFloat fingerNow = GP_dragFingerX(list);
        if (isfinite(fingerNow)) GP_dragLiveX = fingerNow;
    }
    // 1.8.0：**只观察，不摆位**。
    // 屏幕上邻居的让位动画完全交给系统原生的 SBIconListView 拖拽引擎
    // （布局度量已经和屏幕的 67/141/215… 完全一致，见 GP_metricsForDock）。
    // 以前这里每帧 GP_applyDragGapCenters 自己写一遍邻居 center，同时写入拦截
    // 又在同一拍改写系统的写入 —— 两套引擎抢同一批 view，才有「闪 / 卡 / 源x 乱跳」。
    // 现在 ticker 只负责：量手指 → 算 want 记下来，供松手时核对系统原生落点。
    GP_refreshDragGap(list, NO);

    // 每 0.1 秒落一行日志：真机排查时能直接看出「谁在第几格、手指在哪、
    // 让位表算出的是什么」。只在拖动期间存在，一行不多写。
    NSTimeInterval now = GP_dragGapLastTickAt;
    // 1.7.71：诊断面板里也要能看见（日志只有连电脑才读得到）。
    // 面板「复制诊断」是用户唯一方便的回传方式，所以拖动期间每 0.25 秒记一行，
    // 手指位置有没有真的拿到、want 跟源格是否相等，一眼就能判。
    static NSInteger lastWant = -99;
    static CGFloat lastFinger = NAN;
    BOOL changedNow = (GP_dragWantSlot != lastWant)
        || !isfinite(lastFinger) || fabs(GP_dragFingerX(list) - lastFinger) > 2.0;
    if (changedNow || now - GP_dragGapLastDiag > 0.5) {
        GP_dragGapLastDiag = now;
        lastWant = GP_dragWantSlot;
        lastFinger = GP_dragFingerX(list);
        // 1.7.76：多打三样东西，下一份报告就能直接定位「为什么卡住」：
        //   · 屏 N 源第 k —— 冻结的屏幕顺序，(N=0 说明快照没拍到)
        //   · 源x/藏/alpha —— 被拖的那个视图自己现在在哪、有没有被系统藏起来
        //     （它若一直停在原位，说明跟手的是快照，用户看到的「卡住」就是它）
        UIView *srcView = GP_dragSourceView;
        CGFloat srcX = srcView ? srcView.center.x : NAN;
        NSString *srcState = srcView
            ? [NSString stringWithFormat:@"%@/%.1f", srcView.hidden ? @"藏" : @"显", srcView.alpha]
            : @"无";
        gusing_dockpager_diag_event(@"让位：手指 %.1f / want %ld / 源 %ld / 屏 %lu 源第 %ld / 表 %lu / 源x %.0f %@ / 会话 %d%d",
                                     GP_dragFingerX(list), (long)GP_dragWantSlot,
                                     (long)GP_dragSourceReal,
                                     (unsigned long)GP_dragVisualIcons.count,
                                     (long)GP_dragVisualSource,
                                     (unsigned long)GP_dragOrderCount,
                                     srcX, srcState,
                                     GP_dragSessionObject ? 1 : 0,
                                     GP_dropSessionObject ? 1 : 0);
    }
    if (now - GP_dragGapLastLog < 0.1) return;
    GP_dragGapLastLog = now;
    gusing_dockpager_log(@"[DockPager] 让位：源 %ld / want %ld / 真实 %lu 个 / 手指 %.1f / "
                         @"快照 %lu 格 / 格宽 %.1f / 会话 %d",
                         (long)GP_dragSourceReal, (long)GP_dragWantSlot,
                         (unsigned long)GP_dragRealCount,
                         GP_dragFingerX(list),
                         (unsigned long)GP_dragSlotCount, GP_dragSlotPitch(),
                         GP_dragSession ? 1 : 0);
}

@end

static void GP_dragGapTickerStart(void) {
    if (GP_dragGapLink) return;
    if (!GP_dockListView || !GP_takeover) return;
    GP_dragGapTicks = 0;
    GP_dragGapLastLog = 0;
    GP_dragGapLastTickAt = 0;
    GP_dragGapLastDiag = 0;
    GP_dragGapLink = [CADisplayLink displayLinkWithTarget:[GPDragGapTicker shared]
                                                 selector:@selector(tick:)];
    if (!GP_dragGapLink) return;
    [GP_dragGapLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}

static void GP_dragGapTickerStop(void) {
    if (GP_dragGapLink) {
        [GP_dragGapLink invalidate];
        GP_dragGapLink = nil;
    }
    GP_dragGapTicks = 0;
    GP_dragGapLastLog = 0;
    GP_dragGapLastTickAt = 0;
    GP_dragGapLastDiag = 0;
}

// 1.7.68：把模型里的顺序改正到「手指停的那一格」。
//
// 只用两套都验证过存在的方法，并且**每一步都事后核对**：
//   · moveIcon:toIndex:（同一列表内换位，首选）
//   · removeIcon: + insertIcon:atIndex:（老系统没有前者时的退路）
// 核对不过就只打日志，不再连环改 —— 反复改会把顺序搅乱。
static BOOL GP_moveDockIconToSlot(UIView *listView, UIView *sourceView, NSUInteger wantSlot) {
    if (!listView || !sourceView) return NO;
    id icon = GP_send(sourceView, @"icon");
    if (!icon) return NO;
    id model = GP_send(listView, @"model");
    if (!model) model = GP_send(GP_iconController(), @"model");
    id icons = GP_send(listView, @"icons");
    if (!icons || ![icons respondsToSelector:@selector(count)]
        || ![icons respondsToSelector:@selector(objectAtIndex:)]) return NO;
    NSUInteger count = 0;
    @try {
        count = ((NSUInteger (*)(id, SEL))objc_msgSend)(icons, @selector(count));
    } @catch (__unused NSException *exception) {
        return NO;
    }
    if (count == 0 || count > 64) return NO;
    NSUInteger current = NSNotFound;
    NSUInteger currentReal = NSNotFound;
    NSUInteger real = 0;
    for (NSUInteger i = 0; i < count; i++) {
        id other = nil;
        @try {
            other = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(icons, @selector(objectAtIndex:), i);
        } @catch (__unused NSException *exception) {
            return NO;
        }
        if (!other || GP_iconIsPlaceholder(other)) continue;
        if (other == icon) {
            current = i;
            currentReal = real;
        }
        real++;
    }
    if (current == NSNotFound) return NO;             // 已经被拖出 Dock 了
    if (currentReal == wantSlot) return YES;          // 系统这次插对了，一个字都不用改

    // 目标模型下标 = 「剔除占位后第 wantSlot 个真实图标」的模型下标；超出就是追加到末尾。
    NSUInteger target = count;
    real = 0;
    for (NSUInteger i = 0; i < count; i++) {
        id other = nil;
        @try {
            other = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(icons, @selector(objectAtIndex:), i);
        } @catch (__unused NSException *exception) {
            return NO;
        }
        if (!other || GP_iconIsPlaceholder(other)) continue;
        if (real == wantSlot) { target = i; break; }
        real++;
    }
    // 动手：最多试两次，第二次用来补偿「下标语义差一位」这种实现差异。
    SEL moveSel = NSSelectorFromString(@"moveIcon:toIndex:");
    SEL removeSel = NSSelectorFromString(@"removeIcon:");
    SEL insertSel = NSSelectorFromString(@"insertIcon:atIndex:");
    BOOL moved = NO;
    NSUInteger asked = target;
    NSUInteger after = NSNotFound;
    for (NSInteger attempt = 0; attempt < 2; attempt++) {
        moved = NO;
        if (model && [model respondsToSelector:moveSel]) {
            @try {
                ((void (*)(id, SEL, id, NSUInteger))objc_msgSend)(model, moveSel, icon, asked);
                moved = YES;
            } @catch (__unused NSException *exception) {
                moved = NO;
            }
        }
        if (!moved && model && [model respondsToSelector:removeSel]
            && [model respondsToSelector:insertSel]) {
            @try {
                ((void (*)(id, SEL, id))objc_msgSend)(model, removeSel, icon);
                ((id (*)(id, SEL, id, NSUInteger))objc_msgSend)(model, insertSel, icon, asked);
                moved = YES;
            } @catch (__unused NSException *exception) {
                moved = NO;
            }
        }
        // 事后核对：模型里这个图标现在到底第几位。
        after = NSNotFound;
        id iconsAfter = GP_send(listView, @"icons");
        if (iconsAfter && [iconsAfter respondsToSelector:@selector(indexOfObjectIdenticalTo:)]) {
            @try {
                after = ((NSUInteger (*)(id, SEL, id))objc_msgSend)(iconsAfter,
                    @selector(indexOfObjectIdenticalTo:), icon);
            } @catch (__unused NSException *exception) {
                after = NSNotFound;
            }
        }
        if (after == asked || !moved || after == NSNotFound) break;
        // 差一位 = 这个方法是「插到第 N 位之前」而不是「结果是第 N 位」：补一位再试。
        NSInteger diff = (NSInteger)asked - (NSInteger)after;
        if (diff < -1 || diff > 1) break;
        NSInteger next = (NSInteger)asked + diff;
        if (next < 0) next = 0;
        if (next > (NSInteger)count - 1) next = (NSInteger)count - 1;
        if ((NSUInteger)next == asked) break;
        asked = (NSUInteger)next;
    }
    gusing_dockpager_log(@"[DockPager] 排序修正：第 %lu 位 → 想放第 %lu 格（模型下标 %lu），"
                         @"%@，改完在第 %ld 位",
                         (unsigned long)(currentReal == NSNotFound ? 0 : currentReal + 1),
                         (unsigned long)wantSlot + 1, (unsigned long)asked,
                         moved ? @"已改" : @"改不动（没有可用的模型方法）",
                         after == NSNotFound ? -1 : (long)(after + 1));
    gusing_dockpager_diag_event(@"排序修正：%lu → %lu（模型下标 %lu，%@，结果 %ld）",
                                 (unsigned long)(currentReal == NSNotFound ? 0 : currentReal + 1),
                                 (unsigned long)wantSlot + 1, (unsigned long)asked,
                                 moved ? @"已改" : @"改不动",
                                 after == NSNotFound ? -1 : (long)(after + 1));
    return moved && after == asked;
}

static CGFloat GP_pinnedCenterX(UIView *view) {
    if (!GP_takeover || !view) return NAN;
    // 第一步必须是「它是 Dock 列表的直接子视图吗」。
    // setFrame: 是 SpringBoard 里最热的调用之一（每帧上千次），
    // 这里只做一次 -superview + 指针比较就返回，绝不往后走 ——
    // 后面每一步都会发消息，放在这前面等于给整个界面加税。
    UIView *listView = view.superview;
    if (!listView) return NAN;
    if (GP_dockListView) {
        if (listView != GP_dockListView) return NAN;
    } else if (!GP_dockListClass || object_getClass(listView) != GP_dockListClass) {
        return NAN;
    }
    // 1.7.59：排序拖拽（含占位图标）期间整排交给系统摆 —— 见 GP_reorderCompressed。
    if (GP_reorderCompressed) return NAN;
    // ---- 1.8.0：原生拖拽模式 —— 拖拽全程一个字节都不写 -----------------------
    //
    // 布局度量已经改成让系统自己算出 67,141,215,…（见 GP_metricsForDock）：
    // 系统的拖动、让位、落下动画全部直接落在屏幕格上，原生就是最顺的。
    // 我们在拖拽期间做的任何「帮你摆一下」都只会和系统抢同一个 center：
    //   · 1.7.69~1.7.85 的让位公式 / ticker 摆位 / 写入拦截改值，本质是三路抢写；
    //   · 系统被我们改过的坐标喂回去算插入下标，才会出现「系统把它放到第 6/8 格」。
    // 所以这里整段放手：拖拽会话在、或者刚落位还在播动画（0.6s 内），
    // GP_pinnedCenterX 一律 NAN —— 谁来写 center 都原样放行。
    if (GP_dockReorderOngoing() || GP_dragSessionActive() || GP_justDropped()) return NAN;
    // 1.7.48：判定门槛回到 1.7.37 那一版 ——「开了翻页 + pitch 有效 + 当下确实是多格几何」。
    //
    // 不能再用 GP_stripPaged()：它要求「实时的图标数 > 每页数」，而文件夹打开/收起那几拍里
    // GP_dockIconCount()（读列表 icons）和 GP_appliedPaged 都可能短暂失真（系统还没问
    // provider、列表 icons 先空一拍），于是拦截整段失效 —— 正好把系统算出来的 -43 放进去。
    if (!GP_pagingOn || GP_pitch < 20.0) return NAN;
    if (!GP_appliedPaged && GP_pagesTotal <= 1) return NAN;
    // 1.7.53：**不满一页的单页，一个字节都不写**。
    //
    // 列数固定成 perPage（比如 6）、实际只有 5 个图标时，系统会把这一排
    // 按 6 列的格宽**居中**摆好（左右留白相等）。我们若再按 i×pitch 从左钉一遍，
    // 整排就被拽回左边、右边空一大格 —— 用户 2026-12-10 截图 IMG_6967
    // 「设 6 个只放 5 个不会居中」正是这个。
    // 4 个时看着正常，是因为那一拍 GP_appliedPaged 还是 NO，本函数直接返回、没钉。
    if (GP_pagesTotal <= 1 && GP_appliedPaged && GP_appliedPerPage >= 3
        && GP_dockIconCount() < GP_appliedPerPage) return NAN;
    // 1.7.63：Dock 内部排序期间**照样钉格位**（只放过手指下那个，见下面的 isDragging）。
    //
    // 1.7.59 起这里整段让开，理由是「别打断系统的让位动画」。真机诊断报告证明让开的
    // 代价更大：配置里列数 = 图标数（9 个 → 9 列），系统拿**底板宽 370** 当布局宽度，
    // 把 9 个图标铺成 370/9 = 41pt 一格，而图标本身还是 64pt：
    //   #1 x=50.6  #2 91.2  #3 131.9 … #9 378.6   （实测 41.1 一格，应为 74）
    // 每个图标被邻居压掉 23pt，就是用户看到的「叠成一坨」。
    // 系统算出来的让位终点也是这份 41pt 网格，所以「让开」等于把错的几何原样留在屏幕上，
    // 只能等松手后 0.8 秒的落位收尾再滑回去 —— 拖动全程都是错的。
    //
    // 现在排序期间也钉：i×pitch 是当前顺序下唯一正确的答案，让位（空出一个格子）由
    // 占位图标自己的 index 表达。手指下那个图标由 isDragging 判据单独放过，不会被拽回。
    // 1.7.48：文件夹开着 / 正在开合，**一律不再让开**。
    //
    // 用户反馈 1.7.37 打开文件夹不会顶掉一个 App，而 1.7.46 起会 —— 差别就在这里：
    // 1.7.37 的写入拦截没有这条文件夹豁免（那一版只挡手势/拖拽/落位）。
    // 系统在文件夹打开时会把「列数 × pitch」宽的内容（7×86=602）居中进 430 宽的列表，
    // 首格写成 -43；豁免一开，这笔写入就长驱直入，Dock 往前顶一格，关掉后再被自愈补回。
    //
    // 现在再确认一次坐标系是安全的：center 写的是**列表自己的内容坐标系**，
    // 跟祖先那层缩放没有关系（1.7.34 真机验证）；pitch 用的是缓存值，
    // 不在缩放态里现场测量。所以转场里写 x 也不会把值留在缩放空间。
    // 手指按着、它正跟着手指跑：改了就是拖不动。
    // 松手之后 isDragging 还会 YES 一小会儿，但那已经在往格子里飞了，
    // 正是必须钉住的时刻（落位动画的终点就是系统按居中算出来的错值）。
    if (GP_dragSessionActive() && GP_isViewDragging(view)
        && !GP_justDropped() && !GP_inInsertWindow()) return NAN;

    NSUInteger index = GP_iconOrderIndex(listView, view);
    if (index == NSNotFound) return NAN;
    // 1.7.45：这一拍列数还没跟上时（index 落在本行格子之外）不要硬掰 x。
    // 多页条带里每一格都存在（列数 = 图标数），所以只要 index 有效就摆。
    // 仍然和「账面列数」取大值，防的是 appliedCount 还停在 1~2 的冷启动一拍。
    NSUInteger slots = GP_appliedCount;
    NSUInteger live = GP_dockIconCount();
    if (live > slots) slots = live;
    if (slots != 0 && index >= slots) return NAN;

    // 1.7.69：Dock 内排序的让位表已经提到函数开头（见上方 1.7.69 说明），
    // 这里不再重复一段 —— 两处并存时，前面那段一旦算不出格号，
    // 后面这段会用旧的「系统窄格」口径把图标又摆一次，正好和让位打架。

    // 1.7.64：格位一律按「真实图标」算，并剔除残留占位。
    //
    // 拖拽进行中不能剔：那时候空出来的那一格就是手指下面的格子，必须留着
    // （让位由占位图标自己的序号表达）。只在停稳之后剔：
    // 4 个真实图标 + 1 个看不见的占位 = 1、2、3、5 格，第 4 格空着 ——
    // 用户 IMG_7005 / IMG_7006 就是这样，滑一下才回去。
    CGFloat start = GP_rowInset(listView);
    NSUInteger slot = index;
    BOOL holdHole = (GP_dragSessionActive() || GP_inInsertWindow() || GP_justDropped());
    if (!holdHole) {
        NSUInteger real = 0, total = 0;
        NSUInteger compact = GP_compactPinIndex(listView, index, &real, &total);
        if (compact != NSNotFound) slot = compact;
        if (real > 0 && total > real && GP_pageWidth > 100.0 && GP_pitch > 20.0) {
            // 有残留占位：按真实个数把整排居中，跟系统「不满一页」的摆法一致，
            // 这样占位一消失也不会整排忽然挪半格。
            NSUInteger per = GP_appliedPerPage >= 3 ? GP_appliedPerPage : GP_perPageIcons();
            if (per >= 3 && real < per) {
                CGFloat offset = (GP_pageWidth - (CGFloat)real * GP_pitch) * 0.5;
                if (offset > 0.0) start += offset;
            }
        }
    }
    return start + (CGFloat)slot * GP_pitch + GP_pitch * 0.5;
}

// 1.7.43：这里不再碰 y。y 完全交还系统，Dock 只有一行这件事由「列数答对」保证
// （见 numberOfPortraitColumns 应答器），不靠事后搬坐标。
static void GP_setCenterGuard(id self, SEL _cmd, CGPoint center) {
    if (!GP_originalSetCenter) return;
    CGPoint value = center;
    // 1.7.68：拖拽期间顺手记下被拖图标每一帧的 x。
    // 松手那一刻要拿它算「用户想把图标放在第几格」，事后问视图已经回到格子上了。
    if (GP_dragSession && GP_takeover && isfinite(center.x)) {
        UIView *dragged = GP_dragSourceView;          // weak：只在拖拽会话期间读
        if (dragged && (UIView *)self == dragged) GP_dragLiveX = center.x;
    }
    // 1.7.50：滑动中（手指拖动 / 惯性）直接放行。
    // 这期间系统若重写图标 center，那是它自己的一次完整布局，拦一半反而会撕裂；
    // 滚动本身只动 bounds，图标坐标本来就不该变。手势结束后由收尾对账统一校正。
    if (GP_panActive) {
        ((void (*)(id, SEL, CGPoint))GP_originalSetCenter)(self, _cmd, value);
        return;
    }
    // 不是多页条带时立刻走原路：setCenter/setFrame 是 SpringBoard 里最热的两个方法，
    // 这条短路让「只有一页」的机器完全感觉不到钩子存在。
    // 1.7.48：这里不再只看 GP_appliedPaged —— 文件夹开合那几拍它可能被临时改掉，
    // 只要「账面上还是多页」，这一笔就仍然要定稿。
    if (GP_takeover && (GP_appliedPaged || GP_pagesTotal > 1)) {
        @try {
            CGFloat target = GP_pinnedCenterX((UIView *)self);
            if (isfinite(target) && isfinite(value.x) && fabs(value.x - target) > 0.6) {
                value.x = target;
                GP_centerGuardFixes++;
                GP_stripPins++;
                if (GP_centerGuardFixes <= 40) {
                    gusing_dockpager_diag_event(@"写入拦截 center：%.1f → %.1f", center.x, target);
                }
                if (GP_centerGuardFixes <= 6) {
                    UIView *listView = ((UIView *)self).superview;
                    NSUInteger index = GP_iconOrderIndex(listView, (UIView *)self);
                    NSUInteger subviewIndex = GP_subviewIndex(listView, (UIView *)self);
                    gusing_dockpager_log(
                        @"[DockPager] 写入拦截 center：第 %lu 个图标 x %.1f → %.1f（子视图下标 %ld）",
                        (unsigned long)(index == NSNotFound ? 0 : index + 1), center.x, target,
                        (long)(subviewIndex == NSNotFound ? -1 : (NSInteger)subviewIndex));
                }
            }
        } @catch (__unused NSException *exception) {
        }
    }
    ((void (*)(id, SEL, CGPoint))GP_originalSetCenter)(self, _cmd, value);
}

// 第二条写入路径：-setFrame:。
//
// 只改 origin.x，宽高原样保留 —— SBIconView 的 frame 比图标图像大一圈（给高亮/
// 角标留的位置），动 size 会把图标截短或拉长。
static void GP_setFrameGuard(id self, SEL _cmd, CGRect frame) {
    if (!GP_originalSetFrame) return;
    CGRect value = frame;
    // 1.7.68：同 setCenter —— 落点采样，frame 这条路也记一份。
    if (GP_dragSession && GP_takeover && value.size.width > 1.0 && isfinite(value.origin.x)) {
        UIView *dragged = GP_dragSourceView;
        if (dragged && (UIView *)self == dragged) {
            GP_dragLiveX = value.origin.x + value.size.width * 0.5 - ((UIView *)self).bounds.origin.x;
        }
    }
    // 1.7.50：同 setCenter —— 滑动期间放行，别给每帧上千次的 frame 写入加判断。
    if (GP_panActive) {
        ((void (*)(id, SEL, CGRect))GP_originalSetFrame)(self, _cmd, value);
        return;
    }
    if (GP_takeover && (GP_appliedPaged || GP_pagesTotal > 1) && value.size.width > 1.0) {
        @try {
            UIView *view = (UIView *)self;
            CGFloat target = GP_pinnedCenterX(view);
            if (isfinite(target)) {
                // frame.origin.x = center.x - 宽 × anchorPoint.x - bounds.origin.x
                CGFloat anchor = view.layer.anchorPoint.x;
                if (!isfinite(anchor)) anchor = 0.5;
                CGRect bounds = view.bounds;
                CGFloat corrected = target - value.size.width * anchor - bounds.origin.x;
                if (isfinite(value.origin.x) && fabs(value.origin.x - corrected) > 0.6) {
                    value.origin.x = corrected;
                    GP_frameGuardFixes++;
                    GP_stripPins++;
                    if (GP_frameGuardFixes <= 40) {
                        gusing_dockpager_diag_event(@"写入拦截 frame：%.1f → %.1f",
                                                     frame.origin.x, corrected);
                    }
                    if (GP_frameGuardFixes <= 6) {
                        UIView *listView = view.superview;
                        NSUInteger index = GP_iconOrderIndex(listView, view);
                        gusing_dockpager_log(
                            @"[DockPager] 写入拦截 frame：第 %lu 个图标 x %.1f → %.1f",
                            (unsigned long)(index == NSNotFound ? 0 : index + 1),
                            frame.origin.x, corrected);
                    }
                }
            }
        } @catch (__unused NSException *exception) {
        }
    }
    ((void (*)(id, SEL, CGRect))GP_originalSetFrame)(self, _cmd, value);
}

// 1.7.71：最直接的「手指在哪」—— 窗口发下来的触摸事件。
//
// 前面两条路都有前提：拖拽会话得能拿到、并且肯回答；图标视图的 center 在
// 「快照拖拽」下是原地不动的错值。只有触摸点永远是手指本身，而且 -locationInView:
// 正是系统判格用的那套坐标。
//
// 代价控制：不在拖动中时只读两个全局 bool 就原样放行；拖动中才取一次 UITouch，
// 每帧一次，不做任何分配。绝不拦截事件 —— 只旁听，然后原封不动交给系统。
static void (*GP_originalSendEvent)(id, SEL, UIEvent *) = NULL;

static void GP_sendEventGuard(id self, SEL _cmd, UIEvent *event) {
    if (GP_originalSendEvent == NULL) return;
    if (GP_dragSession && GP_dragDockInternal && GP_dockListView && event) {
        @try {
            NSSet *touches = [event allTouches];
            for (UITouch *touch in touches) {
                CGPoint point = [touch locationInView:GP_dockListView];
                if (!isfinite(point.x)) continue;
                UITouchPhase phase = touch.phase;
                // 1.7.74：手指离开屏幕这一刻把位置钉死。
                // 之后拖拽会话的 locationInView: 会回吐这次拖拽**起点**的坐标
                // （真机报告：145.0 → 371.7，25ms），那个值一旦被当真手指，
                // 空档就跳回源格、松手也不落位。这里之后一律只用 GP_dragFingerAccepted。
                if (phase == UITouchPhaseEnded || phase == UITouchPhaseCancelled) {
                    // 只认「正在跟的那根手指」离开：万一 event 里混了别处刚抬起的一根，
                    // 不能把一个还在拖的会话冻死（冻死 = 空档卡住、落点跟着错）。
                    CGFloat pitch = (GP_pitch > 20.0) ? GP_pitch : 74.0;
                    BOOL ours = !isfinite(GP_dragFingerAccepted)
                             || fabs(point.x - GP_dragFingerAccepted) < pitch * 2.0;
                    if (!ours) continue;
                    if (isfinite(GP_dragFingerAccepted)) {
                        GP_dragFingerFrozen = YES;
                    } else {
                        GP_dragFingerAccepted = point.x;
                        GP_dragFingerAcceptedAt = [[NSProcessInfo processInfo] systemUptime];
                        GP_dragFingerFrozen = YES;
                    }
                    break;
                }
                GP_dragFingerTouch = point.x;
                GP_dragFingerTouchAt = [[NSProcessInfo processInfo] systemUptime];
                break;
            }
        } @catch (__unused NSException *exception) {
        }
    }
    GP_originalSendEvent(self, _cmd, event);
}

static void GP_installCenterWriteGuard(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        GP_dockListClass = objc_getClass("SBDockIconListView");
        Method center = class_getInstanceMethod([UIView class], @selector(setCenter:));
        if (center) {
            GP_originalSetCenter = method_getImplementation(center);
            method_setImplementation(center, (IMP)GP_setCenterGuard);
        }
        Method frame = class_getInstanceMethod([UIView class], @selector(setFrame:));
        if (frame) {
            GP_originalSetFrame = method_getImplementation(frame);
            method_setImplementation(frame, (IMP)GP_setFrameGuard);
        }
        Method send = class_getInstanceMethod([UIWindow class], @selector(sendEvent:));
        if (send) {
            GP_originalSendEvent = (void (*)(id, SEL, UIEvent *))method_getImplementation(send);
            method_setImplementation(send, (IMP)GP_sendEventGuard);
        }
        gusing_dockpager_log(@"[DockPager] 写入拦截已装：Dock 图标的 x 由插件定稿（center + frame 两条路）");
    });
}

static void GP_repairRowGeometry(UIView *listView) {
    static NSTimeInterval lastRepairAt = 0;
    if (!listView || !GP_takeover) return;
    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
    if (now - lastRepairAt < 0.5) return;
    lastRepairAt = now;

    CGFloat first = 0.0;
    GP_rowGeometryIsOff(listView, &first, NULL);
    gusing_dockpager_log(@"[DockPager] 整排偏了（首格 %.1f，应为 %.1f），就地补齐（本轮拦截：center %lu / frame %lu；文件夹 %d/%d，分页 %d/%lu 页，%lu 列/%lu 每页）",
                         first, GP_rowInset(listView) + GP_pitch * 0.5,
                         (unsigned long)GP_centerGuardFixes, (unsigned long)GP_frameGuardFixes,
                         gusing_dockpager_folder_is_open() ? 1 : 0,
                         GP_folderIsAnimating() ? 1 : 0,
                         GP_appliedPaged ? 1 : 0, (unsigned long)GP_pagesTotal,
                         (unsigned long)GP_appliedCount, (unsigned long)GP_appliedPerPage);

    // 1.7.33：先只写横向，不惊动系统。
    //
    // 旧实现一上来就调 layoutIconsNow：那是让系统按它自己的度量重排一整排，
    // 而系统在「不满一行」时会把整排居中（实测 -43 / 43 / 129 …）。
    // 也就是说，为了修一个偏移去请系统重排，反而会把那个居中摆法再算出来一次，
    // 白修；顺带还会把翻页窗口归零。纯写 x 不动别的，是这里唯一安全的手段。
    GP_applyPagingFrames(listView, NO);   // 只守住当前显示窗口偏移，不碰图标
    GP_writeRowCenters(listView);        // 按 i*pitch + pitch/2 补齐横向
    if (!GP_rowGeometryIsOff(listView, NULL, NULL)) return;

    // 直写没修好（例如图标视图还没建出来）：再借系统重排一次。
    SEL layoutNow = NSSelectorFromString(@"layoutIconsNow");
    @try {
        if ([listView respondsToSelector:layoutNow]) {
            ((void (*)(id, SEL))objc_msgSend)(listView, layoutNow);
        } else {
            [listView setNeedsLayout];
            [listView layoutIfNeeded];
        }
    } @catch (__unused NSException *exception) {
    }
    // 系统这一趟会把翻页窗口归零：按当前页写回去（内部也会补一次落位）。
    GP_applyPagingFrames(listView, YES);
    // 还没正：直接按格中心兜底。
    if (GP_rowGeometryIsOff(listView, NULL, NULL)) {
        GP_writeRowCenters(listView);
        if (GP_rowGeometryIsOff(listView, NULL, NULL)) {
            gusing_dockpager_log(@"[DockPager] 重排后仍然偏，直接写格中心也没修好");
        }
    }
}

static void GP_verifyTick(void);

static void GP_scheduleVerify(NSTimeInterval delay) {
    static BOOL scheduled = NO;
    if (scheduled) return;
    scheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        scheduled = NO;
        GP_verifyTick();
    });
}

// 每 0.3 秒对一次账：稳定态下只要整排偏了就修。
// 转场/拖动/落位/翻页弹簧期间一眼都不看（那些状态本来就是「在动」）。
static void GP_verifyTick(void) {
    if (!GP_takeover) {
        GP_scheduleVerify(1.0);
        return;
    }
    UIView *listView = GP_dockListView;
    if (!listView) {
        GP_scheduleVerify(0.6);
        return;
    }
    // 1.7.57：**图标数一变就当场清残留**（拖出 Dock 到桌面 / 拖一个回去）。
    //
    // 这是「第一个图标被切掉」的入口：拖出一个图标后，provider 不重跑，
    // 账面页数还是 2、offset 还是多页的位置、遮罩还锚在旧偏移上 —— 三者一起
    // 让整排横移一格。以前没人把这三件事复位，只有注销（重建整个 Dock）或
    // 改设置（重跑 provider）才会好，正是用户说的「注销后会恢复 / 选 4 也会恢复」。
    {
        NSUInteger liveCount = GP_dockIconCount();
        static NSUInteger lastLiveCount = 0;
        if (liveCount != lastLiveCount) {
            lastLiveCount = liveCount;
            GP_cachedCountAt = 0;
            NSUInteger lp = GP_livePages(NULL, NULL);
            GP_pagesTotal = lp;
            if (!GP_panActive && !GP_dragSessionActive() && !GP_anyIconDragging(listView)) {
                if (lp <= 1) {
                    GP_offsetX = 0.0;
                    GP_offsetValid = NO;
                    GP_setOffset(listView, 0.0);
                }
                GP_syncContentMask(listView);
                gusing_dockpager_log(@"[DockPager] 图标数变成 %lu（%lu 页），已复位窗口与裁剪",
                                     (unsigned long)liveCount, (unsigned long)lp);
            }
        }
    }
    // 1.7.56：深查降到约 0.6 秒一次。
    //
    // 之前每 0.3 秒就把整排图标扫两遍（isDragging + 逐格比对），外加一次底板换算，
    // 空转时等于每隔几帧往主线程塞一次尖峰 —— 用户 2026-12-11 说的「滑动有一点点卡」
    // 有一部分就来自这里。空闲帧本来什么都没变，0.6 秒的自愈延迟肉眼也看不出来。
    static NSTimeInterval lastDeepAt = 0.0;
    NSTimeInterval tickStart = [[NSProcessInfo processInfo] systemUptime];
    if (lastDeepAt > 0.0 && tickStart - lastDeepAt < 0.55) {
        GP_scheduleVerify(0.3);
        return;
    }
    lastDeepAt = tickStart;
    // 1.7.34：这里**不能**用 GP_dockIsBusyTransition。它把「祖先带缩放」也当成忙碌，
    // 而文件夹开着的时候桌面容器一直是缩放状态（静态，不是动画），于是在整个
    // 「文件夹开着」的期间自愈都被挡住 —— 系统在这期间把整排居中写成 -43（顶掉第一个
    // App），我们一次都不修；等文件夹关掉、缩放消失，自愈才解除封锁把那 86pt 补回来。
    // 用户看到的就是「往前顶一个 app，缩小文件夹后就会恢复」（2026-12-08 反馈）。
    //
    // 真正要避开的只有「正在动」：手势、拖动、落位动画、以及祖先链上还在播的动画。
    // 静态缩放不影响坐标写入 —— center 是内容坐标系，跟祖先 transform 无关。
    if (GP_panActive || GP_dragSessionActive()
        || GP_dockReorderOngoing()
        || GP_anyIconDragging(listView) || GP_justDropped()
        || GP_inInsertWindow()
        || GP_hasAnimatingAncestor(listView)) {
        GP_scheduleVerify(0.3);
        return;
    }
    // 1.7.51：静态时顺手复核一次底板宽度（afterLayout 在转场里会跳过这一步）。
    // 变了就重排 —— 否则启动那几帧用「屏宽」算出来的几何会一直留着，
    // 表现为图标始终溢出 Dock 底板。
    if (GP_refreshVisualWidth(listView)) GP_scheduleRelayout();
    // 1.7.54：每次对账顺手把显示窗口钳回内容范围。
    // 图标被拖出 Dock 时系统不会自己把 offset 归零，残留一格就是「第一个图标被切」。
    GP_settleOffset(listView);
    // 1.7.64：先认「空档」——4 个图标摆成 1、2、3、5 格，第 4 格空着。
    // 这种排法间距是整格倍数，GP_rowGeometryIsOff 判成「不均匀」直接放过，
    // 于是永远没人修，只能等用户滑一下。这里连续两拍见到同一个空档就压紧。
    {
        NSUInteger gapSlot = NSNotFound;
        if (GP_rowHasSlotGap(listView, &gapSlot)) {
            static NSUInteger gapBurst = 0;
            static NSUInteger pendingGap = NSNotFound;
            static NSTimeInterval gapBurstAt = 0;
            NSTimeInterval gapNow = [[NSProcessInfo processInfo] systemUptime];
            if (gapNow - gapBurstAt > 6.0) { gapBurstAt = gapNow; gapBurst = 0; }
            if (gapBurst < 6) {
                if (gapSlot != pendingGap) {
                    pendingGap = gapSlot;
                    GP_scheduleVerify(0.12);
                    return;
                }
                gapBurst++;
                gusing_dockpager_log(@"[DockPager] 整排有空档：第 %lu 格没有图标（%lu 个真实图标），压紧重摆",
                                     (unsigned long)(gapSlot + 1),
                                     (unsigned long)GP_dockRealIconCount());
                GP_writeRowCenters(listView);
                if (GP_rowHasSlotGap(listView, NULL)) GP_repairRowGeometry(listView);
            } else {
                gusing_dockpager_log(@"[DockPager] 空档压不紧，暂停自愈 6 秒");
                gapBurstAt = gapNow;
            }
        }
    }
    CGFloat firstNow = 0.0;
    BOOL offNow = GP_rowGeometryIsOff(listView, &firstNow, NULL);
    if (offNow) {
        // 还要求「偏的值连续两次一样」才动手：真在动画里时这个值每帧都在变，
        // 这一条把「跟动画抢方向盘」的可能挡在外面（0.12s ≈ 两帧以上）。
        static CGFloat lastFirst = NAN;
        static NSTimeInterval lastFirstAt = 0;
        NSTimeInterval tickNow = [[NSProcessInfo processInfo] systemUptime];
        BOOL steady = isfinite(lastFirst)
            && fabs(firstNow - lastFirst) < 0.6
            && (tickNow - lastFirstAt) >= 0.10;
        lastFirst = firstNow;
        lastFirstAt = tickNow;
        if (!steady) {
            GP_scheduleVerify(0.12);
            return;
        }
        static NSUInteger burst = 0;
        static NSTimeInterval burstAt = 0;
        if (tickNow - burstAt > 6.0) { burstAt = tickNow; burst = 0; }
        if (burst >= 6) {
            // 连着修 6 次还偏：说明某一轮度量本身就不对，别再和系统抢。
            gusing_dockpager_log(@"[DockPager] 整排反复偏，暂停自愈 5 秒");
            GP_scheduleVerify(5.0);
            return;
        }
        burst++;
        GP_repairRowGeometry(listView);
    }
    GP_scheduleVerify(0.3);
}

static void GP_startVerifyWatch(void) {
    static BOOL started = NO;
    if (started) return;
    started = YES;
    GP_scheduleVerify(0.3);
}

// 直接读某个图标视图的 isDragging（拖拽会话的「还在拖吗」）。
static BOOL GP_isViewDragging(UIView *view) {
    if (!view) return NO;
    SEL sel = NSSelectorFromString(@"isDragging");
    if (![view respondsToSelector:sel]) return NO;
    BOOL dragging = NO;
    @try {
        dragging = ((BOOL (*)(id, SEL))objc_msgSend)(view, sel);
    } @catch (__unused NSException *exception) {
        dragging = NO;
    }
    return dragging;
}

static BOOL GP_dropSessionActive(void) {
    if (!GP_dropSessionLive || !GP_dropSessionObject) return NO;
    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
    if (!GP_dropSessionEnded && GP_dropSessionBeganAt > 0.0
        && now - GP_dropSessionBeganAt < 8.5) return YES;
    [GP_dropEdgeTimer invalidate];
    GP_dropEdgeTimer = nil;
    GP_dropSessionObject = nil;
    GP_dropSessionLive = NO;
    GP_dropEdgeDirection = 0;
    GP_dropEdgeSince = 0;
    GP_dropLastFlipAt = 0;
    return NO;
}

static BOOL GP_dragSessionActive(void) {
    if (!GP_dragSession) return NO;
    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
    // 保险：源视图被复用/拿不到 isDragging 时，也不能让翻页永久失效。
    if (now - GP_dragSessionBeganAt > 8.0) {
        GP_finishDragSession();
        return NO;
    }
    return YES;
}

// 1.7.59：**Dock 内部的拖动排序**（不是从桌面把 App 拖进 Dock）。
//
// 这种拖拽必须整段交给系统：它靠自己的让位动画把相邻图标挤开、把空格子挪到手指下面，
// 我们只要每帧按 i×pitch 把其它图标的 center 重写一遍，动画就被从中间掐断 ——
// 图标要么瞬移到新格子、要么两个挤在同一格，落点也变得不可预测
// （用户 2026-12-11 视频 IMG_6997：「挪动 dock app 图标排序的时候会乱，不好摆放」）。
//
// 判据只看「拖起来的那个图标本身是不是 Dock 列表的后代」：
//   · Dock 里拖 Dock 图标  → YES（排序，交给系统）
//   · 桌面拖 App 经过 Dock → NO（保持原来的「拖入/折行」保护）
// 落位之后（GP_justDropped / 插入窗口）仍然照旧钉格位，保证最终坐标是 i×pitch+pitch/2。
static BOOL GP_dockReorderDragActive(void) {
    if (!GP_dragSessionActive()) return NO;
    UIView *source = GP_dragSourceView;
    UIView *list = GP_dockListView;
    if (!source || !list) return NO;
    return [source isDescendantOfView:list];
}

// 有没有图标正被系统「搬动」（drop 落位 / 让位）。
//
// 这段动画不在列表视图的祖先上，GP_hasAnimatingAncestor 看不到；此时写 bounds
// 会把落点带偏。注意不能拿「图层上有没有动画」当判据：编辑模式的抖动是常驻的
// 无限循环动画，那样会让所有等待逻辑永远等下去，最后只能硬写一次 ——
// 而那次硬写正好落在落位动画中途，就是又一次「闪一下再回复」。
static BOOL GP_anyIconBeingMoved(UIView *listView) {
    for (id object in GP_iconViewsOf(listView)) {
        if (![object isKindOfClass:[UIView class]]) continue;
        // 用带 1.2 秒兜底的那个判定：万一某个图标挂着「看着像动画」的常驻图层，
        // 这里也不会把等待逻辑永远卡住（1.7.19 Dock 变空白的教训）。
        if (GP_viewIsDroppingIntoPlace((UIView *)object)) return YES;
    }
    return NO;
}

static void GP_restoreDragOffset(UIView *listView, CGFloat target, NSUInteger token, NSUInteger attempt) {
    if (!listView || token != GP_dragSessionToken || GP_dragSession || !GP_takeover) return;
    // GP_justDropped 也算「还没忙完」：它那 0.6 秒里 GP_applyPagingFrames 会主动让开
    // 末尾那个图标，所以这次对账必须等到窗口之后再做，否则对完还是没摆。
    BOOL busy = GP_anyIconDragging(listView) || GP_anyIconBeingMoved(listView)
             || GP_hasAnimatingAncestor(listView) || GP_justDropped();
    if (busy && attempt < 16) {   // 最多等约 2.4 秒，之后无论如何都写一次
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            GP_restoreDragOffset(GP_dockListView, target, token, attempt + 1);
        });
        return;
    }
    GP_offsetX = target;
    // 1.7.57：页数按拖完之后的真实数量落账（拖出 Dock 时这里会从 2 降回 1），
    // 否则后面所有「多页」分支都会继续按两页那套写坐标/守窗口。
    NSUInteger livePages = GP_livePages(NULL, NULL);
    GP_pagesTotal = livePages;
    GP_offsetValid = (livePages > 1 || target > 0.5);
    GP_syncContentMask(listView);
    // 兜底：拖放期间系统万一真把新图标折到了第二行，等动画全停、图标落稳之后
    // 在这里一次性搬回第一行。只在动画结束之后做 —— 动画进行中搬就是「错乱一下」。
    if (GP_appliedPaged) GP_fixWrappedIcons(listView);
    // 稳定单页且几何能装下：不做整排重排，也不写图标 center。
    // 系统已经按同一个布局对象把图标落好了，再排一次只会把落点挪半格。
    if (GP_needRelayout && GP_appliedPaged && GP_dockIconCount() <= GP_appliedCount) {
        GP_needRelayout = NO;
    }
    // 1.7.38：这里以前是 GP_setOffset + 直接写坐标 —— 系统刚落稳的整排会被
    // 「啪」一下挪过去，就是用户说的「拉扯一下」。现在只在确实偏了的时候
    // 用 0.22 秒滑回去；没偏就一个字节都不写。
    GP_glideIconsIntoPlace(listView);
}

// 拖入之后窗口该停在哪：**原地不动**。
//
// 新图标一定插在列表末尾。这一页没满时，它正好落进那个空格，用户看得见；
// 这一页已经满了，它就在可视窗口右侧的外面 —— 这正是用户要的行为：
// 「我设置 Dock 显示 5 个，第 6 个翻到后面去」。
//
// 1.7.18 曾经在 drop 的同一帧把窗口滚到新图标上（bounds 0 → 86），
// 效果是整排图标在落位动画里被左移一格，看起来又是一次「错乱」。
// 所以这里只做一件事：把拖动期间系统可能自己滚过的窗口恢复回去，
// 再按拖入后的新内容边界钳一下，绝不主动换页。
static void GP_finishDragSession(void) {
    BOOL was = GP_dragSession;
    // sessionDidEnd 后会话位置可能已经回到起点，但图标尚有落位 spring。
    // 结束时冻结最后一拍已接受的手指位置，避免后续 ticker 从旧 UIDragSession
    // 读回源格，让位目标来回翻转，松手看起来像「弹回一下」。
    if (isfinite(GP_dragFingerAccepted)) {
        GP_dragFingerSession = GP_dragFingerAccepted;
        GP_dragFingerFrozen = YES;
    }
    [GP_dropEdgeTimer invalidate];
    GP_dropEdgeTimer = nil;
    GP_dropSessionLive = NO;
    GP_dropSessionObject = nil;
    GP_dropEdgeDirection = 0;
    GP_dropEdgeSince = 0;
    GP_dropLastFlipAt = 0;
    UIView *sourceBefore = GP_dragSourceView;   // 强引用一会儿：下面还要读它算落点
    BOOL wasDockInternal = GP_dragDockInternal;
    BOOL wasCompressed = GP_reorderCompressed;
    BOOL hadDropPaging = GP_dropPagedDuringDrag;
    // 1.7.68：松手这一刻「用户想把它放第几格」。
    // 必须在清状态之前取 —— GP_dragSourceView 一清就再也问不到手指停在哪。
    // 1.7.74：**不在这里重算 want**，改用最后一拍真实看到的空档（GP_dragDropWant）。
    // 松手那一拍会话会回吐旧坐标（真机 22:38:29.608 手指 145.0 → .633 手指 371.7，
    // 25 毫秒跳 226pt，正是这次拖拽的起点），重算出来的 want 等于源格，
    // 落位就被静默跳过 —— 报告里从头到尾没有一行「落点」，模型顺序压根没改。
    NSInteger dropWant = -1;
    NSInteger dropSourceReal = -1;
    CGFloat dropFinger = NAN;
    if (was && wasDockInternal && GP_dockListView) {
        dropWant = GP_dragDropWant;
        dropSourceReal = GP_dragSourceReal;
        dropFinger = GP_dragDropFinger;
    }
    // 1.7.74：落位提到 clearDragGap 之前 —— clear 会把源视图之外的落点上下文全清掉，
    // 而这次落位就是这次拖拽的最后一次机会（ticker 那条路在有会话时进不来）。
    if (was && wasDockInternal && GP_dockListView) {
        GP_commitDockReorder(GP_dockListView, sourceBefore, dropWant, dropSourceReal, dropFinger);
    }
    GP_clearDragGap();
    GP_dragSession = NO;
    // 1.7.59：占位图标摘掉后必须立刻回到原来的 perPage 几何。
    GP_reorderCompressed = NO;
    GP_cachedCountAt = 0;
    GP_dragSourceView = nil;
    GP_dragSessionToken++;   // 让已排队的轮询失效
    if (was && wasCompressed) {
        gusing_dockpager_log(@"[DockPager] 排序结束：真实 %lu 个 / 数组 %lu 个，恢复 perPage 几何",
                             (unsigned long)GP_dockRealIconCount(),
                             (unsigned long)GP_dockIconCount());
    }
    if (was) GP_lastDropAt = [[NSProcessInfo processInfo] systemUptime];
    if (!was || !GP_takeover) return;

    UIView *listView = GP_dockListView;
    if (!listView) return;
    // 数量缓存可能是拖动前那 0.4 秒的快照，这里必须读最新的。
    GP_cachedCountAt = 0;
    NSUInteger countNow = GP_dockIconCount();

    // 1.7.68：按手指停的那一格，把模型里的顺序改正。
    //
    // 系统的落点是用它自己的窄格算的（430/9 ≈ 47.8），和我们 74pt 的格子对不上：
    // 拖到第 3 格可能插到第 5 位，或者被它判定为「没动」直接弹回原位 ——
    // 用户 2026-12-12「挪到第二个图标的地方然后挪动失败」就是这一笔。
    // 这里不看系统插到哪，只看手指停在哪：want 就是答案。
    // 1.7.74：落位已经在上面（clearDragGap 之前）做完了，这里只把账面数量刷一次。
    if (GP_dragCommitted && dropWant >= 0 && dropWant != dropSourceReal) {
        countNow = GP_dockIconCount();
    }

    // 边界全部现算：GP_pagesTotal / GP_maxOffset 读的是 provider 上次算的值，
    // 拖拽期间还没更新，拿它们钳制会把刚插进来的图标又算到窗外。
    NSUInteger perPage = GP_perPageIcons();
    if (perPage < 3 || perPage > 8) perPage = GP_nativeColumns > 0 ? GP_nativeColumns : 4;
    NSUInteger pagesNow = (countNow + perPage - 1) / perPage;
    CGFloat stride = GP_pageStride(listView);
    // 平移：内容宽 = 图标数 × pitch，上限 = 最后一格右边缘贴住 Dock 右边缘。
    // pagesNow 只用来判断「还需不需要滑动」，不再拿它算整页边界（1.7.27 的算法）。
    // 1.7.60：排序压缩期间 GP_pitch 是「页宽/count」的临时值（9 个 → 41），
    // 松手后拿它算上限会被算成 9×41−370 ≈ 0，窗口硬跳回第一页。
    // 分页口径的 pitch 恒等于 页宽/perPage，这里一律按它现算。
    CGFloat pitch = (stride > 1.0) ? (stride / (CGFloat)(perPage > 0 ? perPage : 4)) : GP_pitch;
    CGFloat maxNow = (pagesNow > 1) ? ((CGFloat)countNow * pitch - stride) : 0.0;
    if (maxNow < 0.0) maxNow = 0.0;

    CGFloat target = (hadDropPaging || !GP_offsetValidBeforeDrag)
        ? (GP_offsetValid ? GP_offsetX : 0.0) : GP_offsetBeforeDrag;
    if (pagesNow <= 1) target = 0.0;
    if (target < 0.0) target = 0.0;
    if (target > maxNow) target = maxNow;

    // 1.7.46：收尾滑窗只看**新图标自己**可不可见。
    //
    // 1.7.45 看的是「整条右边缘」：只要图标数超过一页（6 个 > 5），右边缘一定在窗口外，
    // 于是**每次**放图标都把窗口滑一格 —— 哪怕新图标插在第 3 位、本来就看得见。
    // 用户看到的就是「放进去以后整排自己挪了一下」，也就是他要的「位置固定」没做到。
    // 现在按 index 算：新图标的格子和可视窗口不相交才滑，而且只滑到刚好露出来。
    if (GP_pagingOn && countNow > GP_dragCountBefore && GP_lastInsertIndex != NSNotFound) {
        CGFloat iconLeft = (CGFloat)GP_lastInsertIndex * pitch;
        CGFloat iconRight = iconLeft + pitch;
        if (iconRight > target + stride + 1.0) {
            CGFloat reveal = MIN(maxNow, MAX(0.0, iconRight - stride));
            if (reveal > target + 0.5) {
                gusing_dockpager_log(@"[DockPager] 第 %lu 个新图标在窗口右边之外，收尾滑到 %.0f 让它露出来",
                                     (unsigned long)GP_lastInsertIndex + 1, reveal);
                target = reveal;
            }
        } else if (iconLeft < target - 1.0) {
            CGFloat reveal = MIN(maxNow, MAX(0.0, iconLeft));
            if (reveal < target - 0.5) {
                gusing_dockpager_log(@"[DockPager] 第 %lu 个新图标在窗口左边之外，收尾滑到 %.0f 让它露出来",
                                     (unsigned long)GP_lastInsertIndex + 1, reveal);
                target = reveal;
            }
        }
    }

    GP_offsetX = target;
    GP_pagesTotal = pagesNow;   // 1.7.57：账面页数跟着真实数量走（拖出 Dock 会降回 1）
    GP_offsetValid = (pagesNow > 1 || target > 0.5);
    // 1.7.61：松手后尺寸立刻回到 perPage 口径。压缩期间图标被缩到 37pt，
    // 光等重排要好几百毫秒，中间是「小图标躺在大格子里」。这里幂等推一次。
    if (wasCompressed) {
        GPDockMetrics back = GP_metricsForDock(countNow, perPage, stride);
        if (back.paged && back.icon > 0.5) {
            NSUInteger total = 0;
            GP_pushIconSize(listView, back.icon, &total);
        }
    }
    gusing_dockpager_log(@"[DockPager] 拖拽结束：%lu 个图标（之前 %lu），窗口保持 %.0f（上限 %.0f，%lu 页）",
                         (unsigned long)countNow, (unsigned long)GP_dragCountBefore,
                         target, maxNow, (unsigned long)pagesNow);
    {
        id sourceIcon = sourceBefore ? GP_send(sourceBefore, @"icon") : nil;
        NSUInteger sourceIndex = NSNotFound;
        id icons = GP_send(listView, @"icons");
        SEL idxSel = @selector(indexOfObjectIdenticalTo:);
        if (sourceIcon && icons && [icons respondsToSelector:idxSel]) {
            @try {
                sourceIndex = ((NSUInteger (*)(id, SEL, id))objc_msgSend)(icons, idxSel, sourceIcon);
            } @catch (__unused NSException *exception) {
                sourceIndex = NSNotFound;
            }
        }
        gusing_dockpager_log(@"[DockPager] 排序结果：%@ 现在第 %ld 位；顺序 %@",
                             GP_iconToken(sourceIcon),
                             sourceIndex == NSNotFound ? -1 : (long)(sourceIndex + 1),
                             GP_dockOrderFingerprint(listView));
    }

    NSUInteger token = GP_dragSessionToken;
    // 系统自己的落位动画还在跑，等一拍再写，避免和它抢同一份 bounds。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.18 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        GP_restoreDragOffset(GP_dockListView, target, token, 0);
    });
}

static void GP_pollEndedDropSession(NSUInteger token, NSUInteger attempt) {
    if (token != GP_dropSessionToken || !GP_dropSessionEnded) return;
    UIView *list = GP_dockListView;
    BOOL sourceDragging = GP_isViewDragging(GP_dragSourceView);
    BOOL iconMoving = list && GP_anyIconBeingMoved(list);
    BOOL ancestorAnimating = list && GP_hasAnimatingAncestor(list);
    BOOL settling = (GP_dragSession && sourceDragging) || iconMoving || ancestorAnimating;
    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
    // 等 SpringBoard 的落位 spring 完全结束；最长约 1.6s，避免任何坐标校正插进系统动画。
    if (settling && attempt < 20 && now - GP_dropSessionEndedAt < 1.6) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            GP_pollEndedDropSession(token, attempt + 1);
        });
        return;
    }
    BOOL shouldFinish = GP_dragSession && GP_dragSourceView
        && (!GP_isViewDragging(GP_dragSourceView) || attempt >= 20);
    if (shouldFinish) GP_finishDragSession();
    GP_clearDropSession(nil);
}

static void GP_pollDragSessionEnd(NSUInteger token) {
    if (token != GP_dragSessionToken || !GP_dragSession) return;
    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
    BOOL elapsed = (now - GP_dragSessionBeganAt) > 0.45;
    // 拖拽刚开始的一两帧 isDragging 还没置上，等过了 0.45 秒再以它为准。
    if (!elapsed || GP_isViewDragging(GP_dragSourceView)) {
        if (now - GP_dragSessionBeganAt > 8.0) {
            GP_finishDragSession();
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            GP_pollDragSessionEnd(token);
        });
        return;
    }
    GP_finishDragSession();
}

// 拖拽开始（Hooks 在 SBIconView 的 dragInteraction:itemsForBeginningSession: 里调用）。
void gusing_dockpager_native_dock_note_drop_session(id session) {
    if (!session) return;
    if (GP_dropSessionObject == session && GP_dropSessionLive) return;
    GP_dropSessionObject = session;
    GP_dropSessionLive = YES;
    GP_dropSessionToken++;
    GP_dropSessionBeganAt = [[NSProcessInfo processInfo] systemUptime];
    GP_dropSessionEndedAt = 0;
    GP_dropSessionEnded = NO;
    GP_dropEdgeDirection = 0;
    GP_dropEdgeSince = 0;
    GP_dropLastFlipAt = 0;
    GP_dropPagedDuringDrag = NO;
}

static CGFloat GP_dropSessionMainCoordinate(id session, UIView *listView) {
    if (!session || !listView || ![session respondsToSelector:@selector(locationInView:)]) return NAN;
    CGPoint point = CGPointZero;
    @try {
        point = ((CGPoint (*)(id, SEL, id))objc_msgSend)(session, @selector(locationInView:), listView);
    } @catch (__unused NSException *exception) {
        return NAN;
    }
    if (!isfinite(point.x)) return NAN;
    return point.x;
}

static void GP_dropEdgeTick(UIView *listView, NSUInteger token);

static void GP_startDropEdgeTimer(UIView *listView, NSUInteger token) {
    [GP_dropEdgeTimer invalidate];
    GP_dropEdgeTimer = nil;
    __weak UIView *weakList = listView;
    GP_dropEdgeTimer = [NSTimer timerWithTimeInterval:0.12 repeats:YES block:^(NSTimer *timer) {
        UIView *list = weakList;
        if (!list || token != GP_dropSessionToken || !GP_dropSessionLive || !GP_dropSessionObject) {
            [timer invalidate];
            if (GP_dropEdgeTimer == timer) GP_dropEdgeTimer = nil;
            return;
        }
        GP_dropEdgeTick(list, token);
    }];
    if (GP_dropEdgeTimer) [[NSRunLoop mainRunLoop] addTimer:GP_dropEdgeTimer forMode:NSRunLoopCommonModes];
}

static void GP_dropEdgeTick(UIView *listView, NSUInteger token) {
    if (token != GP_dropSessionToken || !GP_dropSessionLive || !GP_dropSessionObject
        || !GP_takeover || !GP_pagingOn || !listView || GP_panActive) return;
    UIView *host = GP_dockHostView ?: listView;
    CGFloat coord = GP_dropSessionMainCoordinate(GP_dropSessionObject, host);
    if (!isfinite(coord)) return;
    // session 坐标读取到 Dock 宿主本地坐标系，drag preview 与 slot 排列共用当前可视窗口。
    CGFloat visible = host.bounds.size.width;
    CGFloat extent = GP_pageStride(listView);
    if (visible > 80.0 && visible < extent - 8.0) extent = visible;
    if (visible <= 80.0) visible = extent;
    if (extent <= 80.0 || visible <= 80.0) return;
    // 与参考插件相同：位置在 clip 区边缘 18% 内时启动延迟翻页，离开时清 timer 状态。
    CGFloat edgeBand = MAX(28.0, MIN(64.0, visible * 0.18));
    NSInteger direction = 0;
    if (coord >= 0.0 && coord <= edgeBand) direction = -1;
    else if (coord <= visible && coord >= visible - edgeBand) direction = 1;
    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
    if (direction == 0) {
        [GP_dropEdgeTimer invalidate];
        GP_dropEdgeTimer = nil;
        GP_dropEdgeDirection = 0;
        GP_dropEdgeSince = 0;
        GP_dropLastFlipAt = 0;
        return;
    }
    if (direction != GP_dropEdgeDirection) {
        GP_dropEdgeDirection = direction;
        GP_dropEdgeSince = now;
        GP_dropLastFlipAt = 0;
        GP_startDropEdgeTimer(listView, token);
        return;
    }
    GP_dropEdgeDirection = direction;
    // Apple drag session 的位置查询通常在 delegate update 时刷新；定时器只做一次新鲜采样，
    // 仍以系统 session 坐标为准，不自行移动拖动预览或模拟触摸。
    if (!GP_dropEdgeTimer) GP_startDropEdgeTimer(listView, token);
    if (now - GP_dropEdgeSince < 0.35) return;
    if (GP_dropLastFlipAt > 0.0 && now - GP_dropLastFlipAt < 0.72) return;
    CGFloat maxOffset = GP_maxOffset(listView);
    CGFloat current = GP_offsetValid ? GP_offsetX : listView.bounds.origin.x;
    CGFloat target = MAX(0.0, MIN(maxOffset, current + direction * extent));
    if (fabs(target - current) < 0.5) {
        GP_dropEdgeDirection = 0;
        return;
    }
    GP_dropLastFlipAt = now;
    GP_dropPagedDuringDrag = YES;
    GP_offsetX = target;
    GP_offsetValid = YES;
    GP_page = extent > 1.0 ? (NSUInteger)llround(target / extent) : 0;
    GP_setOffset(listView, target);
    GP_dragFingerTouch = NAN;
    GP_dragFingerSession = NAN;
    // 当前页窗口已换，稳定图标按原生 metrics 对齐到视口；拖动源视图仍交给 UIKit。
    GP_applyPagingFrames(listView, YES);
    gusing_dockpager_diag_event(@"原生拖拽边缘翻页：方向 %ld / 偏移 %.1f / 坐标 %.1f",
                                 (long)direction, target, coord);
}

void gusing_dockpager_native_dock_note_drop_update(id session, UIView *listView) {
    if (!session || !listView || listView != GP_dockListView || !GP_takeover) return;
    if (GP_dropSessionObject != session) gusing_dockpager_native_dock_note_drop_session(session);
    GP_dropSessionLive = YES;
    GP_dropEdgeSince = GP_dropEdgeSince > 0.0 ? GP_dropEdgeSince : [[NSProcessInfo processInfo] systemUptime];
    CGFloat hostX = GP_dropSessionMainCoordinate(session, GP_dockHostView ?: listView);
    if (isfinite(hostX)) {
        CGFloat listX = hostX + (GP_offsetValid ? GP_offsetX : 0.0);
        GP_dragFingerSession = listX;
        GP_dragFingerAccepted = listX;
        GP_dragFingerAcceptedAt = [[NSProcessInfo processInfo] systemUptime];
        GP_dragFingerFrozen = NO;
        GP_dragLiveX = listX;
    }
    NSUInteger token = GP_dropSessionToken;
    GP_dropEdgeTick(listView, token);
}

static void GP_clearDropSession(id session) {
    if (session && GP_dropSessionObject && session != GP_dropSessionObject) return;
    GP_dropSessionToken++;
    [GP_dropEdgeTimer invalidate];
    GP_dropEdgeTimer = nil;
    GP_dropSessionObject = nil;
    GP_dropSessionLive = NO;
    GP_dropSessionBeganAt = 0;
    GP_dropSessionEndedAt = 0;
    GP_dropSessionEnded = NO;
    GP_dropPagedDuringDrag = NO;
    GP_dropEdgeDirection = 0;
    GP_dropEdgeSince = 0;
    GP_dropLastFlipAt = 0;
}

void gusing_dockpager_native_dock_note_drop_exit(id session) {
    // sessionDidExit 常表示拖拽图标暂时离开 Dock，并不代表整次 drag 已结束。
    // 先停边缘计时器，但保留 session/finger/分页状态，重新进入时同一 session 可继续。
    if (session && GP_dropSessionObject && session != GP_dropSessionObject) return;
    [GP_dropEdgeTimer invalidate];
    GP_dropEdgeTimer = nil;
    GP_dropEdgeDirection = 0;
    GP_dropEdgeSince = 0;
    GP_dropLastFlipAt = 0;
}

void gusing_dockpager_native_dock_note_drop_end(id session) {
    if (session && GP_dropSessionObject && session != GP_dropSessionObject) return;
    // Drop end 只代表系统接受了 drop，不等于 spring 落位动画已完成。
    // 这里停边缘翻页并冻结坐标来源，等源视图/isDragging、图标动画和布局都稳定后
    // 再走唯一的 GP_finishDragSession，避免在原生 animation 中途二次校正产生回弹。
    [GP_dropEdgeTimer invalidate];
    GP_dropEdgeTimer = nil;
    GP_dropEdgeDirection = 0;
    GP_dropEdgeSince = 0;
    GP_dropLastFlipAt = 0;
    GP_dropSessionEnded = YES;
    GP_dropSessionEndedAt = [[NSProcessInfo processInfo] systemUptime];
    if (isfinite(GP_dragFingerAccepted)) {
        GP_dragFingerSession = GP_dragFingerAccepted;
        GP_dragFingerFrozen = YES;
    }
    NSUInteger token = GP_dropSessionToken;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        GP_pollEndedDropSession(token, 0);
    });
}

void gusing_dockpager_native_dock_note_drag_session(id session) {
    GP_dragSessionObject = session;
    // 1.7.71：当场验一次「这个会话到底会不会回答问题」。
    // 上一版把会话存成 weak，被立即释放，手指位置静默退回图标中心 —— 报告里完全看不出来。
    // 现在这一次探测会写进诊断面板：拿到有限值就是通的，拿到 nan/没响应就是这条路走不通，
    // 下一版直接换手段（见文件上方 1.7.71 说明），不用再猜。
    BOOL answers = NO;
    CGFloat probe = NAN;
    if (GP_dockListView) {
        if (session && [session respondsToSelector:@selector(locationInView:)]) answers = YES;
        probe = GP_sessionFingerX(GP_dockListView);
    }
    gusing_dockpager_diag_event(@"会话登记：可问手指=%d，探到 x=%.1f（Dock 内=%d）",
                                 answers ? 1 : 0, probe, GP_dragDockInternal ? 1 : 0);
    // 会话对象刚好在这一刻到手：如果这次是 Dock 内排序，把手位置量准的时钟立刻挂上，
    // 不用等列表下一次 layout。
    if (GP_dragDockInternal) GP_dragGapTickerStart();
}

void gusing_dockpager_native_dock_note_drag_source(UIView *source) {
    if (GP_dragSession) GP_finishDragSession();
    GP_clearDragGap();
    // 1.7.74：新一次拖拽开始 —— 落点锁存、落位去重标记全部归零。
    GP_dragDropWant = -1;
    GP_dragDropFinger = NAN;
    GP_dragCommitted = NO;
    GP_dragOrder0 = nil;          // 1.7.75：等 GP_captureDragOrder 重新拍
    GP_dragSourceView = source;
    GP_dragSession = YES;
    // 1.7.68：这次拖的是 Dock 里的图标（排序），还是桌面上的图标（拖入/拖出）。
    // 只有前者才按格位开让位格、才在松手后改顺序。
    // 1.7.69：判定放宽 —— 有些系统版本在这一刻已经把图标视图挪进拖拽容器，
    // isDescendantOfView: 于是为 NO，白丢掉整条排序路径。改成「在列表里，或者
    // 它的 icon 就在列表的 icons 数组里」都算 Dock 内。
    GP_dragDockInternal = NO;
    if (source && GP_dockListView) {
        if ([source isDescendantOfView:GP_dockListView]) {
            GP_dragDockInternal = YES;
        } else {
            id sourceIcon = GP_send(source, @"icon");
            id dockIcons = GP_send(GP_dockListView, @"icons");
            SEL containsSel = @selector(indexOfObjectIdenticalTo:);
            if (sourceIcon && dockIcons && [dockIcons respondsToSelector:containsSel]) {
                @try {
                    NSUInteger at = ((NSUInteger (*)(id, SEL, id))objc_msgSend)(dockIcons,
                                                                              containsSel, sourceIcon);
                    if (at != NSNotFound) GP_dragDockInternal = YES;
                } @catch (__unused NSException *exception) {
                }
            }
        }
        // 1.7.69：必须在系统插占位之前把「每一格实际站在哪」量下来（见 GP_captureDragSlots）。
        if (GP_dragDockInternal) {
            // 1.7.77：先把整排按模型顺序钉回格位，再拍快照。
            // 残留错位（系统上次 relayout 没归位）会污染「源第几格」，也是越拖越乱的源头。
            GP_alignViewsToModel(GP_dockListView, NO);
            GP_captureDragSlots(GP_dockListView);
            // 1.7.76：同一拍再拍一份「屏幕上从左到右的顺序」—— 它是这一版唯一的格号权威。
            GP_captureVisualOrder(GP_dockListView);
            // 1.7.75：同一时刻把图标顺序也拍一份 —— 松手时按它重建，系统插到哪都不管。
            GP_captureDragOrder(GP_dockListView);
            // 1.7.70：让位不再靠「谁写了 center」来驱动，拖动期间自带走一个 60fps 时钟。
            GP_dragGapTickerStart();
        }
    }
    GP_dragSessionBeganAt = [[NSProcessInfo processInfo] systemUptime];
    // 1.7.74：**把「拖拽结束」的轮询真正挂上**。
    //
    // GP_pollDragSessionEnd 从 1.7.68 起就写着，但一次都没被调用过 —— 于是
    // GP_finishDragSession 只有两个触发时机：8 秒超时、或者**下一次拖拽开始**。
    // 真机报告里第一节拖拽（22:38:25）和第二节（22:38:28）都没有任何「落点」行，
    // 正是因为落位被拖到下一次拖动才执行；用户看到的就是「松手弹回原位，
    // 下次再拖别的图标时顺序忽然又变一下」。
    // 现在拖起来 0.5 秒后开始每 0.15 秒看一次 isDragging，手指一松就收尾。
    {
        NSUInteger token = GP_dragSessionToken;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            GP_pollDragSessionEnd(token);
        });
    }
    GP_offsetBeforeDrag = GP_offsetX;
    GP_offsetValidBeforeDrag = GP_offsetValid;
    GP_cachedCountAt = 0;                 // 必须拿拖动瞬间的真实数量
    GP_dragCountBefore = GP_dockIconCount();
    // 1.7.62：**停用排序压缩**（1.7.60/61 整段撤回）。
    //
    // 1.7.60 把 N 个图标压成一排（columns=N、格宽=底板/N、图标跟着缩），1.7.61 又把
    // 新尺寸推给已有图标视图。真机 IMG_7002 证明这条路在 iOS 16 上不能走：
    // 拖动会话一旦开始，系统的列表高度与垂直居中就按旧几何定死了，
    // 这时把 iconImageInfo 改小，图标会被 Dock 下沿切掉一半 —— 比「跨页不好摆」更糟。
    //
    // 所以排序回到「原分页几何 + 窗口不动」：宁可跨页时看不见目标格，
    // 也不能把 Dock 的尺寸/排版弄坏。真要跨页排序，只能换「拖到边缘自动翻页」，
    // 那需要拖动位置，属于另一条路（见工作日志）。
    GP_reorderCompressed = NO;
    BOOL dockInternal = NO;
    NSUInteger reorderPerPage = GP_perPageIcons();
    if (reorderPerPage < 3 || reorderPerPage > 8) {
        reorderPerPage = GP_nativeColumns > 0 ? GP_nativeColumns : 4;
    }
    NSUInteger reorderReal = GP_dockRealIconCount();
    if (source && GP_dockListView && [source isDescendantOfView:GP_dockListView]) {
        dockInternal = YES;
    }
    // 诊断：把「拖的是谁、真实几个、系统数组里几个、每页几个」一次打全。
    gusing_dockpager_log(@"[DockPager] 拖拽开始：Dock 内排序=%d，真实 %lu 个 / 数组 %lu 个 / 每页 %lu 个（保持原几何，不压缩）",
                         dockInternal ? 1 : 0,
                         (unsigned long)reorderReal,
                         (unsigned long)GP_dragCountBefore,
                         (unsigned long)reorderPerPage);
    // 1.7.67：把「拖的是哪个 App、它在数组里的第几位、整排是什么顺序」一次打全。
    // 用户「挪动位置了不生效」时，靠这三条就能分清是「系统根本没改顺序」
    // 还是「顺序改了但我们钉回了原位」。
    {
        static NSTimeInterval lastOrderLog = 0;
        NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
        if (now - lastOrderLog > 1.0) {
            lastOrderLog = now;
            id sourceIcon = source ? GP_send(source, @"icon") : nil;
            NSUInteger sourceIndex = NSNotFound;
            id icons = GP_send(GP_dockListView, @"icons");
            SEL idxSel = @selector(indexOfObjectIdenticalTo:);
            if (sourceIcon && icons && [icons respondsToSelector:idxSel]) {
                @try {
                    sourceIndex = ((NSUInteger (*)(id, SEL, id))objc_msgSend)(icons, idxSel, sourceIcon);
                } @catch (__unused NSException *exception) {
                    sourceIndex = NSNotFound;
                }
            }
            gusing_dockpager_log(@"[DockPager] 排序源：%@（第 %ld 位）；顺序 %@",
                                 GP_iconToken(sourceIcon),
                                 sourceIndex == NSNotFound ? -1 : (long)(sourceIndex + 1),
                                 GP_dockOrderFingerprint(GP_dockListView));
        }
    }
    GP_stopScroll();
    GP_panActive = NO;
    gusing_dockpager_log(@"[DockPager] 图标拖拽开始，暂停 Dock 翻页（偏移 %.0f，%lu 个图标）",
                         GP_offsetBeforeDrag, (unsigned long)GP_dragCountBefore);
    gusing_dockpager_diag_event(@"拖拽开始：%lu 个图标，偏移 %.1f",
                                 (unsigned long)GP_dragCountBefore, GP_offsetBeforeDrag);
    NSUInteger token = ++GP_dragSessionToken;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        GP_pollDragSessionEnd(token);
    });
}

// 动画期间我们故意不写图标 center；动画结束后系统不一定会再给一次 layoutSubviews。
// 这里补最多两次（0.4s / 0.9s）落位，第二次顺手把闸门放掉。
// 明确不做定时接力、不循环：两次之后无论结果如何都不再自动触发。
static void GP_scheduleAnimationSettle(UIView *listView) {
    if (!listView) return;
    static BOOL pending = NO;
    if (pending) return;
    pending = YES;
    __weak UIView *weakList = listView;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UIView *dock = weakList;
        if (dock && GP_takeover && !GP_panActive && !GP_dragSessionActive()
            && !GP_anyIconDragging(dock) && !GP_dockIsBusyTransition(dock)) {
            // 动画期间积压的列数/容量变化在这里补做；不能只用旧几何摆位置。
            if (GP_needRelayout) GP_forceRelayout(dock);
            if (!GP_needRelayout) GP_applyPagingFrames(dock, YES);
        }
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        pending = NO;
        UIView *dock = weakList;
        if (dock && GP_takeover && !GP_panActive && !GP_dragSessionActive()
            && !GP_anyIconDragging(dock) && !GP_dockIsBusyTransition(dock)) {
            if (GP_needRelayout) GP_forceRelayout(dock);
            if (!GP_needRelayout) GP_applyPagingFrames(dock, YES);
            // 裁剪只在动画彻底结束后才碰，而且只碰 Dock 列表自己：
            // 转场一开始就关裁剪会把分页里藏着的图标露出来，动画结束再收回 = 闪一下。
            if (!GP_didClip) {
                GP_originalClip = dock.clipsToBounds;
                GP_didClip = YES;
            }
            dock.clipsToBounds = GP_needsContentClip(dock) ? YES : GP_originalClip;
        }
    });
}

static void GP_stopScroll(void) {
    [GP_scrollLink invalidate];
    GP_scrollLink = nil;
}

// 松手后滑到 target：交给 CADisplayLink，每帧收 12%~14%，约 0.3 秒停稳。
static void GP_startScrollTo(UIView *listView, CGFloat target) {
    CGFloat max = GP_maxOffset(listView);
    if (target < 0.0) target = 0.0;
    if (target > max) target = max;
    GP_scrollTarget = target;
    GP_panActive = YES;               // 弹簧期间不许任何人改 bounds
    if (!GP_scrollLink) {
        GP_scrollLink = [CADisplayLink displayLinkWithTarget:[GPDockPanTarget shared]
                                                    selector:@selector(stepScroll:)];
        GP_scrollLink.preferredFramesPerSecond = 0;   // 跟随屏幕刷新率（120Hz 更顺）
        [GP_scrollLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    }
}

// 松手后落到哪儿：按**一个图标间距（pitch）**吸附。
//
// 这是 1.7.27 的手感：可以从第 1 个图标一路平移到最后一个，松手停在最近的整格上，
// 任何 App 都能停在 Dock 最左边 —— 不是"一次翻一整页"。
// 1.7.28 为了做整页翻页把它改成了按页宽取整，用户 2026-12-08 要求改回来：
// 「继续用平移的方法，不用翻页的方法」。
//
// 速度做 0.16 秒投影：快划能多走几格（仍然落在格线上）；
// 首尾按真实内容边界钳制。maxOffset = count×pitch - 页宽，本身是 pitch 的整数倍，
// 所以首尾落点也不会偏离格线。
static CGFloat GP_snapOffset(CGFloat offset, CGFloat velocity, CGFloat step, CGFloat limit) {
    if (step <= 1.0) return MAX(0.0, MIN(offset, limit));
    CGFloat projected = offset + velocity * 0.16;
    CGFloat target = round(projected / step) * step;
    if (target < 0.0) target = 0.0;
    if (target > limit) target = limit;
    return target;
}

static void GP_handleDockPan(UIPanGestureRecognizer *pan) {
    UIView *listView = GP_dockListView;
    if (!listView || GP_pagesTotal <= 1) return;

    CGFloat stride = GP_pageStride(listView);
    if (stride <= 1.0) return;
    UIGestureRecognizerState state = pan.state;

    if (state == UIGestureRecognizerStateBegan) {
        // 1.7.55：把贵的判定全部收到「按下的这一拍」。
        //
        // 旧代码每帧都调 GP_anyIconDragging —— 那是遍历整排图标、对每个
        // 发 isDragging 消息（30~40 次 objc_msgSend + 哈希查找），
        // 在 120Hz 的拖动里全压在主线程。用户说的「跟手发顿、跟不上手指」、
        // 「有时候要滑第二次」都是这笔开销和它带来的判定抖动。
        // 现在按下时算一次，中途只用全局的「拖拽会话」标志（读指针 + 比时间，几乎免费）
        // 复核一次即可。
        GP_panBlocked = (GP_dragSessionActive() || GP_anyIconDragging(listView));
        GP_panMax = GP_maxOffset(listView);
        GP_stopScroll();                            // 接住正在跑的弹簧
        GP_dragOrigin = listView.bounds.origin.x;   // 从当前实际位置起算
        GP_offsetX = GP_dragOrigin;
        GP_offsetValid = YES;
        GP_panActive = !GP_panBlocked;              // 在拖图标：这一拍就交还给系统
        return;
    }
    // 拖拽会话可能在滑动途中才成立（手指先滑、再长按）。
    // 这一步只读一个全局指针，每帧做也没开销。
    if (!GP_panBlocked && GP_dragSessionActive()) {
        GP_panBlocked = YES;
        GP_stopScroll();
        GP_panActive = NO;
        GP_settleOffset(listView);
        return;
    }
    if (GP_panBlocked) return;

    CGFloat max = GP_panMax;
    if (max <= 0.0) max = GP_maxOffset(listView);

    if (state == UIGestureRecognizerStateChanged) {
        // 1.7.50：位移和速度都按**窗口坐标系**取，不能按 listView 自己取。
        //
        // listView 的 bounds.origin 正是我们每帧在改的东西。translationInView:listView
        // 会拿「手指当前点在本视图坐标系里的位置」减起点，而坐标系的原点每帧都在动 ——
        // 于是算出来的 dx 自己吃掉一部分手指位移，手指走 100pt 内容只跟 60pt，
        // 松手时又被弹簧拉回去。表现就是「黏、跟手慢、卡卡的」。
        // 这是滚动容器里用自身坐标系取 pan 位移的经典坑；改用 window 之后
        // 位移变成绝对量，跟手比例恒为 1。
        UIView *reference = listView.window ?: listView;
        CGFloat dx = [pan translationInView:reference].x;
        CGFloat x = GP_rubber(GP_dragOrigin - dx, max);
        GP_offsetX = x;
        GP_setOffset(listView, x);                  // 逐帧跟手
        return;
    }

    if (state == UIGestureRecognizerStateEnded || state == UIGestureRecognizerStateCancelled) {
        // 方向：手指往左划（velocity.x < 0）= 内容往右走 = offset 变大。
        // 同样用窗口坐标系（见上面 Changed 分支的说明）。
        UIView *reference = listView.window ?: listView;
        CGFloat v = -[pan velocityInView:reference].x;
        if (state == UIGestureRecognizerStateCancelled) v = 0.0;
        // 平移：按一个图标间距吸附，落点可以停在任意 App 上（1.7.27 的手感）。
        CGFloat pitch = GP_pitch > 1.0 ? GP_pitch : (stride / 4.0);
        CGFloat target = GP_snapOffset(GP_offsetX, v, pitch, max);
        GP_page = (NSUInteger)llround(target / stride);
        // 结束这一拍重算边界（拖动期间可能刚有图标被系统加/删）。
        GP_panMax = GP_maxOffset(listView);
        GP_startScrollTo(listView, target);
        NSUInteger firstVisible = pitch > 1.0 ? (NSUInteger)llround(target / pitch) : 0;
        gusing_dockpager_log(@"[DockPager] 平移到第 %lu 个图标（偏移 %.1f / %.1f，松手速度 %.0f）",
                             (unsigned long)(firstVisible + 1), target, max, v);
    }
}

// 手势的 target：UIPanGestureRecognizer 只认 target/action，单独拿一个对象接。
@implementation GPDockPanTarget

+ (instancetype)shared {
    static GPDockPanTarget *target;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        target = [[GPDockPanTarget alloc] init];
    });
    return target;
}

- (void)handlePan:(UIPanGestureRecognizer *)pan {
    @try {
        GP_handleDockPan(pan);
    } @catch (__unused NSException *exception) {
    }
}

// 每帧一步：向目标页做指数收敛。用 CADisplayLink 而不是 UIView 动画，
// 是因为中途来了新的拖动可以立刻接管、不会有两个动画互相抢同一个 bounds。
- (void)stepScroll:(CADisplayLink *)link {
    UIView *listView = GP_dockListView;
    // 1.7.55：不再每帧遍历整排图标问 isDragging（那是 30~40 次消息发送 × 120Hz）。
    // 拖拽会话标志在拖图标开始时就会立起来，读它一样准，而且几乎免费。
    if (!listView || GP_pagesTotal <= 1 || GP_dragSessionActive()) {
        GP_stopScroll();
        GP_panActive = NO;
        // 1.7.54：滑到一半图标被拖走了（页数掉回 1）时，这里以前直接 return，
        // bounds 就永远停在旧偏移上 —— 整排左移一格，第一个图标被切掉。
        if (listView) GP_settleOffset(listView);
        return;
    }
    CGFloat t = link.duration;
    if (t <= 0.0 || t > 0.05) t = 1.0 / 60.0;

    CGFloat max = GP_panMax > 0.0 ? GP_panMax : GP_maxOffset(listView);
    GP_scrollTarget = MAX(0.0, MIN(GP_scrollTarget, max));
    CGFloat diff = GP_scrollTarget - GP_offsetX;
    // 每秒收敛到 0.1%：60Hz 下每帧约 11%，120Hz 下约 6%，两者看起来一样。
    CGFloat factor = 1.0 - pow(0.001, t);
    CGFloat x = GP_offsetX + diff * factor;

    if (fabs(GP_scrollTarget - x) < 0.6) x = GP_scrollTarget;
    GP_offsetX = x;
    GP_setOffset(listView, x);

    if (fabs(GP_scrollTarget - x) < 0.01) {
        GP_stopScroll();
        GP_panActive = NO;
        GP_applyPagingFrames(listView, YES);
        if (GP_needRelayout) GP_scheduleRelayout();
        // 弹簧停稳后按新内容再钳一次（期间可能有图标被拖进/拖出）。
        GP_settleOffset(listView);
    }
}

@end

// 手势回调和「是否该由我处理」的判断。只认「横向为主的拖动」，
// 纵向拖动和点击一律放行给系统。
@interface GPDockPanDelegate : NSObject <UIGestureRecognizerDelegate>
@end

@implementation GPDockPanDelegate

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (GP_pagesTotal <= 1) return NO;
    // 1.7.55：这里**不再**遍历整排图标问 isDragging。
    //
    // 手指刚压在 Dock 图标上时，SBIconView 的 isDragging 会短暂为 YES
    // （系统在为「可能要拖图标」做判定）。旧代码据此直接拒绝手势，
    // 第一次滑动就白白吞掉 —— 用户说的「有时候要滑第二次才会开始滑」。
    // 真正在拖图标时，拖拽会话标志（GP_dragSessionActive）会成立、且在
    // Began / 每帧都复核过，翻页会被立刻放弃，不需要在这里抢着拦。
    if (GP_dragSessionActive()) return NO;
    if (![gestureRecognizer isKindOfClass:[UIPanGestureRecognizer class]]) return NO;
    UIPanGestureRecognizer *pan = (UIPanGestureRecognizer *)gestureRecognizer;
    CGPoint moved = [pan translationInView:pan.view];
    // 门槛放低到 2pt：1.7.0 用速度判断，慢速拖动会被判成「不是翻页」直接不响应，
    // 手感上就是「有时候根本拖不动」。
    if (fabs(moved.x) < 2.0) return NO;
    if (fabs(moved.x) < fabs(moved.y)) return NO;   // 偏竖直 → 不是翻页
    return YES;
}

// 不抢别人的触摸：图标的点击、长按菜单、拖拽都照常；
// 但允许和系统手势同时识别，避免「手指压在图标上就滑不动」。
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
       shouldReceiveTouch:(UITouch *)touch {
    return YES;
}

@end

// 需要时挂上/摘下翻页手势（幂等）。
static void GP_updatePanGesture(UIView *dockView) {
    if (!dockView) return;
    BOOL wanted = GP_pagesTotal > 1;
    // 换了 Dock 实例（注销/重启后重建）→ 老手势留在旧视图上，先摘掉重挂。
    if (GP_panRecognizer && GP_panRecognizer.view != dockView) {
        [GP_panRecognizer.view removeGestureRecognizer:GP_panRecognizer];
        GP_panRecognizer = nil;
    }
    if (wanted && !GP_panRecognizer) {
        if (!GP_panDelegate) GP_panDelegate = [[GPDockPanDelegate alloc] init];
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:[GPDockPanTarget shared]
                                                                            action:@selector(handlePan:)];
        pan.delegate = (id<UIGestureRecognizerDelegate>)GP_panDelegate;
        pan.maximumNumberOfTouches = 1;
        pan.cancelsTouchesInView = NO;
        pan.delaysTouchesBegan = NO;
        pan.delaysTouchesEnded = NO;
        [dockView addGestureRecognizer:pan];
        GP_panRecognizer = pan;
        gusing_dockpager_log(@"[DockPager] 翻页手势已挂上（%lu 页）", (unsigned long)GP_pagesTotal);
    } else if (!wanted && GP_panRecognizer) {
        [GP_panRecognizer.view removeGestureRecognizer:GP_panRecognizer];
        GP_panRecognizer = nil;
        GP_stopScroll();
        GP_panActive = NO;
        // 1.7.54：页数掉回 1（图标被拖走）时窗口必须归零，否则整排左移一格。
        if (GP_dockListView) GP_settleOffset(GP_dockListView);
        gusing_dockpager_log(@"[DockPager] 翻页手势已摘下");
    }
}

BOOL gusing_dockpager_native_dock_install(UIView *dockView) {
    if (!GP_installHooks()) return NO;

    // 1.7.39：接管标志提前到这里。
    // 下面的 GP_primeLayoutProvider 会主动向系统 provider 要一次 Dock 布局；
    // 如果还等函数末尾才置位，hook 里的 `!GP_takeover` 会直接放行原生布局，
    // 于是「注销后第一轮布局」永远拿不到我们的几何 —— 那正是错位的起点。
    if (!GP_takeover) {
        GP_takeover = YES;
        // 接管一旦成立就装上写入拦截：从这一刻起，系统每次定位 Dock 图标
        // 都会经过我们，把 x 定稿成格中心。这是「不闪」的唯一可靠做法 ——
        // 事后补坐标永远慢一帧。
        GP_installCenterWriteGuard();
        gusing_dockpager_log(@"[DockPager] 原生 Dock 布局接管已开启");
    }

    if (dockView) {
        UIView *listView = GP_findDockListView(dockView);
        if (listView) GP_dockListView = listView;   // 列数算不准时的兜底数据源
        if (listView) {
            // 页宽只认 Dock 底板的实测可视宽（父视图宽度）。
            //
            // 1.7.2 这里读的是列表视图自己的 bounds.width，结果把自己上一轮写宽的
            // 值读回来当「实测值」—— 图标越多错得越多，最后整排比底板宽 30pt，
            // 左右各溢出一截（2026-11-18 IMG_6183）。底板宽度我们从来没碰过，
            // 只有它是可信的。
            if (GP_refreshVisualWidth(listView)) {
                GP_needRelayout = YES;
                NSUInteger perPage = GP_perPageIcons();
                if (perPage == 0) perPage = GP_nativeColumns > 0 ? GP_nativeColumns : 4;
                GP_pitch = GP_pitchFor(GP_expectedColumns(GP_dockIconCount()), perPage,
                                       GP_pageWidth, GP_pagesTotal);
            }
        }
        if (listView) {
            CGFloat width = GP_pageWidth > 100.0 ? GP_pageWidth : UIScreen.mainScreen.bounds.size.width;

            // 设置里的翻页开关变了 → 立刻重排（不用等系统下一次碰巧布局）。
            BOOL wantedPaging = NO;
            @try {
                wantedPaging = [[GUsingDockPagerConfig gusing_dockpager_shared] gusing_dockpager_paging];
            } @catch (__unused NSException *exception) {
                wantedPaging = GP_pagingOn;
            }
            if (wantedPaging != GP_pagingOn) {
                GP_pagingOn = wantedPaging;
                GP_needRelayout = YES;
                GP_page = 0;
            }

            // 页数自己也算一遍：provider 还没被问到时，手势也要能挂上。
            NSUInteger total = GP_dockIconCount();
            NSUInteger perPage = GP_perPageIcons();
            if (perPage == 0) perPage = GP_nativeColumns > 0 ? GP_nativeColumns : 4;
            // perPage 是硬约束：超过它就必须有第 2 页，和翻页开关无关。
            // 1.7.21~1.7.24 这里写的是「开关关了就不偷偷分页」，结果 8 个图标
            // 挤进一页、GP_pagesTotal=1、GP_maxOffset 恒 0 —— 用户原话「滑动都不行了」。
            if ((GP_pagingOn || GP_perPageIsHardLimit(total, perPage))
                && perPage >= 3 && perPage <= 8 && total > perPage) {
                GP_pagesTotal = (total + perPage - 1) / perPage;
                GP_pitch = width / (CGFloat)perPage;
                if (GP_page >= GP_pagesTotal) GP_page = GP_pagesTotal - 1;
            } else {
                GP_pagesTotal = 1;
                GP_page = 0;
                // 1.7.55：单页按这一排的实际列数均分 —— 5 个就 5 格铺满整条 Dock。
                GP_pitch = GP_pitchFor(GP_expectedColumns(total), perPage, width, 1);
            }
            // 页数/页宽变了 → 当前偏移必须重新钳到范围内，否则窗口会停在空白处
            // （图标全在屏幕外，看起来就是「Dock 空了」）。
            {
                CGFloat stride = GP_pageStride(listView);
                CGFloat maxX = GP_maxOffset(listView);
                GP_scrollTarget = MAX(0.0, MIN(GP_scrollTarget, maxX));
                if (GP_offsetValid) {
                    if (GP_offsetX < 0.0) GP_offsetX = 0.0;
                    if (GP_offsetX > maxX) GP_offsetX = maxX;
                    // 1.7.37：平移模式下按一个图标间距吸附（不是整页），
                    // 这样改设置/改个数之后不会停在两格之间的半格上。
                    CGFloat pitch = GP_pitch > 1.0 ? GP_pitch : (stride / (CGFloat)(perPage > 0 ? perPage : 4));
                    if (GP_pagesTotal > 1 && pitch > 1.0) {
                        CGFloat snapped = round(GP_offsetX / pitch) * pitch;
                        GP_offsetX = MAX(0.0, MIN(snapped, maxX));
                        GP_page = (stride > 1.0) ? (NSUInteger)llround(GP_offsetX / stride) : 0;
                    }
                }
                GP_offsetX = (GP_pagesTotal > 1) ? GP_offsetX : 0.0;
                if (GP_pagesTotal <= 1) GP_offsetValid = NO;
            }

            // 只在「列数真的变了」时重排，平时不碰 —— 否则「重排 → 回调 → 重排」会空转。
            GPDockMetrics metrics = GP_metricsForDock(total, perPage, width);
            if (GP_needRelayout || metrics.columns != GP_appliedCount) {
                GP_needRelayout = NO;
                GP_forceRelayout(listView);
            } else if (GP_pagesTotal > 1) {
                // 没重排也要把图标和显示窗口摆正：系统每次布局都可能用自己的间距重排一遍，
                // 而它的间距口径和我们的「每格 = 页宽/perPage」不一定一致（1.7.20 就是被它
                // 按 81.33 摊开、两边各溢出 20pt）。这里补一次，差异小于 1.5pt 时不会写，
                // 所以正常情况下是零成本。
                //
                // 拖拽会话进行中一律不碰：这一刻系统正在做插入让位/落位动画，
                // 写 center 就是把动画掐断（「放进去错乱一下」）。落位动画本身也由
                // GP_applyPagingFrames 里的逐个图标判断兜住，两重保险。
                GP_applyPagingFrames(listView, GP_dragSessionActive() ? NO : YES);
            }
        }
        GP_updatePanGesture(dockView);
    }
    return YES;
}

// ---------------------------------------------------------------------------
// 1.7.49：首帧前置接管
//
// 用户反馈：打开文件夹已经固定住了，但**注销之后 Dock 还是会错位一下**。
// DockPager(4).log 00:12:08 那一轮把过程拍得很清楚：
//   .152  布局钩子才装上 —— 这已经是 Dock 第一次 layoutSubviews **之后**了；
//   .169  写入拦截第一次干活：系统写的 18 / 116.3 / 314 / 412.7 被改回 43 / 129 / …；
//   .171  又整排重排一次，此时账面图标尺寸还是 0。
// 也就是「先按系统自己的几何排一遍、画到屏幕上，再被我们改回来」——
// 用户看到的就是那一下错位。
//
// 修法：在 Dock 第一次 layoutSubviews 的 %orig **之前**把接管位、写入拦截、
// 页数/间距全部立好，让这一趟布局读到的就是我们的几何。
// 这里只装钩子、记账，不重排、不搬图标、不挂手势：
// 布局正在跑，动视图树只会制造新的错位。
// ---------------------------------------------------------------------------
BOOL gusing_dockpager_native_dock_bootstrap(UIView *dockView) {
    if (GP_bootstrapped) return YES;
    @try {
        // 关掉插件（或不在原生 Dock 模式）时一个字节都不碰。
        // 这个入口挂在 SBDockView 的每一趟布局上，必须自己把门。
        GUsingDockPagerConfig *config = [GUsingDockPagerConfig gusing_dockpager_shared];
        if (![config gusing_dockpager_isEnabled]) return NO;
        if (![config gusing_dockpager_nativeDockMode]) return NO;

        BOOL firstTime = NO;
        if (!GP_takeover) {
            if (!GP_installHooks()) return NO;   // provider 类还没加载：下一趟布局再试
            GP_takeover = YES;
            GP_installCenterWriteGuard();
            firstTime = YES;
        }

        UIView *listView = dockView ? GP_findDockListView(dockView) : nil;
        if (!listView) {
            if (firstTime) {
                gusing_dockpager_log(@"[DockPager] 布局接管已提前就位（Dock 视图还没建出来）");
            }
            return YES;   // 只要接管位立起来就够了，几何等 Dock 出来再算
        }

        GP_dockListView = listView;
        if (GP_refreshVisualWidth(listView)) {
            NSUInteger perPage0 = GP_perPageIcons();
            if (perPage0 == 0) perPage0 = GP_nativeColumns > 0 ? GP_nativeColumns : 4;
            if (perPage0 > 0 && GP_pageWidth > 100.0) {
                GP_pitch = GP_pageWidth / (CGFloat)perPage0;
            }
        }
        CGFloat width = GP_pageWidth > 100.0 ? GP_pageWidth : UIScreen.mainScreen.bounds.size.width;

        BOOL wantedPaging = NO;
        @try {
            wantedPaging = [[GUsingDockPagerConfig gusing_dockpager_shared] gusing_dockpager_paging];
        } @catch (__unused NSException *exception) {
            wantedPaging = GP_pagingOn;
        }
        if (wantedPaging != GP_pagingOn) {
            GP_pagingOn = wantedPaging;
            GP_page = 0;
            GP_offsetX = 0.0;
        }

        NSUInteger total = GP_dockIconCount();
        // 这一拍图标还没进模型（Dock 刚建出来、图标列表还空着）：
        // 不记账、不置位，等下一趟布局再量 —— 否则会把「0 个图标」时的 4 列
        // 当成最终几何锁死。
        if (total == 0) return YES;
        NSUInteger perPage = GP_perPageIcons();
        if (perPage == 0) perPage = GP_nativeColumns > 0 ? GP_nativeColumns : 4;
        if ((GP_pagingOn || GP_perPageIsHardLimit(total, perPage))
            && perPage >= 3 && perPage <= 8 && total > perPage) {
            GP_pagesTotal = (total + perPage - 1) / perPage;
            GP_pitch = width / (CGFloat)perPage;
            if (GP_page >= GP_pagesTotal) GP_page = GP_pagesTotal - 1;
        } else {
            GP_pagesTotal = 1;
            GP_page = 0;
        }
        // 注销后从第 0 页开始；已经在用的会话（用户已经滑过页）不要动。
        if (!GP_offsetValid) {
            GP_scrollTarget = 0.0;
            GP_offsetX = 0.0;
        }

        // 账面几何先记上：写入拦截的格位判断、布局前对账都靠这几个数。
        GPDockMetrics metrics = GP_metricsForDock(total, perPage, width);
        GP_appliedCount = metrics.columns;
        GP_appliedIcon = metrics.icon;
        GP_appliedGap = metrics.gap;
        GP_appliedPaged = metrics.paged;
        GP_appliedPerPage = metrics.perPage;
        GP_pageCount = metrics.pages;
        if (GP_pitch < 20.0 && perPage >= 3 && width > 100.0) {
            GP_pitch = width / (CGFloat)perPage;
        }

        // 列表当前挂着的那份布局就是这一趟要用的：列数应答器装到它的配置上，
        // 并把度量直接写进去 —— 这一趟布局读到的就是我们的列数/内边距/图标尺寸，
        // 不是「先按原生排、下一趟再改」。
        id current = GP_send(listView, @"layout");
        if (current) {
            id configuration = GP_send(current, @"layoutConfiguration");
            if (!configuration) configuration = GP_send(current, @"configuration");
            if (configuration) {
                GP_dockConfiguration = configuration;
                GP_installConfigColumnAnswer(configuration);
                GP_applyMetrics(configuration, &metrics);
            }
            if (!GP_targetLayout) GP_targetLayout = current;
        }

        // provider 还没被我们问过（注销后第一趟通常是系统自己问的，那时钩子还没装）：
        // 主动补一次，让布局对象、页宽、列数应答都进入我们的账本。
        // 只是「要一份布局」，不重排。
        if (!GP_layoutProvider) GP_primeLayoutProvider(listView);

        GP_bootstrapped = YES;
        if (firstTime) {
            gusing_dockpager_log(@"[DockPager] 首帧前置接管：%lu 个图标 → %lu 列 / 图标 %.0f / %lu 页（pitch %.0f）",
                                 (unsigned long)total, (unsigned long)metrics.columns,
                                 metrics.icon, (unsigned long)metrics.pages, GP_pitch);
        }
        return YES;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

void gusing_dockpager_native_dock_relayout(UIView *dockView) {
    if (!GP_takeover) return;
    UIView *listView = dockView ? GP_findDockListView(dockView) : nil;
    if (listView) GP_forceRelayout(listView);
}

void gusing_dockpager_native_dock_set_extra_slots(UIView *dockView, NSUInteger slots) {
    // 1.6.1：这里不再直接改配置。
    //
    // 以前的做法是「现场改一份 configuration 把列数 +slots」，搬完再调 0 —— 但那份配置
    // 是系统共用的，改完既可能污染别的 location，又可能和 provider 缓存的布局对象
    // 打架（视图按 4 列排、模型按 6 格放），桌面就开始乱跳。
    // 现在只记一个数字，由 provider 统一算进列数；模型侧的空位由
    // gusing_dockpager_relaxDockCapacityNow() / syncDockGridSize() 负责。
    GP_cachedCountAt = 0;
    GP_extraSlots = slots > 0 ? GP_dockIconCount() + slots : 0;
    GP_needRelayout = YES;

    UIView *listView = GP_findDockListView(dockView);
    if (!listView) return;
    GP_forceRelayout(listView);
}

void gusing_dockpager_native_dock_teardown(UIView *dockView) {
    BOOL was = GP_takeover;
    GP_takeover = NO;

    UIView *listView = dockView ? GP_findDockListView(dockView) : nil;
    if (GP_pagingActive) {
        GP_pagingActive = NO;
        GP_removeScroll(dockView, listView);
    }
    // 翻页：摘手势、把显示窗口归零、图标位置交给系统重新排。
    GP_pagingOn = NO;
    GP_pagesTotal = 1;
    GP_page = 0;
    GP_pitch = 0;
    GP_stopScroll();
    GP_panActive = NO;
    GP_offsetX = 0;
    GP_offsetValid = NO;
    GP_scrollTarget = 0;
    GP_dragSession = NO;
    GP_reorderCompressed = NO;
    GP_dragSourceView = nil;
    GP_dragCountBefore = 0;
    GP_dragSessionToken++;   // 作废已排队的拖拽轮询/落位回调
    if (listView && GP_didClip) listView.clipsToBounds = GP_originalClip;
    GP_didClip = NO;
    GP_visualWidth = 0;
    GP_pageWidth = 0;
    GP_updatePanGesture(dockView);
    if (listView) {
        CGRect bounds = listView.bounds;
        if (fabs(bounds.origin.x) > 0.5) {
            listView.bounds = CGRectMake(0, 0, bounds.size.width, bounds.size.height);
        }
    }

    GP_extraSlots = 0;
    GP_appliedCount = 0;
    GP_appliedIcon = 0;
    GP_appliedGap = 0;
    GP_appliedPaged = NO;
    GP_appliedPerPage = 0;
    GP_cachedCountAt = 0;
    GP_pageCount = 1;
    GP_dockConfiguration = nil;
    // 丢掉缓存的专用布局对象：下次接管时按新参数重新造一个。
    GP_cachedLayout = nil;
    GP_targetLayout = nil;
    GP_lastSetLayout = nil;
    id provider = GP_layoutProvider;
    if (provider && GP_origProvider && GP_providerSelector && GP_providerLocation) {
        GP_targetLayout = ((id (*)(id, SEL, id))GP_origProvider)(provider, GP_providerSelector, GP_providerLocation);
    }
    GP_cachedLocation = nil;
    GP_cachedSourceLayout = nil;
    GP_cachedColumns = 0;
    GP_cachedIcon = 0;
    GP_cachedInset = 0;
    GP_cachedWidth = 0;
    if (listView) GP_forceRelayout(listView);
    if (was) gusing_dockpager_log(@"[DockPager] 原生 Dock 布局接管已关闭，回到系统原生");
}

NSUInteger gusing_dockpager_native_dock_sync_apps(NSArray<NSString *> *bundleIDs,
                                                  NSArray<NSString *> *removedIDs,
                                                  NSUInteger capacity) {
    NSUInteger moved = 0;
    @try {
        NSArray<NSString *> *current = gusing_dockpager_dockModelBundleIDs();
        NSSet<NSString *> *present = [NSSet setWithArray:current ?: @[]];

        for (NSString *bundleID in removedIDs ?: @[]) {
            if (![present containsObject:bundleID]) continue;
            if (gusing_dockpager_restoreIconToDesktop(bundleID, nil)) moved++;
        }

        NSMutableArray<NSString *> *ordered = [NSMutableArray array];
        for (NSString *bundleID in bundleIDs ?: @[]) {
            if ([ordered containsObject:bundleID]) continue;
            [ordered addObject:bundleID];
        }
        for (NSString *bundleID in ordered) {
            if ([present containsObject:bundleID]) continue;
            if (gusing_dockpager_moveBundleToDock(bundleID)) moved++;
        }
    } @catch (NSException *exception) {
        gusing_dockpager_log(@"[DockPager] 原生 Dock 同步异常 %@: %@", exception.name, exception.reason);
    }
    return moved;
}

#pragma mark - 诊断快照（1.7.44）

// 按模型序把「图标 → 视图」配好对。只读，不改任何东西。
static NSArray<NSArray *> *GP_diagIconPairs(UIView *listView) {
    NSMutableArray<NSArray *> *pairs = [NSMutableArray array];
    if (!listView) return pairs;
    @try {
        id icons = GP_send(listView, @"icons");
        SEL byIcon = NSSelectorFromString(@"iconViewForIcon:");
        if (!icons || ![listView respondsToSelector:byIcon]) return pairs;
        if (![icons respondsToSelector:@selector(count)] ||
            ![icons respondsToSelector:@selector(objectAtIndex:)]) return pairs;
        NSUInteger count = ((NSUInteger (*)(id, SEL))objc_msgSend)(icons, @selector(count));
        for (NSUInteger i = 0; i < count; i++) {
            id icon = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(icons, @selector(objectAtIndex:), i);
            if (!icon) continue;
            id raw = ((id (*)(id, SEL, id))objc_msgSend)(listView, byIcon, icon);
            if (![raw isKindOfClass:[UIView class]]) continue;
            [pairs addObject:@[@(i), raw]];
        }
    } @catch (__unused NSException *exception) {
    }
    return pairs;
}

static const char *GP_yes(BOOL value) {
    return value ? "YES" : "NO";
}

NSString *gusing_dockpager_native_dock_stateReport(void) {
    NSMutableString *text = [NSMutableString string];
    @try {
        [text appendFormat:@"Dock 状态: 接管=%s 翻页几何=%s 翻页开关=%s 拖动=%s 落位窗口=%s 刚放下=%s 排队重排=%s\n",
         GP_yes(GP_takeover), GP_yes(GP_appliedPaged), GP_yes(GP_pagingOn),
         GP_yes(GP_dragSession), GP_yes(GP_inInsertWindow()), GP_yes(GP_justDropped()),
         GP_yes(GP_needRelayout)];
        [text appendFormat:@"几何: pitch=%.1f 页宽=%.1f 列=%lu 图标=%.1f 间距=%.1f 每页=%lu 页数=%lu 偏移=%.1f\n",
         GP_pitch, GP_pageWidth,
         (unsigned long)GP_appliedCount, GP_appliedIcon, GP_appliedGap,
         (unsigned long)GP_appliedPerPage, (unsigned long)GP_pageCount, GP_offsetX];
        [text appendFormat:@"原生: 列=%lu 行=%lu 图标=%.1f  列数应答: 被问 %lu 次，最近 %llu → %llu\n",
         (unsigned long)GP_nativeColumns, (unsigned long)GP_nativeRows, GP_nativeIcon,
         (unsigned long)GP_columnAnswerCalls,
         GP_columnAnswerLastOrig, GP_columnAnswerLastWant];
        [text appendFormat:@"钉格位: %lu 次（多页条带 i×pitch+pitch/2；其中 center 路 %lu 次 / frame 路 %lu 次）\n",
         (unsigned long)GP_stripPins,
         (unsigned long)GP_centerGuardFixes, (unsigned long)GP_frameGuardFixes];
        // 1.7.68：排序让位（0 = 这一拍没有在拖 Dock 图标）
        [text appendFormat:@"排序让位: Dock 内=%s 手指压第 %ld 格 / 源第 %ld 格 / 真实 %lu 个 / 表 %lu 项\n",
         GP_yes(GP_dragDockInternal), (long)(GP_dragWantSlot + 1), (long)(GP_dragSourceReal + 1),
         (unsigned long)GP_dragRealCount, (unsigned long)GP_dragOrderCount];

        UIView *listView = GP_dockListView;
        if (!listView) {
            [text appendString:@"列表: 尚未接管\n"];
            return text;
        }
        [text appendFormat:@"列表: frame=%@ bounds=%@ clips=%s 高=%.1f\n",
         NSStringFromCGRect(listView.frame), NSStringFromCGRect(listView.bounds),
         GP_yes(listView.clipsToBounds), listView.bounds.size.height];

        // 1.7.65：屏幕上的图标比报告里的坐标更挤时，问题一定在这一层以上（容器变换、
        // 多出来的一份列表、或者父视图被缩放）。所以把这条链整段打出来。
        {
            CGAffineTransform listTf = listView.transform;
            UIView *superview = listView.superview;
            [text appendFormat:@"坐标链: 列表tf=(%.3f %.3f %.3f %.3f) 超类=%@\n",
             listTf.a, listTf.b, listTf.c, listTf.d,
             superview ? NSStringFromClass([superview class]) : @"nil"];
            if (superview) {
                CGAffineTransform supTf = superview.transform;
                [text appendFormat:@"        超类frame=%@ bounds=%@ tf=(%.3f %.3f %.3f %.3f)\n",
                 NSStringFromCGRect(superview.frame), NSStringFromCGRect(superview.bounds),
                 supTf.a, supTf.b, supTf.c, supTf.d];
                // Dock 容器里一共有几份「图标列表」—— 多出来一份就是屏幕上两排的来源。
                NSUInteger listCount = 0;
                NSMutableArray<NSString *> *names = [NSMutableArray array];
                for (UIView *child in superview.subviews) {
                    NSString *name = NSStringFromClass([child class]);
                    if ([name containsString:@"IconListView"] || [name containsString:@"IconList"]) {
                        listCount++;
                        [names addObject:[NSString stringWithFormat:@"%@%@", name,
                                          child.hidden ? @"(隐藏)" : @""]];
                    }
                }
                [text appendFormat:@"        同级列表 %lu 份: %@\n",
                 (unsigned long)listCount, [names componentsJoinedByString:@", "]];
            }
            NSMutableSet<NSString *> *superNames = [NSMutableSet set];
            for (NSArray *pair in GP_diagIconPairs(listView)) {
                UIView *view = pair[1];
                CGAffineTransform tf = view.transform;
                NSString *name = view.superview ? NSStringFromClass([view.superview class]) : @"nil";
                if (fabs(tf.a - 1.0) > 0.001 || fabs(tf.d - 1.0) > 0.001 || fabs(tf.b) > 0.001
                    || fabs(tf.c) > 0.001) {
                    [superNames addObject:[NSString stringWithFormat:@"%@ tf=(%.2f %.2f %.2f %.2f)",
                                           name, tf.a, tf.b, tf.c, tf.d]];
                } else {
                    [superNames addObject:name];
                }
            }
            [text appendFormat:@"        图标超类/变换: %@\n",
             [[superNames allObjects] componentsJoinedByString:@" | "]];
        }

        id layout = GP_send(listView, @"layout");
        id configuration = GP_send(layout, @"layoutConfiguration");
        if (!configuration) configuration = GP_send(layout, @"configuration");
        [text appendFormat:@"布局: 类=%@ 配置类=%@\n",
         layout ? NSStringFromClass([layout class]) : @"nil",
         configuration ? NSStringFromClass([configuration class]) : @"nil"];
        if (configuration) {
            [text appendFormat:@"配置: 列=%llu 行=%llu 横列=%llu 横行=%llu 图标=%.1f\n",
             GP_getULong(configuration, @"numberOfPortraitColumns"),
             GP_getULong(configuration, @"numberOfPortraitRows"),
             GP_getULong(configuration, @"numberOfLandscapeColumns"),
             GP_getULong(configuration, @"numberOfLandscapeRows"),
             GP_appliedIcon];
        }

        NSUInteger modelCount = GP_dockIconCount();
        // 1.7.53：这一行专门用来判断「不满一页」走的是哪条路。
        // 每页 6、实际 5 个 → 期望：布局=6 列、居中=是、钉格位不再增长。
        {
            BOOL partial = (GP_pagesTotal <= 1 && GP_appliedPaged
                            && GP_appliedPerPage >= 3 && modelCount < GP_appliedPerPage);
            [text appendFormat:@"单页: 图标 %lu / 每页 %lu → %@（%@）\n",
             (unsigned long)modelCount, (unsigned long)GP_appliedPerPage,
             partial ? @"不满一页" : @"满页或分页",
             partial ? @"交给系统居中，插件不钉 x" : @"按 i×pitch 钉格位"];
        }
        NSArray<NSArray *> *pairs = GP_diagIconPairs(listView);
        // 1.7.45：布局摆的是列表视图的 icons，模型会晚一拍（拖入占位时最明显）。
        // 两行都记下来，下次再看到「模型比列表少」就知道是哪条路径漏了。
        NSUInteger listCount = GP_dockIconCount();
        [text appendFormat:@"图标: 列表 %lu 个 / 模型 %lu 个 / 视图 %lu 个 / 期望列 %lu / 预留格 %lu\n",
         (unsigned long)listCount, (unsigned long)modelCount,
         (unsigned long)GP_dockViewIconCount(),
         (unsigned long)GP_expectedColumns(listCount), (unsigned long)GP_extraSlots];

        CGFloat icon = GP_appliedIcon > 0.5 ? GP_appliedIcon : 60.0;
        for (NSArray *pair in pairs) {
            NSUInteger index = [pair[0] unsignedIntegerValue];
            UIView *view = pair[1];
            CGPoint center = view.center;
            CGSize size = view.bounds.size;
            CGFloat expectX = GP_rowInset(listView) + (CGFloat)index * GP_pitch + GP_pitch * 0.5;
            BOOL dragging = NO;
            if ([view respondsToSelector:NSSelectorFromString(@"isDragging")]) {
                dragging = ((BOOL (*)(id, SEL))objc_msgSend)(view, NSSelectorFromString(@"isDragging"));
            }
            [text appendFormat:@"  #%lu center=(%.1f,%.1f) size=(%.1f,%.1f) 期望x=%.1f Δx=%+.1f 拖动=%s 异常=%s\n",
             (unsigned long)index + 1, center.x, center.y, size.width, size.height,
             expectX, center.x - expectX, GP_yes(dragging),
             GP_yes(fabs(center.y - icon * 0.5) > icon * 0.6)];
        }
    } @catch (__unused NSException *exception) {
        [text appendString:@"（快照异常）\n"];
    }
    return text;
}

NSString *gusing_dockpager_native_dock_iconsCompactLine(void) {
    NSMutableString *text = [NSMutableString string];
    @try {
        UIView *listView = GP_dockListView;
        NSArray<NSArray *> *pairs = GP_diagIconPairs(listView);
        [text appendFormat:@"n=%lu", (unsigned long)pairs.count];
        for (NSArray *pair in pairs) {
            UIView *view = pair[1];
            CGPoint center = view.center;
            [text appendFormat:@" | %.0f,%.0f", center.x, center.y];
        }
    } @catch (__unused NSException *exception) {
        [text appendString:@"n=?"];
    }
    return text;
}

// 只在「没有动画、没有拖拽」的稳定时刻判断。
// 判据刻意写得宽（0.35 个图标高≈21pt），避免把落位动画的中间帧当成错位。
BOOL gusing_dockpager_native_dock_geometryIsOff(NSString **reason) {
    if (!GP_takeover) return NO;
    UIView *listView = GP_dockListView;
    if (!listView) return NO;
    if (GP_panActive || GP_dragSession || GP_inInsertWindow() || GP_justDropped()) return NO;

    NSArray<NSArray *> *pairs = GP_diagIconPairs(listView);
    if (pairs.count == 0) return NO;

    CGFloat icon = GP_appliedIcon > 0.5 ? GP_appliedIcon : 60.0;
    CGFloat height = listView.bounds.size.height;

    // 1) 纵向：以中位数为「第一行」，偏离超过 0.35 个图标高就算折行/掉行。
    NSMutableArray<NSNumber *> *ys = [NSMutableArray array];
    for (NSArray *pair in pairs) {
        CGFloat y = [(UIView *)pair[1] center].y;
        if (isfinite(y)) [ys addObject:@(y)];
    }
    if (ys.count > 0) {
        [ys sortUsingSelector:@selector(compare:)];
        CGFloat median = ys[ys.count / 2].doubleValue;
        for (NSArray *pair in pairs) {
            NSUInteger index = [pair[0] unsignedIntegerValue];
            CGPoint center = [(UIView *)pair[1] center];
            if (!isfinite(center.y)) continue;
            if (fabs(center.y - median) > icon * 0.35) {
                if (reason) *reason = [NSString stringWithFormat:
                    @"纵向错位：第 %lu 个 y=%.1f，行基准 %.1f（图标 %.1f）",
                    (unsigned long)index + 1, center.y, median, icon];
                return YES;
            }
            if (height > 20.0 && (center.y < -1.0 || center.y > height + 1.0)) {
                if (reason) *reason = [NSString stringWithFormat:
                    @"跑出列表：第 %lu 个 y=%.1f，列表高 %.1f",
                    (unsigned long)index + 1, center.y, height];
                return YES;
            }
        }
    }

    // 2) 横向：只在翻页几何下检查（单页均分那套 x 不是 i*pitch）。
    if (GP_appliedPaged && GP_pitch >= 20.0) {
        for (NSArray *pair in pairs) {
            NSUInteger index = [pair[0] unsignedIntegerValue];
            CGPoint center = [(UIView *)pair[1] center];
            if (!isfinite(center.x)) continue;
            CGFloat expect = GP_rowInset(listView) + (CGFloat)index * GP_pitch + GP_pitch * 0.5;
            if (fabs(center.x - expect) > 2.5) {
                if (reason) *reason = [NSString stringWithFormat:
                    @"横向错位：第 %lu 个 x=%.1f，应为 %.1f（pitch %.1f）",
                    (unsigned long)index + 1, center.x, expect, GP_pitch];
                return YES;
            }
        }
    }

    // 3) 账面：期望列数和实际生效列数对不上，也记一笔（下一次布局就可能是折行）。
    NSUInteger modelCount = GP_dockIconCount();
    NSUInteger expected = GP_expectedColumns(modelCount);
    if (expected != GP_appliedCount && modelCount > 0) {
        if (reason) *reason = [NSString stringWithFormat:
            @"列数账面不一致：期望 %lu 列，账面 %lu 列（%lu 个图标）",
            (unsigned long)expected, (unsigned long)GP_appliedCount, (unsigned long)modelCount];
        return YES;
    }
    return NO;
}
