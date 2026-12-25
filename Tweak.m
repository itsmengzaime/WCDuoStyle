#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreImage/CoreImage.h>
#import <objc/message.h>
#import "RuntimeHook.h"
#import "TopInsetMath.h"
#include <stdlib.h>
#include <dlfcn.h>

static const NSInteger WCDFauxGlassTag = 0x57434447; // 'WCDG'

/*
 * 玻璃面整体通透度（全局生效：底栏胶囊、搜索框、导航栏按钮等所有
 * WCDFauxGlassView 面）
 * ---------------------------------------------------------------------
 * WCDFauxGlassOpacity      : 模糊玻璃层整体 alpha，1.0 = 原样不透明
 * WCDFauxTintAlphaDark     : 深色模式染色层 alpha（原 0.34）
 * WCDFauxTintAlphaLight    : 浅色模式染色层 alpha（原 0.46）
 * 当前为「通透」档：壁纸可透出，接近 iOS 原生玻璃。
 * 更淡可下调 WCDFauxGlassOpacity 至 0.55，更实可上调至 0.88。
 */
static const CGFloat WCDFauxGlassOpacity = 0.72;
static const CGFloat WCDFauxTintAlphaDark = 0.24;
static const CGFloat WCDFauxTintAlphaLight = 0.33;

/*
 * 仿 Liquid Glass 拟真层（仅 iOS < 26 走 UIBlurEffect 回退时生效）
 * ---------------------------------------------------------------------
 * 系统 UIGlassEffect 只在 iOS 26+ 存在，低版本无法拿到真实折射，
 * 这里用「模糊层微放大 + 边缘双环 + 顶部镜面高光 + 底部反光 + 边缘色散」
 * 合成近似效果，高光跟随设备倾斜移动（CoreMotion 动态加载，可关）。
 *
 * WCDLiquidRefractionScale    : 模糊层放大倍数，模拟边缘透镜折射，1.0 关闭
 * WCDLiquidDispersionAlpha    : 边缘色散（青/品红）强度
 * WCDLiquidSpecularAlpha      : 顶部镜面高光强度
 * WCDLiquidBottomReflectAlpha : 底部反射光强度
 * WCDLiquidRimAlphaDark/Light : 边缘亮线 alpha（深/浅色）
 * WCDLiquidMotionGlowEnabled  : 高光是否跟随设备倾斜
 */
static const CGFloat WCDLiquidRefractionScale = 1.055;
static const CGFloat WCDLiquidDispersionAlpha = 0.22;
static const CGFloat WCDLiquidSpecularAlpha = 0.40;
static const CGFloat WCDLiquidBottomReflectAlpha = 0.10;
static const CGFloat WCDLiquidRimAlphaDark = 0.26;
static const CGFloat WCDLiquidRimAlphaLight = 0.70;
static const BOOL WCDLiquidMotionGlowEnabled = YES;

/*
 * 聊天页输入栏「真实背板采样」玻璃（仅 iOS < 26 生效）
 * ---------------------------------------------------------------------
 * 微信聊天页的列表停在输入栏上方，输入栏宿主带纯色背景，玻璃只采到
 * 一片纯色，所以看不到「消息文字在玻璃下滑过」的液态玻璃效果。
 * 打开后会：让列表延伸到页面底部（内容可从输入栏后方滑过）、底部 inset
 * 保持覆盖输入栏高度、清掉输入栏链路的不透明背景，并在输入栏上铺一层
 * 通栏矩形玻璃，由 UIVisualEffectView 实时采样下方真实内容。
 *
 * WCDChatTrueGlassEnabled    : 总开关，NO 恢复原来的静态玻璃观感
 * WCDChatGlassTopOverhang    : 玻璃向上超出的高度，盖住列表与输入栏的缝隙
 * WCDChatGlassTintScale      : 通栏玻璃染色强度，越小越透（0 完全不染色）
 */
static const BOOL WCDChatTrueGlassEnabled = YES;
static const CGFloat WCDChatGlassTopOverhang = 12.0;
static const CGFloat WCDChatGlassTintScale = 0.45;
static const BOOL WCDChatDebugLogEnabled=YES;

static void WCDRegisterLiquidGlass(id glass);
static void WCDStartMotionGlow(void);

static inline BOOL WCDIsBelowIOS26(void) {
    return NSProcessInfo.processInfo.operatingSystemVersion.majorVersion < 26;
}

// Visual switches
static IMP WCDOriginalLiquidGlassEnabled;
static IMP WCDOriginalLiquidGlassStateEnabled;
static IMP WCDOriginalCustomTabBarEnabled;
static IMP WCDOriginalLargeNavigationItem;
static IMP WCDOriginalFTSDuoNewStyleEnabled;
static IMP WCDOriginalUsesContactListSearchBarStyle;

// Navigation bar soft-edge backdrop (iOS < 26)
static Class WCDSoftEdgeViewClass;
static SEL WCDBackdropLayerSelector;
static IMP WCDOriginalSoftEdgeInit;
static IMP WCDOriginalSoftEdgeLayout;
static IMP WCDOriginalSoftEdgeRefresh;

// Article bottom glass view (iOS < 26)
static Class WCDBizGlassViewClass;
static SEL WCDBizGlassEffectViewSelector;
static IMP WCDOriginalBizGlassInit;
static IMP WCDOriginalBizGlassLayout;
static IMP WCDOriginalBizGlassSetFrame;

// Glass surfaces & navigation bar items
static Class WCDFallbackContainerClass;
static SEL WCDContentViewsSelector;
static IMP WCDOriginalFallbackLayout;
static IMP WCDOriginalGlassFactory;

static Class WCDBarItemCustomViewClass;
static IMP WCDOriginalBarItemLayout;
static IMP WCDOriginalBarItemDidMove;
static IMP WCDOriginalBarItemIntrinsicSize;
static IMP WCDOriginalBarItemSizeThatFits;

static Class WCDRightTopMenuBtnClass;
static IMP WCDOriginalRightTopMenuLayout;
static IMP WCDOriginalRightTopMenuDidMove;

static Class WCDTabBarClass;
static IMP WCDOriginalTabBarLayout;
static IMP WCDOriginalTabBarSetSelectedItem;
static const NSInteger WCDTabSelectedPillTag = 0x57435450; // 'WCTP'

// Third-party chat input button layout
static Class WCDInputToolViewBarClass;
static Class WCDInputToolViewClass;
static Class WCDDictationIconClass;
static IMP WCDOriginalInputToolBarLayout;
static IMP WCDOriginalNativeGlassLayout;
static IMP WCDOriginalInputToolBarAddSubview;
static IMP WCDOriginalUIButtonSetFrame;
static IMP WCDOriginalDictationSetFrame;
static IMP WCDOriginalLayoutDictationIcon;
static __thread BOOL WCDAdjustingInputButtons;

// Search bar layout
static Class WCDSearchBarClass;
static IMP WCDOriginalSearchBarLayout;
static IMP WCDOriginalAddFriendUpdateSearchBar;
static IMP WCDOriginalWebSearchBarLayout;
static IMP WCDOriginalWebSearchCapsuleEnabled;
static IMP WCDOriginalLegacySearchBarLayout;
static IMP WCDOriginalSearchScreenLayout;
static IMP WCDOriginalSearchLeftItem;
static __thread BOOL WCDMountingSearchNavGlass;
static IMP WCDOriginalBrandSearchHeader;
static IMP WCDOriginalSearchBackdropProgress;
static IMP WCDOriginalAddFriendNavigationColor;
static IMP WCDOriginalAddFriendListColor;


static IMP WCDOriginalContactsImportCellLayout;
static IMP WCDOriginalAddFriendSyncBackground;
static IMP WCDOriginalSidebarPush;
static IMP WCDOriginalSidebarSnapshot;
static IMP WCDOriginalMiniTaskPush;
static IMP WCDOriginalMiniTaskSnapshot;
typedef struct {
    __unsafe_unretained UIImage *page;
    CGRect navigationRect;
    CGRect tabBarRect;
} WCDSidebarCapture;
static __thread WCDSidebarCapture *WCDCurrentSidebarCapture;

// Table cell -text forwarding shim
static IMP WCDOriginalUIViewForwardingTarget;

// Top safe-area layout (iOS < 26)
static Class WCDUiUtil;
static BOOL WCDHasMainWindow;
static __thread void *WCDPageContext;
static __thread BOOL WCDMeasuringStatus;
static IMP WCDOriginalStatus, WCDOriginalContent, WCDOriginalSafeTop;
static IMP WCDOriginalTranslucent, WCDOriginalPageStatus;


// ===== 1.3.7 采样玻璃参数（对齐 Turrit 1.6.3 的 static-glass / LiquidGlass 视觉） =====
static const CGFloat WCDSampleGlassBlurRadius = 2.4;       // 1.3.9：玻璃主体只做极轻模糊，保留文字轮廓
static const CGFloat WCDSampleGlassRefractionScale = 1.045; // 轻微放大模拟折射
static const CGFloat WCDSampleGlassTintAlphaLight = 0.16;  // 1.3.9：拉低白膜，避免糊成一片
static const CGFloat WCDSampleGlassTintAlphaDark = 0.12;
static const CFTimeInterval WCDSampleGlassForceInterval = 0.05;
// 1.3.16：滚动中固定 45ms 刷新，不再让自适应把间隔拉到 160ms。
// 1.3.15 的做法是「采样超 6ms 就降频」，快速滑动时采样图长期停在旧帧，
// 底栏边缘那条位移带里就是一张不动的旧图 —— 用户看到的就是「底栏卡住、边缘有东西卡着不动」。
// 现在滚动期用低分辨率 + 关折射把成本压下来，保证采样始终跟手；停手后再补一张高质量图。
static const CFTimeInterval WCDSampleGlassScrollInterval = 0.075;
// 1.3.16：单张采样图最长边像素上限。静止 640px，滚动中 300px
static const CGFloat WCDGlassMaxSamplePixels = 640.0;
static const CGFloat WCDGlassScrollSamplePixels = 300.0;
// 1.3.16：折射带最多占玻璃短边比例。1.3.15 的 0.60 让 56pt 高的底栏胶囊整条都是位移带，
// 内容既跟不上滚动又被压缩，视觉上就是「边缘卡着一块东西」。收到 0.34 后中部留出清晰区。
static const CGFloat WCDGlassEdgeBandMaxRatio = 0.34;
// 1.3.15：位移场缓存上限，超出则不缓存、放弃本帧折射，避免大图吃内存
static const size_t WCDGlassMaxFieldTexels = 200 * 1024;

// ===== 1.3.9：把玻璃「外部」背景折入 + 内侧压缩折射带 =====
static const CGFloat WCDGlassLensDisplacePt = 22.0;       // 边缘最大位移（pt）
static const CGFloat WCDGlassLensChroma = 0.26;           // 色散强度
static const CGFloat WCDGlassSamplePad = 30.0;            // 采样区向玻璃外扩（pt）
static const CGFloat WCDGlassEdgeWidthPt = 32.0;          // 折射带宽（pt）
static const CGFloat WCDGlassEdgeBrighten = 12.0;         // 折射带边缘提亮（灰度）
static double WCDGlassSampleCost = 0.0;                   // 采样耗时移动平均，用于自适应降频
static const CGFloat WCDGlassCapsuleSideInset = 6.0;      // 胶囊左右内缩
// 1.3.14：采样玻璃效果权重（1.0 为 1.3.9 基准，越大模糊/位移/折射带越重）
static const CGFloat WCDChatGlassEffectWeight = 1.30;   // 聊天输入栏玻璃，滑到边缘时压缩感更明显
static const CGFloat WCDTabGlassEffectWeight = 1.18;    // 底部 TabBar 胶囊
static const CGFloat WCDMenuGlassEffectWeight = 1.16;   // 长按对话记录弹出菜单
static const CGFloat WCDMenuGlassCornerRadius = 13.0;
// 1.3.16：菜单磨砂。1.3.15 的采样图只是 2.4pt*1.3 的轻模糊 + 16% 白膜，
// 清掉菜单自身底色后等于是把背后聊天内容原样透上来（用户看到的「玻璃透出了底色」）。
// 真实系统菜单是厚磨砂：模糊半径放大 3 倍，再叠一层半透明磨砂底，内容只剩色团。
// 1.3.19：菜单外壳彻底去底色（老板要求露出最下方的聊天对话），
// 白字对比不再靠「保留 55% 原灰底」，改由磨砂压暗层承担：暗色模式叠 26% 黑、亮色模式叠 34% 白，
// 底色本身清零，背后聊天内容真实透出来，白字/白图标也还压得住。
static const CGFloat WCDMenuGlassBlurBoost = 0.7;
static const CGFloat WCDMenuGlassFrostLight = 0.34;
static const CGFloat WCDMenuGlassFrostDark = 0.26;
static const CGFloat WCDGlassCapsuleTopOverhang = 5.0;
static const CGFloat WCDGlassCapsuleBottomOverhang = 6.0;
static int WCDSampleGlassOkCount = 0;
static int WCDSampleGlassFailCount = 0;

static CIContext *WCDSampleGlassContext(void) {
    static CIContext *ctx = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        ctx = [CIContext contextWithOptions:nil];
    });
    return ctx;
}

static void WCDChatLog(NSString *line);

// 1.3.8：判断抓图是否基本全透明（drawViewHierarchy 在合成层上常抓到空图）
static BOOL WCDGlassImageLooksEmpty(UIImage *image) {
    CGImageRef cg = image ? image.CGImage : NULL;
    if (!cg) return YES;
    size_t w = CGImageGetWidth(cg);
    size_t h = CGImageGetHeight(cg);
    if (w < 8 || h < 8) return YES;
    unsigned char probe[8 * 8 * 4];
    memset(probe, 0, sizeof(probe));
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(probe, 8, 8, 8, 8 * 4, cs,
                                             kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) return NO;
    CGContextSetInterpolationQuality(ctx, kCGInterpolationLow);
    CGContextDrawImage(ctx, CGRectMake(0, 0, 8, 8), cg);
    CGContextRelease(ctx);
    int opaque = 0;
    for (int i = 3; i < 8 * 8 * 4; i += 4) {
        if (probe[i] > 12) opaque++;
    }
    return opaque < 8;
}

static inline void WCDGlassSampleBilinear(const unsigned char *buf, size_t w, size_t h, size_t rowBytes,
                                          float fx, float fy, unsigned char *out) {
    if (fx < 0.0f) fx = 0.0f;
    if (fy < 0.0f) fy = 0.0f;
    if (fx > (float)(w - 1)) fx = (float)(w - 1);
    if (fy > (float)(h - 1)) fy = (float)(h - 1);
    size_t x0 = (size_t)fx;
    size_t y0 = (size_t)fy;
    size_t x1 = (x0 + 1 < w) ? x0 + 1 : x0;
    size_t y1 = (y0 + 1 < h) ? y0 + 1 : y0;
    float tx = fx - (float)x0;
    float ty = fy - (float)y0;
    const unsigned char *p00 = buf + y0 * rowBytes + x0 * 4;
    const unsigned char *p10 = buf + y0 * rowBytes + x1 * 4;
    const unsigned char *p01 = buf + y1 * rowBytes + x0 * 4;
    const unsigned char *p11 = buf + y1 * rowBytes + x1 * 4;
    for (int c = 0; c < 4; c++) {
        float v0 = p00[c] + (p10[c] - p00[c]) * tx;
        float v1 = p01[c] + (p11[c] - p01[c]) * tx;
        float v = v0 + (v1 - v0) * ty;
        if (v < 0.0f) v = 0.0f;
        if (v > 255.0f) v = 255.0f;
        out[c] = (unsigned char)v;
    }
}

// ===== 1.3.15：折射位移场缓存（多槽） =====
// 位移场只与「图像尺寸 + 玻璃矩形 + 位移强度/带宽」有关，和像素内容无关。
// 旧实现每帧都在主线程逐像素算 sqrtf/powf，是滑动掉帧的主因；
// 这里把 (ux, uy, amp, room, lift) 只算一次，几何不变就直接复用，每帧只剩 3 次双线性取样。
// 用多槽是因为聊天输入栏和底栏会同时滚动采样，单槽会互相顶掉、退化成每帧重建。
typedef struct { float ux, uy, amp, room, lift; } WCDLensTexel;

#define WCDLensFieldSlots 3

typedef struct {
    WCDLensTexel *texels;
    size_t count;
    size_t w, h;
    float gx, gy, gw, gh;
    float strength, edgeW, bright;
    BOOL valid;
} WCDLensFieldSlot;

static WCDLensFieldSlot WCDLensSlots[WCDLensFieldSlots];
static WCDLensTexel *WCDLensFieldActive = NULL;
static uint64_t WCDLensTick = 0;

static BOOL WCDLensFieldMatches(WCDLensFieldSlot *slot, size_t w, size_t h, float gx, float gy,
                               float gw, float gh, float strength, float edgeW, float bright) {
    return slot->valid && slot->texels && slot->w == w && slot->h == h &&
           slot->gx == gx && slot->gy == gy && slot->gw == gw && slot->gh == gh &&
           slot->strength == strength && slot->edgeW == edgeW && slot->bright == bright;
}

// 返回可用的位移场；几何不变时 0 成本复用
static WCDLensTexel *WCDLensFieldFor(size_t w, size_t h, float gx, float gy, float gw, float gh,
                                     float strength, float edgeW, float bright) {
    WCDLensFieldActive = NULL;
    if (w == 0 || h == 0) return NULL;
    size_t count = w * h;
    if (count > WCDGlassMaxFieldTexels) return NULL;
    WCDLensTick++;
    WCDLensFieldSlot *target = NULL;
    for (int i = 0; i < WCDLensFieldSlots; i++) {
        if (WCDLensFieldMatches(&WCDLensSlots[i], w, h, gx, gy, gw, gh, strength, edgeW, bright)) {
            WCDLensFieldActive = WCDLensSlots[i].texels;
            return WCDLensFieldActive;
        }
    }
    // 找空槽，没有就占第一个（几何切换不频繁，命中率靠多槽保证）
    for (int i = 0; i < WCDLensFieldSlots; i++) {
        if (!WCDLensSlots[i].valid) {
            target = &WCDLensSlots[i];
            break;
        }
    }
    if (!target) target = &WCDLensSlots[(WCDLensTick / 17) % WCDLensFieldSlots];
    if (!target->texels || target->count < count) {
        WCDLensTexel *buf = (WCDLensTexel *)realloc(target->texels, count * sizeof(WCDLensTexel));
        if (!buf) {
            target->valid = NO;
            return NULL;
        }
        target->texels = buf;
        target->count = count;
    }
    float radius = gh * 0.5f;
    float halfH = gy + radius;
    float ax0 = gx + radius;
    float ax1 = gx + gw - radius;
    if (ax1 < ax0) {
        ax0 = ax1 = gx + gw * 0.5f;
    }
    WCDLensTexel *field = target->texels;
    for (size_t y = 0; y < h; y++) {
        float py = (float)y + 0.5f;
        float dyc = py - halfH;
        WCDLensTexel *fieldRow = field + y * w;
        for (size_t x = 0; x < w; x++) {
            WCDLensTexel *texel = fieldRow + x;
            texel->ux = 0.0f;
            texel->uy = 0.0f;
            texel->amp = 0.0f;
            texel->room = 0.0f;
            texel->lift = 0.0f;
            float pxc = (float)x + 0.5f;
            float qx = pxc;
            if (qx < ax0) qx = ax0;
            if (qx > ax1) qx = ax1;
            float dxc = pxc - qx;
            float dist = sqrtf(dxc * dxc + dyc * dyc);
            float depth = radius - dist;
            if (depth <= 0.0f || depth >= edgeW) continue;
            float t = 1.0f - depth / edgeW;
            if (t < 0.0f) t = 0.0f;
            if (t > 1.0f) t = 1.0f;
            float amp = strength * powf(t, 2.2f);
            float ux = 0.0f;
            float uy = 0.0f;
            if (dist > 0.001f) {
                ux = dxc / dist;
                uy = dyc / dist;
            }
            float room = 1.0e9f;
            if (ux > 0.0001f) {
                room = MIN(room, ((float)w - 1.0f - pxc) / ux);
            } else if (ux < -0.0001f) {
                room = MIN(room, pxc / -ux);
            }
            if (uy > 0.0001f) {
                room = MIN(room, ((float)h - 1.0f - py) / uy);
            } else if (uy < -0.0001f) {
                room = MIN(room, py / -uy);
            }
            if (room < 0.0f) room = 0.0f;
            if (amp > room) amp = room;
            texel->ux = ux;
            texel->uy = uy;
            texel->amp = amp;
            texel->room = room;
            texel->lift = bright * t * t;
        }
    }
    target->w = w;
    target->h = h;
    target->gx = gx;
    target->gy = gy;
    target->gw = gw;
    target->gh = gh;
    target->strength = strength;
    target->edgeW = edgeW;
    target->bright = bright;
    target->valid = YES;
    WCDLensFieldActive = field;
    return field;
}

// 1.3.8：胶囊距离场驱动的位移折射（对应 Turrit 的 displacementMap / liquidGlassRadialKernel）
// 边缘位移最大、中心为 0；R/B 通道位移量不同以产生轻微色散
static UIImage *WCDGlassLensDisplaceImage(UIImage *src, CGRect glassRect, CGFloat strengthPt,
                                         CGFloat chroma, CGFloat edgeWidthPt) {
    CGImageRef cg = src ? src.CGImage : NULL;
    if (!cg) return src;
    size_t w = CGImageGetWidth(cg);
    size_t h = CGImageGetHeight(cg);
    if (w < 24 || h < 12) return src;
    CGFloat imgScale = src.scale > 0.0 ? src.scale : 2.0;
    float strength = (float)(strengthPt * imgScale);
    if (strength < 1.0f) return src;

    size_t rowBytes = w * 4;
    unsigned char *srcBuf = calloc(h, rowBytes);
    unsigned char *dstBuf = calloc(h, rowBytes);
    if (!srcBuf || !dstBuf) {
        free(srcBuf);
        free(dstBuf);
        return src;
    }
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef srcCtx = CGBitmapContextCreate(srcBuf, w, h, 8, rowBytes, cs,
                                                kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    if (!srcCtx) {
        CGColorSpaceRelease(cs);
        free(srcBuf);
        free(dstBuf);
        return src;
    }
    CGContextSetBlendMode(srcCtx, kCGBlendModeCopy);
    CGContextDrawImage(srcCtx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h), cg);

    // 1.3.9：玻璃本体在图像中的像素矩形（图像是向外扩过的采样区，玻璃并不贴图边）
    float gx = (float)(glassRect.origin.x * imgScale);
    float gy = (float)(glassRect.origin.y * imgScale);
    float gw = (float)(glassRect.size.width * imgScale);
    float gh = (float)(glassRect.size.height * imgScale);
    if (gw < 8.0f || gh < 8.0f || gw > (float)w + 4.0f || gh > (float)h + 4.0f) {
        gx = 0.0f;
        gy = 0.0f;
        gw = (float)w;
        gh = (float)h;
    }
    float radius = gh * 0.5f;
    float halfH = gy + radius;
    float ax0 = gx + radius;
    float ax1 = gx + gw - radius;
    if (ax1 < ax0) {
        ax0 = ax1 = gx + gw * 0.5f;
    }
    float edgeW = (float)(edgeWidthPt * imgScale);
    // 折射带只占半径的 62%，中部必须留出足够「不位移」的清晰区，否则又变回均匀扭曲
    if (edgeW > radius * 0.62f) edgeW = radius * 0.62f;
    if (edgeW < 3.0f) edgeW = 3.0f;
    float chromaF = (float)MAX(0.0, MIN(0.6, chroma));
    float bright = (float)WCDGlassEdgeBrighten;
    unsigned char px[3][4];

    // 1.3.15：几何不变时直接复用位移场，不再每帧逐像素重算
    if (!WCDLensFieldFor(w, h, gx, gy, gw, gh, strength, edgeW, bright)) {
        CGColorSpaceRelease(cs);
        CGContextRelease(srcCtx);
        free(srcBuf);
        free(dstBuf);
        return src;
    }
    for (size_t y = 0; y < h; y++) {
        float py = (float)y + 0.5f;
        unsigned char *row = dstBuf + y * rowBytes;
        const unsigned char *srcRow = srcBuf + y * rowBytes;
        const WCDLensTexel *fieldRow = WCDLensFieldActive + y * w;
        for (size_t x = 0; x < w; x++) {
            const WCDLensTexel *texel = fieldRow + x;
            unsigned char *dst = row + x * 4;
            // 玻璃外部与中部：原样保留，中部不位移
            if (texel->amp <= 0.0f) {
                memcpy(dst, srcRow + x * 4, 4);
                continue;
            }
            float ux = texel->ux;
            float uy = texel->uy;
            // 三通道位移量不同 → 边缘色散
            float amps[3] = {texel->amp * (1.0f + chromaF), texel->amp,
                             texel->amp * (1.0f - chromaF)};
            for (int c = 0; c < 3; c++) {
                float a = amps[c];
                if (a > texel->room) a = texel->room;
                // 朝玻璃外侧取样，边缘才会呈现被压缩的背景带
                float sx = (float)x + ux * a;
                float sy = py + uy * a - 0.5f;
                WCDGlassSampleBilinear(srcBuf, w, h, rowBytes, sx, sy, px[c]);
            }
            float lift = texel->lift;
            float v0 = (float)px[0][0] + lift;
            float v1 = (float)px[1][1] + lift;
            float v2 = (float)px[2][2] + lift;
            dst[0] = (unsigned char)(v0 > 255.0f ? 255.0f : v0);
            dst[1] = (unsigned char)(v1 > 255.0f ? 255.0f : v1);
            dst[2] = (unsigned char)(v2 > 255.0f ? 255.0f : v2);
            // alpha 取绿色通道的采样 alpha，保持 premultiplied 一致，避免边缘出现亮/暗描边
            dst[3] = px[1][3];
        }
    }

    CGContextRef dstCtx = CGBitmapContextCreate(dstBuf, w, h, 8, rowBytes, cs,
                                                kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    CGImageRef outRef = dstCtx ? CGBitmapContextCreateImage(dstCtx) : NULL;
    if (dstCtx) CGContextRelease(dstCtx);
    CGContextRelease(srcCtx);
    free(srcBuf);
    free(dstBuf);
    if (!outRef) return src;
    UIImage *out = [UIImage imageWithCGImage:outRef scale:imgScale orientation:UIImageOrientationUp];
    CGImageRelease(outRef);
    return out ?: src;
}

// 从视图层级里把矩形区域抓成图，做高斯模糊 + 位移折射后返回；hideView 抓图期间临时隐藏，避免自采样。
static UIImage *WCDCaptureSampleGlassImage(UIView *source, UIView *hideView, CGRect rectInSource,
                                           CGRect glassRectInSource, CGFloat weight,
                                           CGFloat maxPixels, BOOL lensEnabled, CGFloat blurBoost) {
    if (!source || CGRectIsEmpty(rectInSource)) return nil;
    CGRect bounds = source.bounds;
    if (CGRectIsEmpty(bounds)) return nil;
    CGRect crop = CGRectIntersection(rectInSource, bounds);
    if (CGRectIsNull(crop) || crop.size.width < 4.0 || crop.size.height < 4.0) return nil;

    CGFloat scale = MIN(UIScreen.mainScreen.scale, 2.0);
    // 1.3.16：像素上限由调用方给（滚动中 300px / 静止 640px），宽高任一超限等比降 scale
    if (!(maxPixels > 40.0)) maxPixels = WCDGlassMaxSamplePixels;
    if (crop.size.width > 1.0 && crop.size.height > 1.0) {
        CGFloat capScale = maxPixels / MAX(crop.size.width, crop.size.height);
        if (capScale < scale) scale = capScale;
    }
    if (scale < 0.9) scale = 0.9;
    if (!(weight > 0.01)) weight = 1.0;
    weight = MAX(0.4, MIN(2.0, weight));
    if (!(blurBoost > 0.05)) blurBoost = 1.0;
    BOOL oldHidden = hideView ? hideView.hidden : NO;
    if (hideView) hideView.hidden = YES;
    UIImage *full = nil;
    @try {
        // 1.3.9：只光栅化 crop 区域（旧的整表渲染是均匀卡顿的根源之一，列表 bounds 往往几千 pt 高）
        UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
        format.scale = scale;
        format.opaque = NO;
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithBounds:crop format:format];
        full = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
            CGContextTranslateCTM(context.CGContext, -crop.origin.x, -crop.origin.y);
            // 1.3.18：只光栅化 crop 那一小块。旧代码虽然只保留 crop 结果，但每次都把整个 window 重绘一遍，
            // 好友列表这种整屏滚动时就成了稳定掉帧的来源。
            [source drawViewHierarchyInRect:crop afterScreenUpdates:NO];
        }];
        if (WCDGlassImageLooksEmpty(full)) full = nil;
        if (!full) {
            // drawViewHierarchy 在合成层上可能返回空图，退回 layer 直接渲染
            full = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
                CGContextTranslateCTM(context.CGContext, -crop.origin.x, -crop.origin.y);
                [source.layer renderInContext:context.CGContext];
            }];
            if (WCDGlassImageLooksEmpty(full)) full = nil;
        }
    } @catch (NSException *exception) {
        full = nil;
    } @finally {
        if (hideView) hideView.hidden = oldHidden;
    }
    if (!full || !full.CGImage) {
        WCDSampleGlassFailCount++;
        WCDChatLog([NSString stringWithFormat:@"sample fail count=%d cls=%@ bounds=%.0fx%.0f",
                    WCDSampleGlassFailCount, NSStringFromClass(source.class),
                    bounds.size.width, bounds.size.height]);
        return nil;
    }

    // 图像本身已是 crop 区域，无需再偏移裁剪
    size_t fullW = CGImageGetWidth(full.CGImage);
    size_t fullH = CGImageGetHeight(full.CGImage);
    CGRect pxRect = CGRectMake(0, 0, MIN((CGFloat)fullW, crop.size.width * scale),
                               MIN((CGFloat)fullH, crop.size.height * scale));
    CGImageRef sub = pxRect.size.width >= crop.size.width * scale - 1.0 &&
                     pxRect.size.height >= crop.size.height * scale - 1.0
        ? CGImageCreateWithImageInRect(full.CGImage, pxRect)
        : CGImageRetain(full.CGImage);
    if (!sub) return nil;
    CIImage *ci = [CIImage imageWithCGImage:sub];
    CGImageRelease(sub);
    if (!ci) return nil;

    CIImage *clamped = [ci imageByClampingToExtent];
    CIFilter *blur = [CIFilter filterWithName:@"CIGaussianBlur"];
    if (!blur) return full;
    [blur setValue:clamped forKey:kCIInputImageKey];
    [blur setValue:@(WCDSampleGlassBlurRadius * weight * blurBoost * scale) forKey:kCIInputRadiusKey];
    CIImage *blurred = blur.outputImage;
    if (!blurred) return full;
    CIImage *cropped = [blurred imageByCroppingToRect:ci.extent];

    CGImageRef outRef = [WCDSampleGlassContext() createCGImage:cropped fromRect:ci.extent];
    if (!outRef) return full;
    UIImage *image = [UIImage imageWithCGImage:outRef scale:scale orientation:UIImageOrientationUp];
    CGImageRelease(outRef);
    if (!image) return full;

    // 1.3.9：把玻璃矩形换算到裁剪图像坐标系，位移以玻璃真实边缘为基准
    CGRect glassInImage = CGRectOffset(glassRectInSource, -crop.origin.x, -crop.origin.y);
    // 1.3.14: per-glass weight scales displacement / chroma / edge band
    // 1.3.15：带宽与色散只做轻度放大 —— 它们的成本是直接叠在逐像素位移上的
    // 1.3.16：滚动中不跑折射。位移带里装的是「采样那一刻」的内容，滚动越快越像一块贴死不动的旧图，
    // 停手后再由 settle 重采样补回高质量折射，两边都不牺牲。
    if (!lensEnabled) {
        WCDSampleGlassOkCount++;
        if (WCDSampleGlassOkCount % 120 == 0) {
            WCDChatLog([NSString stringWithFormat:@"sample ok(no-lens) count=%d crop=%.0fx%.0f scale=%.1f",
                        WCDSampleGlassOkCount, crop.size.width, crop.size.height, scale]);
        }
        return image;
    }
    CGFloat edgeW = WCDGlassEdgeWidthPt * (1.0 + (weight - 1.0) * 0.55);
    CGFloat edgeCap = MIN(CGRectGetWidth(glassInImage), CGRectGetHeight(glassInImage)) * WCDGlassEdgeBandMaxRatio;
    if (edgeCap > 1.0 && edgeW > edgeCap) edgeW = edgeCap;
    CGFloat chroma = MIN(0.42, WCDGlassLensChroma * (1.0 + (weight - 1.0) * 0.45));
    UIImage *lens = WCDGlassLensDisplaceImage(image, glassInImage,
                                              WCDGlassLensDisplacePt * MIN(1.35, weight),
                                              chroma, edgeW);
    WCDSampleGlassOkCount++;
    if (WCDSampleGlassOkCount <= 3 || WCDSampleGlassOkCount % 60 == 0) {
        WCDChatLog([NSString stringWithFormat:@"sample ok count=%d crop=%.0fx%.0f scale=%.1f",
                    WCDSampleGlassOkCount, crop.size.width, crop.size.height, scale]);
    }
    return lens ?: image;
}

#pragma mark - Glass Surface


@interface WCDFauxGlassView : UIView
@property (nonatomic, strong) UIView *clipView;
@property (nonatomic, strong) UIVisualEffectView *blurView;
@property (nonatomic, strong) UIView *tintOverlay;
@property (nonatomic, strong) CAShapeLayer *borderLayer;
@property (nonatomic, strong) CAGradientLayer *specularLayer;
@property (nonatomic, strong) CAGradientLayer *bottomReflectLayer;
@property (nonatomic, strong) CAGradientLayer *dispersionLayer;
@property (nonatomic, strong) CAShapeLayer *dispersionMaskLayer;
@property (nonatomic, assign) CGFloat glassCornerRadius;
@property (nonatomic, assign) BOOL usesNativeGlassEffect;
@property (nonatomic, assign) BOOL glassSquareCorners;
@property (nonatomic, assign) CGFloat glassTintScale;
// 1.3.15：外部需要知道这块玻璃到底抓到了真实采样图没有（菜单据此决定能否清掉系统底色）
- (BOOL)glassHasSampledImage;
@property (nonatomic, assign) BOOL glassFullBlur;
// 1.3.16：采样图模糊倍数（菜单要厚磨砂，输入栏/底栏保持 1.0）
@property (nonatomic, assign) CGFloat glassBlurBoost;
// 1.3.16：采样图之上的半透明磨砂底（0 = 关闭）。菜单靠它压住背后内容，避免「玻璃透出底色」
@property (nonatomic, assign) CGFloat glassFrost;
// 1.3.17：采样图白膜的额外缩放（菜单要比输入栏更透，才真能透出后面聊天界面）
@property (nonatomic, assign) CGFloat glassSampleTintScale;
@property (nonatomic, strong) UIView *frostView;
// 1.3.16：滚动停止后补一次高质量采样用的计时令牌
@property (nonatomic, assign) NSUInteger settleToken;
// 1.3.13：导航按钮等小控件上的玻璃不投阴影，避免看起来像一块灰色底板
@property (nonatomic, assign) BOOL glassSuppressesShadow;
// 1.3.7 采样玻璃
@property (nonatomic, strong) UIImageView *sampleView;
@property (nonatomic, strong) UIView *sampleTintView;
@property (nonatomic, assign) BOOL usesSampledBackdrop;
@property (nonatomic, weak) UIView *backdropRoot;
@property (nonatomic, weak) UIScrollView *backdropScroll;
@property (nonatomic, assign) CGRect backdropRectInRoot;
@property (nonatomic, assign) CFTimeInterval lastSampleTime;
@property (nonatomic, assign) BOOL samplingBackdrop;
@property (nonatomic, assign) CGRect sampleFrameInGlass;
@property (nonatomic, assign) CGRect backdropGlassRectInSource;
@property (nonatomic, assign) CGFloat backdropInset;
// 1.3.14：每块采样玻璃的效果权重（1.0 为输入栏基准，>1 更重，边缘折射带更宽更明显）
@property (nonatomic, assign) CGFloat glassEffectWeight;
- (void)updateGlassAppearance;
- (void)applyMotionTiltX:(CGFloat)tiltX tiltY:(CGFloat)tiltY;
- (void)attachBackdropRoot:(UIView *)root scroll:(UIScrollView *)scroll rectInRoot:(CGRect)rect inset:(CGFloat)inset;
- (void)refreshSampledBackdropForced:(BOOL)forced;
- (void)scheduleSettleSample;
- (BOOL)backdropIsScrolling;
@end

@implementation WCDFauxGlassView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.tag = WCDFauxGlassTag;
        self.userInteractionEnabled = NO;
        self.backgroundColor = UIColor.clearColor;
        self.clipsToBounds = NO;
        _glassTintScale = 1.0;
        _glassEffectWeight = 1.0;
        _glassBlurBoost = 1.0;
        _glassFrost = 0.0;
        _glassSampleTintScale = 1.0;

        UIVisualEffect *effect = nil;
        if (!WCDIsBelowIOS26()) {
            Class nativeGlassCls = NSClassFromString(@"UIGlassEffect");
            if (nativeGlassCls) {
                SEL factory = sel_registerName("effectWithStyle:");
                id nativeGlass = [nativeGlassCls respondsToSelector:factory]
                    ? ((id (*)(id, SEL, NSInteger))objc_msgSend)(nativeGlassCls, factory, 0)
                    : nil;
                if ([nativeGlass isKindOfClass:UIVisualEffect.class]) {
                    effect = (UIVisualEffect *)nativeGlass;
                    _usesNativeGlassEffect = YES;
                }
            }
        }
        if (!effect) {
            effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial];
        }

        _clipView = [[UIView alloc] initWithFrame:CGRectZero];
        _clipView.userInteractionEnabled = NO;
        _clipView.backgroundColor = UIColor.clearColor;
        _clipView.clipsToBounds = YES;
        _clipView.layer.cornerCurve = kCACornerCurveContinuous;
        [self addSubview:_clipView];

        _blurView = [[UIVisualEffectView alloc] initWithEffect:effect];
        _blurView.userInteractionEnabled = NO;
        _blurView.clipsToBounds = YES;
        _blurView.alpha = WCDFauxGlassOpacity;
        _blurView.layer.cornerCurve = kCACornerCurveContinuous;
        [_clipView addSubview:_blurView];

        // 1.3.7：采样玻璃层（真实抓取下层内容 + 高斯模糊），替代系统 UIVisualEffectView 的失效模糊
        _sampleView = [[UIImageView alloc] initWithFrame:CGRectZero];
        _sampleView.userInteractionEnabled = NO;
        _sampleView.contentMode = UIViewContentModeScaleToFill;
        _sampleView.clipsToBounds = YES;
        _sampleView.hidden = YES;
        _sampleView.layer.cornerCurve = kCACornerCurveContinuous;
        [_clipView insertSubview:_sampleView aboveSubview:_blurView];

        _sampleTintView = [[UIView alloc] initWithFrame:CGRectZero];
        _sampleTintView.userInteractionEnabled = NO;
        _sampleTintView.backgroundColor = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
            if (tc.userInterfaceStyle == UIUserInterfaceStyleDark) {
                return [UIColor colorWithWhite:0.10 alpha:WCDSampleGlassTintAlphaDark];
            }
            return [UIColor colorWithWhite:0.96 alpha:WCDSampleGlassTintAlphaLight];
        }];
        _sampleTintView.layer.cornerCurve = kCACornerCurveContinuous;
        _sampleTintView.hidden = YES;
        [_clipView insertSubview:_sampleTintView aboveSubview:_sampleView];

        // 1.3.16：菜单专用磨砂底。压在采样图之上，让「透出来的内容」只剩色团没有可辨认的文字
        _frostView = [[UIView alloc] initWithFrame:CGRectZero];
        _frostView.userInteractionEnabled = NO;
        // 1.3.19：磨砂层从「浅白 6%」改成真正的压暗/压亮层 —— 底色清零后靠它给白字撑对比
        _frostView.backgroundColor = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
            if (tc.userInterfaceStyle == UIUserInterfaceStyleDark) {
                return [UIColor colorWithWhite:0.0 alpha:1.0];
            }
            return [UIColor colorWithWhite:0.88 alpha:1.0];
        }];
        _frostView.layer.cornerCurve = kCACornerCurveContinuous;
        _frostView.hidden = YES;
        [_clipView insertSubview:_frostView aboveSubview:_sampleTintView];

        if (!_usesNativeGlassEffect) {
            _tintOverlay = [[UIView alloc] initWithFrame:CGRectZero];
            _tintOverlay.userInteractionEnabled = NO;
            _tintOverlay.backgroundColor = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
                if (tc.userInterfaceStyle == UIUserInterfaceStyleDark) {
                    return [UIColor colorWithWhite:0.18 alpha:WCDFauxTintAlphaDark];
                }
                return [UIColor colorWithWhite:1.0 alpha:WCDFauxTintAlphaLight];
            }];
            [_blurView.contentView addSubview:_tintOverlay];

            _borderLayer = [CAShapeLayer layer];
            _borderLayer.fillColor = UIColor.clearColor.CGColor;
            [self.layer addSublayer:_borderLayer];

            // 顶部镜面高光：模拟光源在玻璃上表面的反射带走
            _specularLayer = [CAGradientLayer layer];
            _specularLayer.colors = @[
                (id)[UIColor colorWithWhite:1.0 alpha:WCDLiquidSpecularAlpha].CGColor,
                (id)[UIColor colorWithWhite:1.0 alpha:WCDLiquidSpecularAlpha * 0.32].CGColor,
                (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor
            ];
            _specularLayer.locations = @[@0.0, @0.19, @0.58];
            _specularLayer.startPoint = CGPointMake(0.14, 0.0);
            _specularLayer.endPoint = CGPointMake(0.86, 0.92);
            [_clipView.layer addSublayer:_specularLayer];

            // 底部反射光：模拟玻璃厚度的内反射
            _bottomReflectLayer = [CAGradientLayer layer];
            _bottomReflectLayer.colors = @[
                (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
                (id)[UIColor colorWithWhite:1.0 alpha:WCDLiquidBottomReflectAlpha].CGColor
            ];
            _bottomReflectLayer.locations = @[@0.0, @1.0];
            _bottomReflectLayer.startPoint = CGPointMake(0.5, 0.62);
            _bottomReflectLayer.endPoint = CGPointMake(0.5, 1.0);
            [_clipView.layer addSublayer:_bottomReflectLayer];

            // 边缘色散：青/品红微光，模拟折射时的分光
            _dispersionLayer = [CAGradientLayer layer];
            _dispersionLayer.colors = @[
                (id)[UIColor colorWithRed:0.35 green:0.86 blue:1.0 alpha:WCDLiquidDispersionAlpha].CGColor,
                (id)[UIColor colorWithRed:1.0 green:1.0 blue:1.0 alpha:0.0].CGColor,
                (id)[UIColor colorWithRed:1.0 green:0.55 blue:0.92 alpha:WCDLiquidDispersionAlpha].CGColor
            ];
            _dispersionLayer.locations = @[@0.0, @0.5, @1.0];
            _dispersionLayer.startPoint = CGPointMake(0.0, 0.1);
            _dispersionLayer.endPoint = CGPointMake(1.0, 0.9);

            _dispersionMaskLayer = [CAShapeLayer layer];
            _dispersionMaskLayer.fillColor = UIColor.clearColor.CGColor;
            _dispersionMaskLayer.strokeColor = UIColor.blackColor.CGColor;
            _dispersionMaskLayer.lineWidth = 3.5;
            _dispersionLayer.mask = _dispersionMaskLayer;
            [_clipView.layer addSublayer:_dispersionLayer];
        }

        [self updateGlassAppearance];
        WCDRegisterLiquidGlass(self);
        WCDStartMotionGlow();
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect bounds = self.bounds;
    if (CGRectIsEmpty(bounds)) return;

    // 通栏玻璃板用直角；其余场景沿用圆角/胶囊
    CGFloat radius = 0.0;
    if (self.glassSquareCorners) {
        radius = 0.0;
    } else if (self.glassCornerRadius > 0.0) {
        radius = MIN(self.glassCornerRadius, MIN(bounds.size.width, bounds.size.height) * 0.5);
    } else {
        radius = MIN(bounds.size.width, bounds.size.height) * 0.5;
    }

    _clipView.frame = bounds;
    if (_sampleView) {
        // 1.3.8：采样图按实际可采区域贴合，避免越界裁剪后被拉伸失真
        CGRect sampleFrame = self.sampleFrameInGlass;
        if (sampleFrame.size.width < 2.0 || sampleFrame.size.height < 2.0) sampleFrame = bounds;
        _sampleView.transform = CGAffineTransformIdentity;
        _sampleView.frame = sampleFrame;
        // 1.3.10：采样图自身也跟随胶囊圆角裁切，双重保险，杜绝方角/方形阴影边缘
        _sampleView.layer.cornerRadius = radius;
        _sampleView.clipsToBounds = YES;
        _sampleTintView.frame = bounds;
        _sampleTintView.layer.cornerRadius = radius;
        BOOL sampled = self.usesSampledBackdrop && _sampleView.image != nil;
        _sampleView.hidden = !sampled;
        _sampleTintView.hidden = !sampled;
        _sampleTintView.alpha = MAX(0.0, MIN(1.0, _glassSampleTintScale));
        if (_frostView) {
            _frostView.frame = bounds;
            _frostView.layer.cornerRadius = radius;
            _frostView.alpha = MAX(0.0, MIN(1.0, _glassFrost));
            // 1.3.19：磨砂层现在是菜单白字唯一的对比来源，不能再绑「采样成功」——
            // 首帧采样抓空时它必须已经在位，否则底色一清就是白字压在原始聊天内容上，直接看不见
            _frostView.hidden = !(_glassFrost > 0.01);
        }
    }
    if (_clipView.layer.cornerRadius != radius) {
        _clipView.layer.cornerRadius = radius;
    }

    BOOL sampledNow = self.usesSampledBackdrop && _sampleView.image != nil;
    _blurView.alpha = sampledNow ? 0.0 : (self.glassFullBlur ? 1.0 : WCDFauxGlassOpacity);
    CGFloat refraction = self.glassFullBlur ? 1.0 : WCDLiquidRefractionScale;
    if (refraction < 1.0001) refraction = 1.0;
    _blurView.transform = CGAffineTransformIdentity;
    _blurView.frame = bounds;
    if (refraction > 1.0) {
        _blurView.transform = CGAffineTransformMakeScale(refraction, refraction);
    }
    if (_blurView.layer.cornerRadius != radius) {
        _blurView.layer.cornerRadius = radius;
        if (_usesNativeGlassEffect) {
            Class radiusClass = NSClassFromString(@"UICornerRadius");
            Class configurationClass = NSClassFromString(@"UICornerConfiguration");
            SEL makeRadius = sel_registerName("fixedRadius:");
            SEL makeConfiguration = sel_registerName("configurationWithRadius:");
            SEL setConfiguration = sel_registerName("setCornerConfiguration:");
            if ([radiusClass respondsToSelector:makeRadius] &&
                [configurationClass respondsToSelector:makeConfiguration] &&
                [_blurView respondsToSelector:setConfiguration]) {
                id fixed = ((id (*)(id, SEL, CGFloat))objc_msgSend)(radiusClass, makeRadius, radius);
                id configuration = ((id (*)(id, SEL, id))objc_msgSend)(configurationClass, makeConfiguration, fixed);
                if (configuration) ((void (*)(id, SEL, id))objc_msgSend)(_blurView, setConfiguration, configuration);
            }
        }
    }

    if (!_usesNativeGlassEffect) {
        _tintOverlay.frame = _blurView.bounds;
        CGFloat tintAlpha = MAX(0.0, MIN(1.0, _glassTintScale));
        _tintOverlay.alpha = self.glassFullBlur ? tintAlpha * 0.55 : tintAlpha;

        UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(bounds, 0.25, 0.25)
                                                        cornerRadius:radius];
        _borderLayer.frame = bounds;
        _borderLayer.path = path.CGPath;
        _borderLayer.lineWidth = 1.0 / MAX(UIScreen.mainScreen.scale, 2.0);

        self.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:bounds cornerRadius:radius].CGPath;

        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _specularLayer.frame = bounds;
        _bottomReflectLayer.frame = bounds;
        _dispersionLayer.frame = bounds;
        _dispersionMaskLayer.frame = bounds;
        _dispersionMaskLayer.path = path.CGPath;
        [CATransaction commit];
    }
    [self updateGlassAppearance];
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    [self updateGlassAppearance];
}

- (void)updateGlassAppearance {
    if (_usesNativeGlassEffect) return;
    BOOL isDark = (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _borderLayer.strokeColor = isDark
        ? [UIColor colorWithWhite:1.0 alpha:WCDLiquidRimAlphaDark].CGColor
        : [UIColor colorWithWhite:1.0 alpha:WCDLiquidRimAlphaLight].CGColor;
    _dispersionLayer.opacity = isDark ? 0.72f : 1.0f;
    _specularLayer.opacity = isDark ? 0.62f : 1.0f;
    _bottomReflectLayer.opacity = isDark ? 0.5f : 1.0f;
    [CATransaction commit];
    self.layer.shadowColor = UIColor.blackColor.CGColor;
    // 1.3.10：阴影过重会在玻璃下沿压出方形硬边，改为柔和贴地投影
    // 1.3.13：导航按钮玻璃一律不投阴影，只保留玻璃本体
    self.layer.shadowOpacity = (_glassSquareCorners || _glassSuppressesShadow) ? 0.0f : (isDark ? 0.20f : 0.09f);
    self.layer.shadowRadius = _glassSuppressesShadow ? 0.0 : 9.0;
    self.layer.shadowOffset = _glassSuppressesShadow ? CGSizeZero : CGSizeMake(0.0, 3.0);
}

// 高光随设备倾斜移动：重力分量 (-1...1) 映射到渐变方向
- (void)applyMotionTiltX:(CGFloat)tiltX tiltY:(CGFloat)tiltY {
    if (_usesNativeGlassEffect || !_specularLayer) return;
    CGFloat dx = MAX(-0.42, MIN(0.42, tiltX * 0.9));
    CGFloat dy = MAX(-0.30, MIN(0.30, tiltY * 0.6));
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _specularLayer.startPoint = CGPointMake(0.5 + dx - 0.36, 0.0 + dy * 0.35);
    _specularLayer.endPoint = CGPointMake(0.5 + dx + 0.36, 0.92 + dy * 0.35);
    _dispersionLayer.startPoint = CGPointMake(0.5 - dx * 0.7, 0.08);
    _dispersionLayer.endPoint = CGPointMake(0.5 + dx * 0.7, 0.92);
    [CATransaction commit];
}


#pragma mark - Sampled Backdrop (Turrit-style)

- (void)dealloc {
    if (_backdropScroll) {
        @try {
            [_backdropScroll removeObserver:self forKeyPath:@"contentOffset"];
        } @catch (NSException *exception) {
        }
    }
}

- (void)attachBackdropRoot:(UIView *)root scroll:(UIScrollView *)scroll rectInRoot:(CGRect)rect inset:(CGFloat)inset {
    if (_backdropScroll && _backdropScroll != scroll) {
        @try {
            [_backdropScroll removeObserver:self forKeyPath:@"contentOffset"];
        } @catch (NSException *exception) {
        }
    }
    _backdropRoot = root;
    _backdropRectInRoot = rect;
    _backdropInset = inset;
    // 1.3.9：rect 是外扩了 inset 的采样区，玻璃本体在图像内整体偏移 -inset
    self.backdropGlassRectInSource = CGRectInset(rect, inset, inset);
    CGRect clamped = CGRectIntersection(rect, root.bounds);
    if (!CGRectIsNull(clamped) && clamped.size.width >= 2.0 && clamped.size.height >= 2.0) {
        self.sampleFrameInGlass = CGRectMake(-inset + (clamped.origin.x - rect.origin.x),
                                             -inset + (clamped.origin.y - rect.origin.y),
                                             clamped.size.width, clamped.size.height);
        self.backdropGlassRectInSource = CGRectOffset(CGRectInset(rect, inset, inset),
                                                      -(clamped.origin.x - rect.origin.x),
                                                      -(clamped.origin.y - rect.origin.y));
    } else {
        self.sampleFrameInGlass = CGRectZero;
    }
    if (_backdropScroll != scroll) {
        _backdropScroll = scroll;
        if (scroll) {
            @try {
                [scroll addObserver:self
                         forKeyPath:@"contentOffset"
                            options:NSKeyValueObservingOptionNew
                            context:NULL];
            } @catch (NSException *exception) {
            }
        }
    }
    [self refreshSampledBackdropForced:YES];
}

- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change
                       context:(void *)context {
    if ([keyPath isEqualToString:@"contentOffset"]) {
        [self refreshSampledBackdropForced:NO];
        [self scheduleSettleSample];
        return;
    }
    [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
}

- (BOOL)glassHasSampledImage {
    return self.usesSampledBackdrop && _sampleView.image != nil;
}

- (BOOL)backdropIsScrolling {
    UIScrollView *scroll = _backdropScroll;
    if (!scroll) return NO;
    return scroll.isDragging || scroll.isDecelerating;
}

// 1.3.16：滚动结束后补一次高质量采样。
// 滚动期为了跟手用的是低分辨率 + 无折射图，停手后必须换回完整玻璃，否则底栏会一直停在「平糊」状态。
- (void)scheduleSettleSample {
    NSUInteger token = (++_settleToken);
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.16 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        WCDFauxGlassView *glass = weakSelf;
        if (!glass || glass.settleToken != token) return;
        if ([glass backdropIsScrolling]) {
            [glass scheduleSettleSample];
            return;
        }
        [glass refreshSampledBackdropForced:YES];
    });
}

- (void)refreshSampledBackdropForced:(BOOL)forced {
    if (!self.usesSampledBackdrop || _samplingBackdrop) return;
    UIView *root = _backdropRoot;
    if (!root || CGRectIsEmpty(_backdropRectInRoot)) return;
    BOOL scrolling = [self backdropIsScrolling];
    CFTimeInterval now = CACurrentMediaTime();
    CFTimeInterval gap = forced ? WCDSampleGlassForceInterval : WCDSampleGlassScrollInterval;
    // 1.3.16：只有静止时（程序化刷新）才允许自适应降频，且上限收到 0.10s。
    // 滚动中一旦降频，采样图就会停在旧帧，底栏边缘那条位移带立刻变成「卡住不动的图」。
    if (!forced && !scrolling && WCDGlassSampleCost > 0.006) {
        CFTimeInterval adaptive = WCDGlassSampleCost * 1.6 + 0.008;
        if (adaptive > 0.10) adaptive = 0.10;
        if (adaptive > gap) gap = adaptive;
    }
    if (_lastSampleTime > 0.0 && now - _lastSampleTime < gap) return;
    _lastSampleTime = now;
    _samplingBackdrop = YES;
    CFTimeInterval sampleT0 = CACurrentMediaTime();
    UIImage *image = WCDCaptureSampleGlassImage(root, self, _backdropRectInRoot,
                                                _backdropGlassRectInSource,
                                                self.glassEffectWeight,
                                                scrolling ? WCDGlassScrollSamplePixels
                                                          : WCDGlassMaxSamplePixels,
                                                !scrolling,
                                                scrolling ? MIN(self.glassBlurBoost, 0.55)
                                                          : self.glassBlurBoost);
    CFTimeInterval sampleCost = CACurrentMediaTime() - sampleT0;
    WCDGlassSampleCost = WCDGlassSampleCost > 0.0 ? (WCDGlassSampleCost * 0.8 + sampleCost * 0.2)
                                                 : sampleCost;
    _samplingBackdrop = NO;
    if (!image) return;
    _sampleView.image = image;
    _sampleView.hidden = NO;
    _sampleTintView.hidden = NO;
    if (_frostView && _glassFrost > 0.01) _frostView.hidden = NO;
    _blurView.alpha = 0.0;
    [self setNeedsLayout];
}

@end

#pragma mark - Liquid Glass Fidelity (iOS < 26)

typedef struct {
    double x;
    double y;
    double z;
} WCDMotionAcceleration;

static NSHashTable *WCDLiquidGlassRegistry(void) {
    static NSHashTable *table;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        table = [NSHashTable weakObjectsHashTable];
    });
    return table;
}

static void WCDRegisterLiquidGlass(id glass) {
    if (!glass) return;
    NSHashTable *table = WCDLiquidGlassRegistry();
    if (![table containsObject:glass]) [table addObject:glass];
}

static void WCDApplyMotionTilt(CGFloat tiltX, CGFloat tiltY) {
    for (id glass in WCDLiquidGlassRegistry().allObjects) {
        if ([glass isKindOfClass:WCDFauxGlassView.class]) {
            [(WCDFauxGlassView *)glass applyMotionTiltX:tiltX tiltY:tiltY];
        }
    }
}

// CoreMotion 通过 dlopen 动态加载，避免为旧版本额外引入链接依赖
static void WCDStartMotionGlow(void) {
    static BOOL started = NO;
    if (started || !WCDLiquidMotionGlowEnabled) return;
    started = YES;

    void *handle = dlopen("/System/Library/Frameworks/CoreMotion.framework/CoreMotion", RTLD_LAZY);
    Class motionClass = handle ? NSClassFromString(@"CMMotionManager") : Nil;
    if (!motionClass) return;

    id manager = ((id (*)(id, SEL))objc_msgSend)((id)motionClass, sel_registerName("new"));
    if (!manager) return;

    BOOL available = ((BOOL (*)(id, SEL))objc_msgSend)(manager, sel_registerName("isDeviceMotionAvailable"));
    if (!available) return;

    ((void (*)(id, SEL, double))objc_msgSend)(manager, sel_registerName("setDeviceMotionUpdateInterval:"),
                                             (double)(1.0 / 15.0));
    void (^handler)(id, id) = ^(id motion, id error) {
        if (!motion) return;
        SEL gravitySel = sel_registerName("gravity");
        if (![motion respondsToSelector:gravitySel]) return;
        WCDMotionAcceleration gravity =
            ((WCDMotionAcceleration (*)(id, SEL))objc_msgSend)(motion, gravitySel);
        WCDApplyMotionTilt((CGFloat)gravity.x, (CGFloat)gravity.y);
    };
    handler = (void (^)(id, id))[handler copy];
    ((void (*)(id, SEL, id, id))objc_msgSend)(manager,
                                             sel_registerName("startDeviceMotionUpdatesToQueue:withHandler:"),
                                             [NSOperationQueue mainQueue], handler);
}

static BOOL WCDContainsVisualEffectView(UIView *view, int depth) {
    if (!view || depth > 3 || view.hidden || view.alpha < 0.01) return NO;
    if ([view isKindOfClass:WCDFauxGlassView.class]) return YES;
    if ([view isKindOfClass:UIVisualEffectView.class] && ((UIVisualEffectView *)view).effect) return YES;
    for (UIView *sub in view.subviews) {
        if (WCDContainsVisualEffectView(sub, depth + 1)) return YES;
    }
    return NO;
}

static WCDFauxGlassView *WCDOwnedGlass(UIView *host) {
    for (UIView *child in host.subviews) {
        if ([child isKindOfClass:WCDFauxGlassView.class] && child.tag == WCDFauxGlassTag) {
            return (WCDFauxGlassView *)child;
        }
    }
    return nil;
}

static WCDFauxGlassView *WCDAttachFauxGlass(UIView *host, CGRect targetFrame, CGFloat cornerRadius) {
    if (!host || CGRectIsEmpty(targetFrame)) return nil;
    WCDFauxGlassView *glass = WCDOwnedGlass(host);
    if (!glass) {
        if (WCDContainsVisualEffectView(host, 0)) return nil;
        glass = [[WCDFauxGlassView alloc] initWithFrame:targetFrame];
        [host insertSubview:glass atIndex:0];
    }
    if (glass.glassCornerRadius != cornerRadius) {
        glass.glassCornerRadius = cornerRadius;
        [glass setNeedsLayout];
    }
    if (!CGRectEqualToRect(glass.frame, targetFrame)) {
        glass.frame = targetFrame;
    }
    if (host.subviews.firstObject != glass) {
        [host sendSubviewToBack:glass];
    }
    return glass;
}

#pragma mark - Content Scroll Source

// 1.3.14：本页最大的内容滚动视图，作为底栏/浮层玻璃的采样源
static void WCDPickContentScrollView(UIView *view, NSInteger depth, UIScrollView **best, CGFloat *bestArea) {
    if (!view || depth > 12) return;
    if ([view isKindOfClass:UIScrollView.class]) {
        UIScrollView *sv = (UIScrollView *)view;
        if (!sv.hidden && sv.alpha > 0.05 && sv.bounds.size.height > 200.0) {
            BOOL paging = sv.pagingEnabled && sv.bounds.size.width >= sv.bounds.size.height;
            if (!paging) {
                CGFloat area = sv.bounds.size.width * sv.bounds.size.height;
                if (area > *bestArea) {
                    *bestArea = area;
                    *best = sv;
                }
            }
        }
    }
    for (UIView *sub in view.subviews) {
        WCDPickContentScrollView(sub, depth + 1, best, bestArea);
    }
}

static UIScrollView *WCDLargestContentScrollView(UIView *root) {
    if (!root) return nil;
    UIScrollView *best = nil;
    CGFloat area = 0.0;
    WCDPickContentScrollView(root, 0, &best, &area);
    return best;
}

#pragma mark - Visual Switches

static BOOL WCDHookReturnYES(id self, SEL selector) {
    return YES;
}

static BOOL WCDHookUsesContactListSearchBarStyle(id self, SEL selector) {
    if (WCDOriginalUsesContactListSearchBarStyle &&
        ((BOOL (*)(id, SEL))WCDOriginalUsesContactListSearchBarStyle)(self, selector)) {
        return YES;
    }
    SEL sbSel = sel_registerName("searchBar");
    if ([self respondsToSelector:sbSel]) {
        id sb = ((id (*)(id, SEL))objc_msgSend)(self, sbSel);
        if (sb) {
            SEL voiceSel = sel_registerName("voiceEntryStyle");
            if ([sb respondsToSelector:voiceSel]) {
                NSInteger voiceStyle = ((NSInteger (*)(id, SEL))objc_msgSend)(sb, voiceSel);
                if (voiceStyle != 0) return NO;
            }
        }
    }
    return YES;
}

#pragma mark - Navigation Bar Soft-Edge Fix (iOS < 26)

static void WCDDisableBrokenBackdrop(UIView *view) {
    if (!view || !WCDBackdropLayerSelector || ![view respondsToSelector:WCDBackdropLayerSelector]) return;
    id layerObj = ((id (*)(id, SEL))objc_msgSend)(view, WCDBackdropLayerSelector);
    if (![layerObj isKindOfClass:CALayer.class]) return;
    CALayer *backdrop = (CALayer *)layerObj;
    if (!backdrop.hidden) backdrop.hidden = YES;
    if (backdrop.opacity != 0.0f) backdrop.opacity = 0.0f;
    if (backdrop.filters.count > 0) backdrop.filters = nil;
}

static id WCDHookSoftEdgeInitWithFrame(id self, SEL selector, CGRect frame) {
    id instance = ((id (*)(id, SEL, CGRect))WCDOriginalSoftEdgeInit)(self, selector, frame);
    if (instance) WCDDisableBrokenBackdrop(instance);
    return instance;
}

static void WCDHookSoftEdgeLayoutSubviews(id self, SEL selector) {
    ((void (*)(id, SEL))WCDOriginalSoftEdgeLayout)(self, selector);
    WCDDisableBrokenBackdrop(self);
}

static void WCDHookSoftEdgeRefreshBlur(id self, SEL selector) {
    ((void (*)(id, SEL))WCDOriginalSoftEdgeRefresh)(self, selector);
    WCDDisableBrokenBackdrop(self);
}

#pragma mark - Article Bottom Glass Fix (iOS < 26)

static void WCDHideBizGlassView(UIView *view) {
    if (!view) return;
    if (!view.hidden) view.hidden = YES;
    if (view.alpha != 0.0) view.alpha = 0.0;
    if (WCDBizGlassEffectViewSelector && [view respondsToSelector:WCDBizGlassEffectViewSelector]) {
        id ev = ((id (*)(id, SEL))objc_msgSend)(view, WCDBizGlassEffectViewSelector);
        if ([ev isKindOfClass:UIView.class]) {
            UIView *effectView = (UIView *)ev;
            if (!effectView.hidden) effectView.hidden = YES;
            if (effectView.alpha != 0.0) effectView.alpha = 0.0;
        }
    }
}

static id WCDHookBizGlassInit(id self, SEL selector) {
    id instance = ((id (*)(id, SEL))WCDOriginalBizGlassInit)(self, selector);
    if (instance) WCDHideBizGlassView(instance);
    return instance;
}

static void WCDHookBizGlassLayout(id self, SEL selector) {
    ((void (*)(id, SEL))WCDOriginalBizGlassLayout)(self, selector);
    WCDHideBizGlassView(self);
}

static void WCDHookBizGlassSetFrame(id self, SEL selector, CGRect frame) {
    ((void (*)(id, SEL, CGRect))WCDOriginalBizGlassSetFrame)(self, selector, frame);
    WCDHideBizGlassView(self);
}

#pragma mark - Glass Containers & Navigation Bar Items

static void WCDEnhanceFallbackContainer(UIView *container) {
    if (!container || !WCDContentViewsSelector || ![container respondsToSelector:WCDContentViewsSelector]) return;
    id viewsObj = ((id (*)(id, SEL))objc_msgSend)(container, WCDContentViewsSelector);
    if (![viewsObj isKindOfClass:NSArray.class]) return;
    for (id item in (NSArray *)viewsObj) {
        if (![item isKindOfClass:UIView.class]) continue;
        UIView *itemView = (UIView *)item;
        CGRect bounds = itemView.bounds;
        if (itemView.hidden || itemView.alpha < 0.01 || bounds.size.width < 28.0 || bounds.size.height < 28.0) continue;
        itemView.clipsToBounds = NO;
        CGFloat radius = itemView.layer.cornerRadius > 0.0
            ? itemView.layer.cornerRadius
            : MIN(bounds.size.width, bounds.size.height) * 0.5;
        WCDAttachFauxGlass(itemView, bounds, radius);
    }
}

static void WCDAdjustThirdPartyInputButtons(UIView *inputBar);

static void WCDHookFallbackLayoutSubviews(id self, SEL selector) {
    ((void (*)(id, SEL))WCDOriginalFallbackLayout)(self, selector);
    WCDEnhanceFallbackContainer(self);
    UIView *sv = [(UIView *)self superview];
    if (sv && WCDInputToolViewBarClass && [sv isKindOfClass:WCDInputToolViewBarClass]) {
        WCDAdjustThirdPartyInputButtons(sv);
    }
}

static UIView *WCDHookGlassEffectFactory(id self, SEL selector, UIView *contentView,
                                         NSUInteger style, CGFloat cornerRadius,
                                         UIColor *tintColor, BOOL interactive) {
    UIView *result = ((UIView *(*)(id, SEL, UIView *, NSUInteger, CGFloat, UIColor *, BOOL))WCDOriginalGlassFactory)(
        self, selector, contentView, style, cornerRadius, tintColor, interactive);
    if (WCDMountingSearchNavGlass && (!result || result == contentView) && contentView) {
        // The stock attachment discards the result if the old OS factory returns its input.
        result = [[UIView alloc] initWithFrame:contentView.bounds];
        contentView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [result addSubview:contentView];
    }
    if (contentView) {
        NSString *cCls = NSStringFromClass(contentView.class);
        if ([cCls containsString:@"TitleView"] || [cCls containsString:@"BadgeView"]) {
            return result;
        }
    }
    if ([result isKindOfClass:UIView.class] && !WCDContainsVisualEffectView(result, 0)) {
        CGRect b = result.bounds;
        WCDFauxGlassView *glass = [[WCDFauxGlassView alloc] initWithFrame:b];
        glass.glassCornerRadius = cornerRadius;
        glass.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [result insertSubview:glass atIndex:0];
    }
    return result;
}

static BOOL WCDIsInsideNavigationButtonBar(UIView *view) {
    NSString *selfCls = NSStringFromClass(view.class);
    if ([selfCls containsString:@"TitleView"]) return NO;
    BOOL inButtonBar = NO;
    BOOL inNavBar = NO;
    UIView *cur = view.superview;
    int depth = 0;
    while (cur && depth < 6) {
        NSString *cls = NSStringFromClass(cur.class);
        if ([cls containsString:@"TitleControl"] || [cls containsString:@"TitleView"]) return NO;
        if ([cls isEqualToString:@"_UIButtonBarStackView"]) inButtonBar = YES;
        if ([cur isKindOfClass:UINavigationBar.class]) {
            inNavBar = YES;
            break;
        }
        cur = cur.superview;
        depth++;
    }
    return inNavBar && inButtonBar;
}

static BOOL WCDNavItemHasTextTitle(UIView *view) {
    SEL btnSel = sel_registerName("barButton");
    if ([view respondsToSelector:btnSel]) {
        id btn = ((id (*)(id, SEL))objc_msgSend)(view, btnSel);
        if ([btn isKindOfClass:UIButton.class]) {
            NSString *title = [(UIButton *)btn titleForState:UIControlStateNormal];
            if (title.length > 0) return YES;
        }
    }
    return NO;
}

// 1.3.11：padding 后的导航按钮若是直角，系统的半透明底色/阴影就会露出一块正方形；
// 这里把按钮本身裁成圆角，方块底色才不会再露出直角边
static void WCDRoundNavButtonFrame(UIView *view, CGSize size) {
    if (!view || size.height < 1.0) return;
    CGFloat side = MIN(size.width, size.height);
    if (side < 8.0) return;
    view.layer.cornerRadius = side * 0.5;
    if (@available(iOS 13.0, *)) view.layer.cornerCurve = kCACornerCurveContinuous;
    view.clipsToBounds = YES;
}

static CGSize WCDPadNavButtonSize(UIView *view, CGSize orig) {
    if (!WCDIsInsideNavigationButtonBar(view)) return orig;
    NSString *cls = NSStringFromClass(view.class);
    if ([cls containsString:@"TitleView"]) return orig;
    if (orig.width < 8.0 || orig.height < 12.0 || orig.width > 120.0) return orig;
    if (!WCDNavItemHasTextTitle(view) && orig.width <= 48.0) {
        WCDRoundNavButtonFrame(view, CGSizeMake(36.0, 36.0));
        return CGSizeMake(36.0, 36.0);
    }
    CGFloat w = MAX(36.0, orig.width + 12.0);
    WCDRoundNavButtonFrame(view, CGSizeMake(w, 36.0));
    return CGSizeMake(w, 36.0);
}

static CGSize WCDHookBarItemIntrinsicContentSize(id self, SEL selector) {
    CGSize orig = ((CGSize (*)(id, SEL))WCDOriginalBarItemIntrinsicSize)(self, selector);
    return WCDPadNavButtonSize(self, orig);
}

static CGSize WCDHookBarItemSizeThatFits(id self, SEL selector, CGSize size) {
    CGSize orig = ((CGSize (*)(id, SEL, CGSize))WCDOriginalBarItemSizeThatFits)(self, selector, size);
    return WCDPadNavButtonSize(self, orig);
}

static void WCDEnhanceBarItemView(UIView *barItem) {
    if (!barItem) return;
    if (barItem.hidden || !WCDIsInsideNavigationButtonBar(barItem)) {
        UIView *oldGlass = [barItem viewWithTag:WCDFauxGlassTag];
        if ([oldGlass isKindOfClass:WCDFauxGlassView.class]) {
            [oldGlass removeFromSuperview];
        }
        return;
    }
    CGRect bounds = barItem.bounds;
    if (bounds.size.width < 8.0 || bounds.size.height < 12.0 || bounds.size.width > 140.0) return;

    barItem.clipsToBounds = NO;

    // 1.3.13：1.3.12 直接撤掉导航按钮玻璃，导致整页玻璃感消失（只剩透明）。
    // 现在把玻璃装回来，但（a）不投阴影、（b）降低染色，让它像玻璃而不是一块灰底板
    UIView *staleGlass = [barItem viewWithTag:WCDFauxGlassTag];
    if ([staleGlass isKindOfClass:WCDFauxGlassView.class]) {
        staleGlass.hidden = NO;
        staleGlass.alpha = 1.0;
    }
    barItem.layer.shadowOpacity = 0.0f;
    barItem.layer.shadowRadius = 0.0f;
    barItem.layer.shadowOffset = CGSizeZero;
    barItem.layer.shadowPath = NULL;
    barItem.layer.shadowColor = NULL;
    if (barItem.layer.borderWidth > 0.0f) barItem.layer.borderWidth = 0.0f;
    UIColor *barBgColor = barItem.backgroundColor;
    if ([barBgColor isKindOfClass:UIColor.class] && CGColorGetAlpha(barBgColor.CGColor) > 0.02) {
        barItem.backgroundColor = UIColor.clearColor;
        if (barItem.layer.backgroundColor) barItem.layer.backgroundColor = NULL;
    }

    CGFloat side = MIN(bounds.size.width, bounds.size.height);
    CGFloat radius = side * 0.5;
    WCDFauxGlassView *buttonGlass = WCDAttachFauxGlass(barItem, barItem.bounds, radius);
    if (buttonGlass) {
        buttonGlass.glassSuppressesShadow = YES;
        buttonGlass.glassTintScale = 0.30;
        buttonGlass.glassCornerRadius = radius;
        buttonGlass.layer.shadowOpacity = 0.0f;
        buttonGlass.layer.shadowRadius = 0.0;
        buttonGlass.layer.shadowOffset = CGSizeZero;
    }
}

static void WCDHookBarItemLayoutSubviews(id self, SEL selector) {
    ((void (*)(id, SEL))WCDOriginalBarItemLayout)(self, selector);
    WCDEnhanceBarItemView(self);
}

static void WCDHookBarItemDidMoveToSuperview(id self, SEL selector) {
    ((void (*)(id, SEL))WCDOriginalBarItemDidMove)(self, selector);
    WCDEnhanceBarItemView(self);
}

static void WCDHookRightTopMenuLayout(id self, SEL selector) {
    ((void (*)(id, SEL))WCDOriginalRightTopMenuLayout)(self, selector);
    WCDEnhanceBarItemView(self);
}

static void WCDHookRightTopMenuDidMove(id self, SEL selector) {
    ((void (*)(id, SEL))WCDOriginalRightTopMenuDidMove)(self, selector);
    WCDEnhanceBarItemView(self);
}

#pragma mark - Floating Glass Tab Bar (iOS < 26)

static void WCDEnhanceTabBar(UITabBar *tabBar) {
    if (![tabBar isKindOfClass:UITabBar.class] || tabBar.hidden) return;
    CGRect bounds = tabBar.bounds;
    if (bounds.size.width < 200.0 || bounds.size.height < 48.0) return;

    for (UIView *sub in tabBar.subviews) {
        NSString *cls = NSStringFromClass(sub.class);
        if ([cls isEqualToString:@"_UIBarBackground"] ||
            (sub.class == UIView.class && sub.tag != WCDFauxGlassTag &&
             fabs(sub.frame.size.width - bounds.size.width) < 2.0 &&
             fabs(sub.frame.size.height - bounds.size.height) < 2.0)) {
            if (!sub.hidden) sub.hidden = YES;
        }
    }

    tabBar.clipsToBounds = NO;
    CGFloat insetX = 16.0;
    CGFloat pillH = 56.0;

    /*
     * 底栏垂直位置修正
     * -----------------------------------------------------------------
     * 原实现把玻璃胶囊固定在 tabBar 顶部（pillY = -2），而 tabBar.bounds
     * 高度包含底部安全区（Home Indicator，通常 34pt，整体约 83pt），
     * 于是胶囊底边到屏幕底边会空出约 29pt，视觉上底栏明显偏高。
     * 现在改为在 tabBar 内垂直居中，并把底栏项一起下移相同的位移，
     * 保持图标/文字与胶囊的相对关系完全不变（实测可点击），
     * 只把整组内容压到更贴近屏幕底部的位置。
     * 无 Home Indicator 的机型（tabBar 高约 49pt）仍沿用原来的 -2。
     */
    CGFloat pillY = -2.0;
    CGFloat itemShift = 0.0;
    if (bounds.size.height > pillH + 4.0) {
        pillY = floor((bounds.size.height - pillH) * 0.5);
        if (pillY < -2.0) pillY = -2.0;
        itemShift = pillY + 2.0;
    }

    CGRect pillFrame = CGRectMake(insetX, pillY, bounds.size.width - insetX * 2.0, pillH);
    WCDFauxGlassView *glass = WCDAttachFauxGlass(tabBar, pillFrame, pillH * 0.5);
    if (!glass) return;

    // 1.3.14：底栏玻璃加重并接入真实采样，内容滑到栏下时能透出并在边缘被压缩
    glass.glassEffectWeight = WCDTabGlassEffectWeight;
    UIView *tabWindow = tabBar.window;
    UIScrollView *tabSource = WCDLargestContentScrollView(tabWindow);
    if (tabSource && tabWindow) {
        // 1.3.16：外扩从 0.85 收到 0.72。底栏离屏幕底边近，外扩过大会把大量屏外像素拉进来，
        // 滚动时这些边缘像素既没内容可跟、又被位移带放大，视觉上就是「边缘卡着一块东西」。
        CGFloat tabPad = WCDGlassSamplePad * 0.72;
        CGRect tabPadInSource = [tabSource convertRect:CGRectInset(pillFrame, -tabPad, -tabPad)
                                              fromView:tabBar];
        if (CGRectGetWidth(tabPadInSource) > 12.0 && CGRectGetHeight(tabPadInSource) > 12.0) {
            glass.usesSampledBackdrop = YES;
            [glass attachBackdropRoot:tabSource scroll:tabSource rectInRoot:tabPadInSource inset:tabPad];
        }
    }

    NSArray<UITabBarItem *> *items = tabBar.items;
    NSUInteger count = items.count;
    CGFloat pad = 4.0;
    if (count > 0) {
        CGFloat innerX = insetX + pad;
        CGFloat slotW = (pillFrame.size.width - pad * 2.0) / (CGFloat)count;

        NSMutableArray<UIView *> *customItems = [NSMutableArray array];
        NSMutableArray<UIView *> *sysButtons = [NSMutableArray array];
        for (UIView *sub in tabBar.subviews) {
            if (sub.hidden) continue;
            NSString *cls = NSStringFromClass(sub.class);
            if ([cls isEqualToString:@"MMTabBarItemView"]) {
                [customItems addObject:sub];
            } else if ([cls isEqualToString:@"UITabBarButton"]) {
                [sysButtons addObject:sub];
            }
        }
        NSComparator byX = ^NSComparisonResult(UIView *a, UIView *b) {
            if (a.frame.origin.x < b.frame.origin.x) return NSOrderedAscending;
            if (a.frame.origin.x > b.frame.origin.x) return NSOrderedDescending;
            return NSOrderedSame;
        };
        [customItems sortUsingComparator:byX];
        [sysButtons sortUsingComparator:byX];

        for (NSUInteger idx = 0; idx < customItems.count && idx < count; idx++) {
            UIView *itemView = customItems[idx];
            CGRect f = CGRectMake(innerX + slotW * (CGFloat)idx, itemShift, slotW, bounds.size.height);
            if (!CGRectEqualToRect(itemView.frame, f)) {
                itemView.frame = f;
            }
            for (UIView *child in itemView.subviews) {
                NSString *cCls = NSStringFromClass(child.class);
                if ([child isKindOfClass:UILabel.class]) {
                    CGRect lf = child.frame;
                    lf.origin.x = 0.0;
                    lf.size.width = slotW;
                    if (!CGRectEqualToRect(child.frame, lf)) child.frame = lf;
                } else if ([cCls containsString:@"ImageView"] && ![cCls containsString:@"Badge"]) {
                    CGRect imf = child.frame;
                    imf.origin.x = floor((slotW - imf.size.width) * 0.5);
                    if (!CGRectEqualToRect(child.frame, imf)) child.frame = imf;
                }
            }
        }
        for (NSUInteger idx = 0; idx < sysButtons.count && idx < count; idx++) {
            UIView *btn = sysButtons[idx];
            CGRect f = CGRectMake(innerX + slotW * (CGFloat)idx, itemShift, slotW, bounds.size.height);
            if (!CGRectEqualToRect(btn.frame, f)) {
                btn.frame = f;
            }
        }
    }

    NSUInteger selectedIdx = (tabBar.selectedItem && count > 0) ? [items indexOfObject:tabBar.selectedItem] : NSNotFound;
    UIView *selPill = [glass viewWithTag:WCDTabSelectedPillTag];
    if (selectedIdx != NSNotFound && count > 0) {
        if (!selPill) {
            selPill = [[UIView alloc] initWithFrame:CGRectZero];
            selPill.tag = WCDTabSelectedPillTag;
            selPill.userInteractionEnabled = NO;
            selPill.layer.cornerCurve = kCACornerCurveContinuous;
            selPill.backgroundColor = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
                if (tc.userInterfaceStyle == UIUserInterfaceStyleDark) {
                    return [UIColor colorWithWhite:1.0 alpha:0.14];
                }
                return [UIColor colorWithWhite:0.0 alpha:0.06];
            }];
            [glass.clipView addSubview:selPill];
        }
        CGFloat slotW = (pillFrame.size.width - pad * 2.0) / (CGFloat)count;
        CGFloat innerH = pillFrame.size.height - pad * 2.0;
        CGRect target = CGRectMake(pad + slotW * (CGFloat)selectedIdx, pad, slotW, innerH);
        selPill.layer.cornerRadius = innerH * 0.5;
        if (CGRectIsEmpty(selPill.frame)) {
            selPill.frame = target;
        } else if (!CGRectEqualToRect(selPill.frame, target)) {
            [UIView animateWithDuration:0.25 delay:0 usingSpringWithDamping:0.82 initialSpringVelocity:0.4 options:UIViewAnimationOptionBeginFromCurrentState animations:^{
                selPill.frame = target;
            } completion:nil];
        }
    }
}

static void WCDHookTabBarLayoutSubviews(id self, SEL selector) {
    ((void (*)(id, SEL))WCDOriginalTabBarLayout)(self, selector);
    WCDEnhanceTabBar(self);
}

static void WCDHookTabBarSetSelectedItem(id self, SEL selector, UITabBarItem *item) {
    ((void (*)(id, SEL, UITabBarItem *))WCDOriginalTabBarSetSelectedItem)(self, selector, item);
    WCDEnhanceTabBar(self);
}

#pragma mark - Chat Page True Backdrop Glass (iOS < 26)

// 微信聊天页的玻璃此前只能拿到一片纯色背板：列表停在输入栏上方、
// 输入栏宿主又自带不透明背景。这里把采样链路打通，让滑过的消息文字
// 真正成为输入栏玻璃的背板内容（仿 iOS 26 的现场采样）。

static const NSInteger WCDChatSheetGlassTag = 0x57435347; // 'WCSG'
static BOOL WCDAdjustingChatBackdrop = NO;
static IMP WCDOriginalChatInputLayout;

// 诊断日志：装包后打开聊天页即可把布局结论回传
static void WCDChatLog(NSString *line) {
    if (!WCDChatDebugLogEnabled || line.length == 0) return;
    NSString *text = [NSString stringWithFormat:@"[%@] %@\n", [NSDate date], line];
    NSArray<NSString *> *paths = @[@"/var/jb/tmp/wcduostyle_chat.log", @"/tmp/wcduostyle_chat.log"];
    for (NSString *path in paths) {
        NSString *dir = [path stringByDeletingLastPathComponent];
        if (![[NSFileManager defaultManager] isWritableFileAtPath:dir]) continue;
        FILE *fp = fopen(path.UTF8String, "a");
        if (!fp) continue;
        fputs(text.UTF8String, fp);
        fclose(fp);
        return;
    }
}

static UIViewController *WCDChatOwningViewController(UIView *view) {
    for (UIResponder *responder = view.nextResponder; responder; responder = responder.nextResponder) {
        if ([responder isKindOfClass:UIViewController.class]) return (UIViewController *)responder;
    }
    return nil;
}

static void WCDChatCollectScrollViews(UIView *view, UIView *skip, NSUInteger depth,
                                      NSMutableArray<UIScrollView *> *out) {
    if (!view || depth == 0) return;
    if (view != skip && [view isKindOfClass:UIScrollView.class] && ![view isKindOfClass:UITextView.class]) {
        UIScrollView *scroll = (UIScrollView *)view;
        if (!scroll.hidden && scroll.alpha > 0.01) [out addObject:scroll];
    }
    for (UIView *sub in view.subviews) {
        if (sub == skip) continue;
        WCDChatCollectScrollViews(sub, skip, depth - 1, out);
    }
}

// 聊天页的消息列表：占据页面大部分高度的纵向滚动视图
static UIScrollView *WCDChatMessageList(UIView *root, UIView *inputBar) {
    NSMutableArray<UIScrollView *> *candidates = [NSMutableArray array];
    WCDChatCollectScrollViews(root, inputBar, 12, candidates);
    UIScrollView *best = nil;
    CGFloat bestScore = 0.0;
    CGFloat rootH = CGRectGetHeight(root.bounds);
    for (UIScrollView *scroll in candidates) {
        CGRect rect = [scroll convertRect:scroll.bounds toView:root];
        if (rect.size.width < 200.0 || rect.size.height < rootH * 0.35) continue;
        if (rect.origin.y > rootH * 0.5) continue;
        CGFloat score = rect.size.width * rect.size.height;
        if ([scroll isKindOfClass:UITableView.class]) score *= 1.5;
        if (score > bestScore) {
            bestScore = score;
            best = scroll;
        }
    }
    return best;
}

// 取 view 在 root 下的最外层宿主
static UIView *WCDChatTopHost(UIView *root, UIView *view) {
    UIView *cur = view;
    while (cur.superview && cur.superview != root) cur = cur.superview;
    return (cur.superview == root) ? cur : nil;
}

// 沿父链清掉不透明底色与裁剪，让玻璃能采到下层消息
static void WCDChatClearBackgroundsUp(UIView *view, UIView *root) {
    for (UIView *cur = view; cur && cur != root; cur = cur.superview) {
        UIColor *color = cur.backgroundColor;
        if ([color isKindOfClass:UIColor.class] && CGColorGetAlpha(color.CGColor) > 0.02) {
            cur.backgroundColor = UIColor.clearColor;
        }
        if (cur.clipsToBounds) cur.clipsToBounds = NO;
    }
}

// 1.3.8：判断某视图是否承载实际内容（文字/图标），承载内容的不动
static BOOL WCDChatHoldsContent(UIView *view) {
    if (!view) return YES;
    if ([view isKindOfClass:UILabel.class] || [view isKindOfClass:UITextView.class] ||
        [view isKindOfClass:UITextField.class] || [view isKindOfClass:UIButton.class] ||
        [view isKindOfClass:UIControl.class]) return YES;
    NSString *cls = NSStringFromClass(view.class);
    NSArray<NSString *> *keys = @[@"Text", @"Label", @"Icon", @"Button", @"Cursor",
                                  @"Placeholder", @"Badge", @"Avatar", @"Emoticon"];
    for (NSString *key in keys) {
        if ([cls rangeOfString:key].location != NSNotFound) return YES;
    }
    return NO;
}

static UINavigationBar *WCDNavigationBar(UIViewController *controller);

// 1.3.11：聊天页顶部返回/更多按钮外圈那块浅灰方形底，来自导航按钮条上的图层阴影、
// 描边、方形底图与半透明底色；输入栏清理链路覆盖不到导航栏，这里单独补一段
static void WCDClearNavBarChrome(UIView *view, NSUInteger depth) {
    if (!view || depth == 0) return;
    for (UIView *sub in view.subviews) {
        if (sub.tag == WCDChatSheetGlassTag || sub.tag == WCDFauxGlassTag) continue;
        // 1.3.13：导航按钮玻璃要留（1.3.12 隐藏它导致整页玻璃感消失），
        // 只跳过玻璃本体，投影已在 WCDEnhanceBarItemView 里单独关掉
        if ([sub isKindOfClass:WCDFauxGlassView.class]) continue;
        if (sub.hidden || sub.alpha < 0.01) continue;
        CALayer *navLayer = sub.layer;
        if (navLayer.shadowOpacity > 0.0f || navLayer.shadowPath != NULL || navLayer.shadowRadius > 0.0f) {
            navLayer.shadowOpacity = 0.0f;
            navLayer.shadowRadius = 0.0f;
            navLayer.shadowOffset = CGSizeZero;
            navLayer.shadowPath = NULL;
            navLayer.shadowColor = NULL;
        }
        if (navLayer.borderWidth > 0.0f) navLayer.borderWidth = 0.0f;

        UIColor *navColor = sub.backgroundColor;
        if ([navColor isKindOfClass:UIColor.class] &&
            CGColorGetAlpha(navColor.CGColor) > 0.02 && CGColorGetAlpha(navColor.CGColor) < 0.95) {
            sub.backgroundColor = UIColor.clearColor;
            if (navLayer.backgroundColor) navLayer.backgroundColor = NULL;
        }

        if ([sub isKindOfClass:UIButton.class]) {
            UIButton *navButton = (UIButton *)sub;
            [navButton setBackgroundImage:nil forState:UIControlStateNormal];
            [navButton setBackgroundImage:nil forState:UIControlStateHighlighted];
            [navButton setBackgroundImage:nil forState:UIControlStateSelected];
            [navButton setBackgroundImage:nil forState:UIControlStateDisabled];
            // 残留底图仍以直角矩形铺在图标下，圆角裁切把方块边彻底收掉
            CGFloat buttonSide = MIN(sub.bounds.size.width, sub.bounds.size.height);
            if (buttonSide > 8.0 && navButton.imageView.image == nil) {
                navLayer.cornerRadius = buttonSide * 0.5;
                sub.clipsToBounds = YES;
            }
        } else if (WCDIsInsideNavigationButtonBar(sub)) {
            CGFloat itemSide = MIN(sub.bounds.size.width, sub.bounds.size.height);
            if (itemSide > 8.0) {
                navLayer.cornerRadius = itemSide * 0.5;
                sub.clipsToBounds = YES;
            }
        }
        WCDClearNavBarChrome(sub, depth - 1);
    }
}

// 1.3.8：递归清掉输入栏内部的底色与背景图，玻璃才能真正透出来（Turrit 的输入栏是纯玻璃）
static void WCDChatClearPlainBackgrounds(UIView *view, CGSize barSize, NSUInteger depth) {
    if (!view || depth == 0) return;
    for (UIView *sub in view.subviews) {
        if (sub.tag == WCDChatSheetGlassTag || sub.tag == WCDFauxGlassTag) continue;
        if (sub.hidden || sub.alpha < 0.01) continue;
        if ([sub isKindOfClass:UIVisualEffectView.class]) {
            // 越狱环境下系统模糊本身不生效，留着只会糊住玻璃
            sub.alpha = 0.0;
            continue;
        }
        if ([sub isKindOfClass:WCDFauxGlassView.class]) continue;
        // 1.3.10：表情面板/滚动容器整棵跳过，避免误伤内容
        if ([sub isKindOfClass:UIScrollView.class] && ![sub isKindOfClass:UITextView.class]) continue;
        CALayer *subLayer = sub.layer;
        // 1.3.10：微信输入栏里的方形底块常带图层阴影/描边，白底被清掉后这些方形阴影裸露出来，
        // 就表现为图标下方那块"很明显的正方形边缘、像是阴影"
        if (subLayer.shadowOpacity > 0.0f || subLayer.shadowPath != NULL || subLayer.shadowRadius > 0.0f) {
            subLayer.shadowOpacity = 0.0f;
            subLayer.shadowRadius = 0.0f;
            subLayer.shadowOffset = CGSizeZero;
            subLayer.shadowPath = NULL;
            subLayer.shadowColor = NULL;
        }
        if (subLayer.borderWidth > 0.0f) subLayer.borderWidth = 0.0f;

        BOOL holdsContent = WCDChatHoldsContent(sub);
        UIColor *subColor = sub.backgroundColor;
        BOOL hasColor = [subColor isKindOfClass:UIColor.class] && CGColorGetAlpha(subColor.CGColor) > 0.02;
        if (!holdsContent) {
            if (hasColor) sub.backgroundColor = UIColor.clearColor;
            if (subLayer.backgroundColor) subLayer.backgroundColor = NULL;
        } else if (hasColor) {
            // 图标/文字保留，但半透明方形底色必须去掉；不透明实心按钮（如发送键）保留
            if (CGColorGetAlpha(subColor.CGColor) < 0.85) {
                sub.backgroundColor = UIColor.clearColor;
                if (subLayer.backgroundColor) subLayer.backgroundColor = NULL;
            }
        }
        if ([sub isKindOfClass:UIButton.class]) {
            // 1.3.10：按钮的方形底图（backgroundImage）是图标下方那块方形的常见来源
            UIButton *wcdButton = (UIButton *)sub;
            [wcdButton setBackgroundImage:nil forState:UIControlStateNormal];
            [wcdButton setBackgroundImage:nil forState:UIControlStateHighlighted];
            [wcdButton setBackgroundImage:nil forState:UIControlStateSelected];
            [wcdButton setBackgroundImage:nil forState:UIControlStateDisabled];
        }
        // 输入栏的通栏背景图（常见于 MMInputToolView 的 backgroundView）
        if ([sub isKindOfClass:UIImageView.class] && barSize.width > 1.0) {
            CGRect rect = [sub convertRect:sub.bounds toView:view];
            if (rect.size.width >= barSize.width * 0.5 && rect.size.height >= 20.0) {
                ((UIImageView *)sub).image = nil;
            } else {
                NSString *imgCls = NSStringFromClass(sub.class);
                NSString *superCls = NSStringFromClass(sub.superview.class);
                NSArray<NSString *> *chromeKeys = @[@"Background", @"Bg", @"Shadow", @"Mask", @"Highlight"];
                BOOL chromeLike = NO;
                for (NSString *key in chromeKeys) {
                    if ([imgCls rangeOfString:key options:NSCaseInsensitiveSearch].location != NSNotFound ||
                        [superCls rangeOfString:key options:NSCaseInsensitiveSearch].location != NSNotFound) {
                        chromeLike = YES;
                        break;
                    }
                }
                if (chromeLike) ((UIImageView *)sub).image = nil;
            }
        }
        WCDChatClearPlainBackgrounds(sub, barSize, depth - 1);
    }
}

// 逐级把节点（列表及其中间容器）拉到底部，消息才能从输入栏后方滑过
static void WCDChatExtendToBottom(UIView *node, UIView *root) {
    CGFloat rootH = CGRectGetHeight(root.bounds);
    if (rootH < 1.0) return;
    for (NSInteger i = 0; i < 8; i++) {
        if (!node || node == root) return;
        CGRect rect = [node convertRect:node.bounds toView:root];
        CGFloat delta = rootH - CGRectGetMaxY(rect);
        if (delta <= 0.5 || delta > 240.0) return;
        UIView *super = node.superview;
        if (!super) return;
        CGRect frame = node.frame;
        frame.size.height += delta;
        node.frame = frame;
        if (node.clipsToBounds) node.clipsToBounds = NO;
        if (super == root) return;
        node = super;
    }
}

static WCDFauxGlassView *WCDChatFindSheet(UIView *host) {
    for (UIView *child in host.subviews) {
        if ([child isKindOfClass:WCDFauxGlassView.class] && child.tag == WCDChatSheetGlassTag) {
            return (WCDFauxGlassView *)child;
        }
    }
    return nil;
}

#pragma mark - Floating Menu Glass (iOS < 26)

// 1.3.15：原来的 WCDMenuGlassKey 一次性标记已废弃 —— 微信的菜单容器会被复用，
// 标记导致第二次长按直接跳过（表现为「第一次有变化、第二次恢复原样」）。改为时间节流 + 幂等重挂。
static const void *WCDMenuGlassTimeKey = &WCDMenuGlassTimeKey;

static void WCDHideVisualEffects(UIView *view, NSInteger depth) {
    if (!view || depth > 4) return;
    for (UIView *sub in view.subviews) {
        if ([sub isKindOfClass:UIVisualEffectView.class]) {
            if (!sub.hidden) sub.hidden = YES;
        } else {
            WCDHideVisualEffects(sub, depth + 1);
        }
    }
}

static UIScrollView *WCDContentScrollViewForMenu(UIView *menu) {
    UIScrollView *source = WCDLargestContentScrollView(menu.window);
    if (source) return source;
    for (UIWindow *win in UIApplication.sharedApplication.windows) {
        if (win == menu.window || win.hidden || win.alpha < 0.05) continue;
        source = WCDLargestContentScrollView(win);
        if (source) return source;
    }
    return nil;
}

static BOOL WCDLooksLikeFloatingMenu(UIView *view) {
    if (!view || view.hidden || view.alpha < 0.05) return NO;
    if (!view.window || CGRectIsEmpty(view.bounds)) return NO;
    NSString *cls = NSStringFromClass(view.class);
    if (cls.length == 0) return NO;
    NSString *lower = cls.lowercaseString;
    if (![lower containsString:@"menu"] && ![lower containsString:@"popover"] &&
        ![lower containsString:@"popup"]) {
        return NO;
    }
    if ([lower containsString:@"statusbar"] || [lower containsString:@"keyboard"] ||
        [lower containsString:@"navigation"] || [lower containsString:@"tabbar"] ||
        [lower containsString:@"input"] || [lower containsString:@"controller"]) {
        return NO;
    }
    CGSize size = view.bounds.size;
    if (size.width < 60.0 || size.height < 30.0) return NO;
    if (size.width > 520.0 || size.height > 900.0) return NO;
    return YES;
}

// 1.3.17：递归清掉菜单自带的不透明外壳（含深层容器和 UIVisualEffectView），
// 只清底色不动图标文字，玻璃才能真透出后面聊天内容。
// 1.3.18：不再把菜单外壳整块清成透明 —— 微信菜单是白字/白图标，底色一清空就压在亮色聊天内容上，
// 字直接糊掉看不清。改成「保留原色、把透明度压到 55%」，背后内容透出来，文字对比度也还在。
// 1.3.20：菜单外壳彻底清底 + 拆除系统材质本体。
// 1.3.19 只清了 view.backgroundColor、并把 UIVisualEffectView 的 effect 置 nil，实测微信那块灰底还在：
// 它一部分画在 layer.backgroundColor 上，另一部分来自材质视图内部的 _UIVisualEffectBackdropView。
// 视图自带的字/图标都不在这两类层里，所以这次可以把它们（连底色一起）直接摘掉，只留文字。
static char WCDMenuChromeStampKey;

static void WCDClearMenuChromeDepth(UIView *view, UIView *glass, NSInteger depth) {
    if (!view || depth > 5 || view == glass) return;
    NSString *cls = NSStringFromClass(view.class);
    UIColor *bg = view.backgroundColor;
    if (bg && CGColorGetAlpha(bg.CGColor) > 0.02) view.backgroundColor = UIColor.clearColor;
    CGColorRef layerBG = view.layer.backgroundColor;
    if (layerBG && CGColorGetAlpha(layerBG) > 0.02) view.layer.backgroundColor = UIColor.clearColor.CGColor;
    if ([view isKindOfClass:UIVisualEffectView.class]) {
        ((UIVisualEffectView *)view).effect = nil;
    }
    // 系统的模糊/材质本体，纯背景层，不含文字
    if ([cls containsString:@"Backdrop"] || [cls containsString:@"MaterialView"] || [cls containsString:@"VisualEffectBackdrop"]) {
        view.hidden = YES;
        return;
    }
    if ([view isKindOfClass:UIImageView.class]) return;  // 图标本体，不再往下钻
    for (UIView *sub in view.subviews) {
        if (sub == glass) continue;
        WCDClearMenuChromeDepth(sub, glass, depth + 1);
    }
}

static void WCDClearMenuChrome(UIView *menu, UIView *glass) {
    // 同一次弹出里只清一遍：0.05/0.16/0.34s 的补采会反复打到这里，
    // 旧代码每次都拿当前色再乘 0.55，几轮叠乘后底色被乘到接近全透明，看起来就是「闪一下然后没了」。
    NSNumber *stamp = objc_getAssociatedObject(glass, &WCDMenuChromeStampKey);
    CFTimeInterval now = CACurrentMediaTime();
    if (stamp && now - stamp.doubleValue < 1.2) return;
    objc_setAssociatedObject(glass, &WCDMenuChromeStampKey, @(now), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    WCDClearMenuChromeDepth(menu, glass, 0);
    menu.clipsToBounds = NO;
}

// 1.3.20：找菜单里真正的「可见面板」矩形（原来那块灰框），玻璃只贴它，不再用整个容器 bounds。
// 1.3.19 用 menu.bounds 铺玻璃，灰框其实是容器里的一个内嵌视图，于是玻璃比灰框大、下面多出一截。
static BOOL WCDMenuSurfaceCandidate(UIView *view) {
    if ([view isKindOfClass:UIVisualEffectView.class]) return YES;
    UIColor *bg = view.backgroundColor;
    if (bg && CGColorGetAlpha(bg.CGColor) > 0.05) return YES;
    CGColorRef layerBG = view.layer.backgroundColor;
    if (layerBG && CGColorGetAlpha(layerBG) > 0.05) return YES;
    NSString *cls = NSStringFromClass(view.class);
    if ([cls containsString:@"Panel"] || [cls containsString:@"Container"] || [cls containsString:@"Background"]) return YES;
    return NO;
}

static void WCDMenuSurfaceCollect(UIView *view, UIView *glass, CGRect menuBounds, NSInteger depth, CGRect *acc) {
    if (!view || depth > 4 || view == glass) return;
    if (WCDMenuSurfaceCandidate(view)) {
        CGRect r = [view convertRect:view.bounds toView:glass.superview];
        // 只认基本覆盖整个菜单的候选，跳过图标底下那种小色块
        if (CGRectGetWidth(r) >= CGRectGetWidth(menuBounds) * 0.6 &&
            CGRectGetHeight(r) >= CGRectGetHeight(menuBounds) * 0.6) {
            *acc = CGRectIsEmpty(*acc) ? r : CGRectUnion(*acc, r);
        }
    }
    for (UIView *sub in view.subviews) {
        if (sub == glass) continue;
        WCDMenuSurfaceCollect(sub, glass, menuBounds, depth + 1, acc);
    }
}

static void WCDApplyMenuGlass(UIView *menu) {
    if (!WCDLooksLikeFloatingMenu(menu)) return;
    CGRect bounds = menu.bounds;
    if (CGRectIsEmpty(bounds)) return;
    // 同一块菜单在 0.30s 内只处理一次（窗口 addSubview 扫描与触摸兜底扫描会重复打到这里）
    NSNumber *stamp = objc_getAssociatedObject(menu, WCDMenuGlassTimeKey);
    CFTimeInterval now = CACurrentMediaTime();
    if (stamp && now - stamp.doubleValue < 0.15) return;
    objc_setAssociatedObject(menu, WCDMenuGlassTimeKey, @(now), OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    WCDFauxGlassView *glass = WCDOwnedGlass(menu);
    BOOL fresh = (glass == nil);
    if (!glass) {
        glass = [[WCDFauxGlassView alloc] initWithFrame:bounds];
        glass.tag = WCDFauxGlassTag;
        [menu insertSubview:glass atIndex:0];
    }
    // 1.3.20：玻璃尺寸改成贴合菜单里真正的面板（原来那块灰框），不再铺满整个容器，
    // 否则玻璃底下会多出一截没有内容的透明／磨砂区域
    CGRect surface = CGRectZero;
    // 从子视图开始找，菜单容器自身不算候选（它就是那个「比灰框大」的外壳）
    for (UIView *sub in menu.subviews) {
        if (sub == glass) continue;
        WCDMenuSurfaceCollect(sub, glass, bounds, 0, &surface);
    }
    CGRect glassFrame = CGRectIsEmpty(surface) ? bounds : surface;
    glass.frame = glassFrame;
    glass.glassSquareCorners = NO;
    glass.glassCornerRadius = WCDMenuGlassCornerRadius;
    glass.glassTintScale = 0.62;   // 菜单要比输入栏更实一点，文字压在上面才清楚
    glass.glassEffectWeight = WCDMenuGlassEffectWeight;
    // 1.3.16：菜单走厚磨砂 —— 模糊放大 3 倍 + 半透明磨砂底，
    // 否则清掉系统底色后背后聊天内容会整片透上来（就是用户说的「玻璃透出了底色」）
    glass.glassBlurBoost = WCDMenuGlassBlurBoost;
    glass.glassSampleTintScale = 0.45;
    glass.glassFrost = (menu.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark)
        ? WCDMenuGlassFrostDark : WCDMenuGlassFrostLight;
    [menu sendSubviewToBack:glass];

    // 先抓真实采样；只有抓到了才清系统底色，否则菜单会变成一块没有内容依托的纯透明板
    BOOL sampled = NO;
    UIScrollView *source = WCDContentScrollViewForMenu(menu);
    if (source) {
        CGFloat pad = WCDGlassSamplePad * 0.55;
        CGRect padInSource = [source convertRect:CGRectInset(glassFrame, -pad, -pad) fromView:menu];
        if (CGRectGetWidth(padInSource) > 12.0 && CGRectGetHeight(padInSource) > 12.0) {
            glass.usesSampledBackdrop = YES;
            // 菜单是静态的，不挂 contentOffset 观察，避免背后列表滚动时反复重采样
            [glass attachBackdropRoot:source scroll:nil rectInRoot:padInSource inset:pad];
            sampled = [glass glassHasSampledImage];
        }
    }
    // 1.3.20：不再等采样成功才清灰底 —— 那块灰底就是老板要删的原框本体，与采样成败无关。
    // 先无条件摘掉，采样只负责给玻璃提供背后的画面；补采在后台补，不影响这层清理。
    WCDClearMenuChrome(menu, glass);
    if (!sampled) {
        __weak UIView *weakMenu = menu;
        __weak WCDFauxGlassView *weakGlass = glass;
        for (NSNumber *delay in @[@0.05, @0.16, @0.34]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                UIView *m = weakMenu;
                WCDFauxGlassView *g = weakGlass;
                if (!m || !g || !m.window || g.superview != m) return;
                if (!g.usesSampledBackdrop) {
                    UIScrollView *src = WCDContentScrollViewForMenu(m);
                    if (!src) return;
                    CGFloat pd = WCDGlassSamplePad * 0.55;
                    CGRect r = [src convertRect:CGRectInset(g.frame, -pd, -pd) fromView:m];
                    if (CGRectGetWidth(r) < 12.0 || CGRectGetHeight(r) < 12.0) return;
                    g.usesSampledBackdrop = YES;
                    [g attachBackdropRoot:src scroll:nil rectInRoot:r inset:pd];
                } else {
                    [g refreshSampledBackdropForced:YES];
                }
                [g setNeedsLayout];
                BOOL ok = [g glassHasSampledImage];
                WCDChatLog([NSString stringWithFormat:@"menu resample %.2f ok=%@", delay.doubleValue, ok ? @"Y" : @"N"]);
            });
        }
    }
    menu.clipsToBounds = NO;
    WCDChatLog([NSString stringWithFormat:@"menu glass cls=%@ size=%.0fx%.0f fresh=%@ sampled=%@",
                NSStringFromClass(menu.class), bounds.size.width, bounds.size.height,
                fresh ? @"Y" : @"N", sampled ? @"Y" : @"N"]);
}

static void WCDScanFloatingMenu(UIView *view, NSInteger depth) {
    if (!view || depth > 4) return;
    if (WCDLooksLikeFloatingMenu(view)) {
        WCDApplyMenuGlass(view);
        return;
    }
    for (UIView *sub in view.subviews) {
        WCDScanFloatingMenu(sub, depth + 1);
    }
}

static void WCDScanAllWindowsForMenu(void) {
    for (UIWindow *win in UIApplication.sharedApplication.windows) {
        if (win.hidden || win.alpha < 0.05) continue;
        WCDScanFloatingMenu(win, 0);
    }
}

// 1.3.15：扫描节流。列表滚动时 cell 复用会高频 addSubview，
// 旧实现每次都排两次全树扫描，是滑动卡顿的第二个来源；现在合并成每次最多两次、且带最小间隔。
static void WCDScheduleMenuScan(CFTimeInterval delay, CFTimeInterval *last, CFTimeInterval minGap) {
    CFTimeInterval now = CACurrentMediaTime();
    if (*last > 0.0 && now - *last < minGap) return;
    *last = now;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        WCDScanAllWindowsForMenu();
    });
}

static void (*WCDOriginalWindowDidAddSubview)(id, SEL, UIView *);
static void WCDHookWindowDidAddSubview(id self, SEL selector, UIView *view) {
    if (WCDOriginalWindowDidAddSubview) WCDOriginalWindowDidAddSubview(self, selector, view);
    if (!view || !WCDIsBelowIOS26()) return;
    static CFTimeInterval lastQuickScan = 0.0;
    static CFTimeInterval lastSlowScan = 0.0;
    // 只扫新加进来这棵子树就够（菜单通常整体 attach 进来），省掉全窗口遍历
    if (WCDLooksLikeFloatingMenu(view)) {
        WCDApplyMenuGlass(view);
        // 刚 attach 时往往还没布局（bounds 为空），补一次延迟重挂，保证第一次长按就成型
        __weak UIView *weakMenu = view;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            UIView *strongMenu = weakMenu;
            if (strongMenu && strongMenu.window) WCDApplyMenuGlass(strongMenu);
        });
        return;
    }
    if (CACurrentMediaTime() - lastQuickScan >= 0.08) {
        lastQuickScan = CACurrentMediaTime();
        __weak UIView *weakView = view;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.02 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            UIView *strongView = weakView;
            if (strongView) WCDScanFloatingMenu(strongView, 0);
        });
    }
    WCDScheduleMenuScan(0.22, &lastSlowScan, 0.30);
}

static void (*WCDOriginalApplicationSendEvent)(id, SEL, UIEvent *);
static void WCDHookApplicationSendEvent(id self, SEL selector, UIEvent *event) {
    if (WCDOriginalApplicationSendEvent) WCDOriginalApplicationSendEvent(self, selector, event);
    if (!event || !WCDIsBelowIOS26()) return;
    if (event.type != UIEventTypeTouches) return;
    BOOL began = NO;
    for (UITouch *touch in event.allTouches) {
        if (touch.phase == UITouchPhaseBegan) { began = YES; break; }
    }
    if (!began) return;
    // 1.3.15：兜底扫描节流放宽到 0.9s/次，滑动时不再被这个定时全窗遍历拖慢
    static CFTimeInterval lastMenuScan = 0.0;
    WCDScheduleMenuScan(0.55, &lastMenuScan, 0.90);
}

static void WCDPrepareChatBackdrop(UIView *inputBar) {
    // iOS 26+ 有系统 UIGlassEffect，无需这套低版本补齐逻辑
    if (!WCDChatTrueGlassEnabled || WCDIsBelowIOS26() == NO) return;
    if (WCDAdjustingChatBackdrop) return;
    if (!inputBar || inputBar.hidden || inputBar.alpha < 0.01) return;
    CGSize barSize = inputBar.bounds.size;
    if (barSize.width < 240.0 || barSize.height < 44.0) return;

    UIViewController *controller = WCDChatOwningViewController(inputBar);
    UIView *root = controller.view;
    if (!root || root == inputBar || ![inputBar isDescendantOfView:root]) return;

    CGRect barRect = [inputBar convertRect:inputBar.bounds toView:root];
    CGFloat rootH = CGRectGetHeight(root.bounds);
    if (barRect.size.height < 1.0 || barRect.origin.y <= 0.0 || barRect.origin.y >= rootH) return;

    UIScrollView *list = WCDChatMessageList(root, inputBar);
    UIView *host = WCDChatTopHost(root, inputBar);
    UIView *glassSuper = host.superview ? host.superview : root;

    WCDAdjustingChatBackdrop = YES;
    @try {
        // 1. 输入栏及上级容器透明，玻璃才有内容可采
        WCDChatClearBackgroundsUp(inputBar, root);
        WCDChatClearPlainBackgrounds(inputBar, barRect.size, 8);
        // 1.3.10：加号/搜索等图标有时挂在输入栏的宿主容器上，宿主也要一起扁平化
        UIView *barSuper = inputBar.superview;
        if (barSuper && barSuper != root && ![barSuper isKindOfClass:UIScrollView.class]) {
            WCDChatClearPlainBackgrounds(barSuper, barRect.size, 2);
        }
        // 1.3.11：顶部导航栏的返回/更多按钮同样会露出方块底，这里同步扁平化
        UINavigationBar *chatNavBar = WCDNavigationBar(controller);
        if (chatNavBar) WCDClearNavBarChrome(chatNavBar, 6);
        if (inputBar.clipsToBounds) inputBar.clipsToBounds = NO;

        // 2. 列表延伸到输入栏下方，并保证滚动到底时最后一条完整可见
        if (list) {
            WCDChatExtendToBottom((UIView *)list, root);
            CGFloat cover = rootH - CGRectGetMinY(barRect);
            CGFloat wanted = MAX(cover, list.contentInset.bottom);
            if (wanted > rootH - 44.0) wanted = rootH - 44.0;
            if (wanted < 0.0) wanted = 0.0;
            if (fabs(list.contentInset.bottom - wanted) > 0.5) {
                UIEdgeInsets inset = list.contentInset;
                inset.bottom = wanted;
                list.contentInset = inset;
                UIEdgeInsets indicator = list.verticalScrollIndicatorInsets;
                indicator.bottom = wanted;
                list.verticalScrollIndicatorInsets = indicator;
            }
        }

        // 3. 1.3.8：玻璃跟随输入栏做悬浮胶囊（Turrit/iOS26 形态），不再通栏覆盖整屏
        CGFloat sideInset = WCDGlassCapsuleSideInset;
        CGFloat topY = CGRectGetMinY(barRect) - WCDGlassCapsuleTopOverhang;
        CGFloat bottomY = MIN(rootH, CGRectGetMaxY(barRect) + WCDGlassCapsuleBottomOverhang);
        CGFloat glassW = MAX(80.0, CGRectGetWidth(root.bounds) - sideInset * 2.0);
        CGFloat glassH = MAX(28.0, bottomY - topY);
        CGRect frameInRoot = CGRectMake(sideInset, topY, glassW, glassH);
        if (frameInRoot.size.height < 1.0) return;

        WCDFauxGlassView *sheet = WCDChatFindSheet(glassSuper);
        if (!sheet) {
            sheet = [[WCDFauxGlassView alloc] initWithFrame:CGRectZero];
            sheet.tag = WCDChatSheetGlassTag;
            sheet.glassSquareCorners = NO;
            sheet.glassCornerRadius = 0.0;
            [glassSuper insertSubview:sheet atIndex:0];
        }
        sheet.glassFullBlur = YES;
        sheet.glassTintScale = WCDChatGlassTintScale;
        // 1.3.14：输入栏玻璃加重，贴近 Turrit 的强边缘折射与模糊
        sheet.glassEffectWeight = WCDChatGlassEffectWeight;

        CGRect sheetFrame = [glassSuper convertRect:frameInRoot fromView:root];
        if (!CGRectEqualToRect(sheet.frame, sheetFrame)) sheet.frame = sheetFrame;
        // 1.3.7：把消息列表（或根视图）作为采样源，实时抓取输入栏区域内容做玻璃
        sheet.usesSampledBackdrop = YES;
        UIView *sampleSource = list ? (UIView *)list : root;
        // 1.3.9：采样区向玻璃四周外扩，边缘折射才能取到玻璃「外部」的真实背景
        CGFloat samplePad = WCDGlassSamplePad * WCDChatGlassEffectWeight;
        CGRect paddedInRoot = CGRectInset(frameInRoot, -samplePad, -samplePad);
        CGRect sampleRect = [sampleSource convertRect:paddedInRoot fromView:root];
        [sheet attachBackdropRoot:sampleSource scroll:list rectInRoot:sampleRect inset:samplePad];

        // 4. 层级修正：玻璃必须在列表之上、输入栏宿主之下
        if ([glassSuper isEqual:root] && host) {
            UIView *listTop = list ? WCDChatTopHost(root, (UIView *)list) : nil;
            if (listTop && [root.subviews indexOfObject:sheet] < [root.subviews indexOfObject:listTop]) {
                [root insertSubview:sheet aboveSubview:listTop];
            }
            NSInteger hostIdx = [root.subviews indexOfObject:host];
            NSInteger sheetIdx = [root.subviews indexOfObject:sheet];
            if (hostIdx != NSNotFound && sheetIdx != NSNotFound && sheetIdx >= hostIdx) {
                [root insertSubview:sheet atIndex:hostIdx];
            }
        }

        WCDChatLog([NSString stringWithFormat:
                    @"chat backdrop root=%@ list=%@ bar={%.0f,%.0f,%.0f,%.0f} glassSuper=isRoot:%d sheet={%.0f,%.0f,%.0f,%.0f} listInset=%.0f",
                    NSStringFromClass(root.class),
                    list ? NSStringFromClass(list.class) : @"nil",
                    barRect.origin.x, barRect.origin.y, barRect.size.width, barRect.size.height,
                    [glassSuper isEqual:root] ? 1 : 0,
                    sheet.frame.origin.x, sheet.frame.origin.y, sheet.frame.size.width, sheet.frame.size.height,
                    list ? list.contentInset.bottom : -1.0]);
    } @finally {
        WCDAdjustingChatBackdrop = NO;
    }
}

static void WCDHookChatInputLayoutSubviews(id self, SEL selector) {
    if (WCDOriginalChatInputLayout) {
        ((void (*)(id, SEL))WCDOriginalChatInputLayout)(self, selector);
    }
    if ([self isKindOfClass:UIView.class]) {
        WCDPrepareChatBackdrop((UIView *)self);
    }
}

#pragma mark - Chat Input Bar Compatibility

static void WCDFindInputBarComponentsWalk(UIView *view, int depth, UIView **outGrowText, UIView **outMic) {
    if (!view || depth > 10) return;
    NSString *cls = NSStringFromClass(view.class);
    if (outGrowText && !*outGrowText && [cls isEqualToString:@"MMGrowTextView"]) {
        *outGrowText = view;
        return;
    }
    if (outMic && !*outMic && [cls isEqualToString:@"MMGrowDictationIconView"]) {
        *outMic = view;
        return;
    }
    for (UIView *sub in view.subviews) {
        WCDFindInputBarComponentsWalk(sub, depth + 1, outGrowText, outMic);
        if ((!outGrowText || *outGrowText) && (!outMic || *outMic)) return;
    }
}

static UIView *WCDFindCenterCapsuleFallback(UIView *view, UIView *inputBar, int depth) {
    if (!view || view.hidden || depth > 8) return nil;
    CGFloat barW = inputBar.bounds.size.width;
    if (view != inputBar) {
        CGRect r = [view convertRect:view.bounds toView:inputBar];
        if (r.size.width >= 120.0 && r.size.width < barW - 30.0 &&
            r.size.height >= 32.0 && r.size.height <= 180.0 &&
            r.origin.x >= 20.0) {
            return view;
        }
    }
    for (UIView *sub in view.subviews) {
        UIView *found = WCDFindCenterCapsuleFallback(sub, inputBar, depth + 1);
        if (found) return found;
    }
    return nil;
}

static void WCDFindInputBarComponents(UIView *inputBar, UIView **outTextPill,
                                      UIView **outGrowText, UIView **outMic) {
    UIView *growText = nil;
    UIView *mic = nil;
    WCDFindInputBarComponentsWalk(inputBar, 0, &growText, &mic);
    if (outGrowText) *outGrowText = growText;
    if (outMic) *outMic = mic;
    if (outTextPill) {
        CGFloat barW = inputBar.bounds.size.width;
        if (growText) {
            UIView *cur = growText.superview;
            while (cur && cur != inputBar) {
                if (cur.bounds.size.width >= 120.0 && cur.bounds.size.width < barW - 30.0 &&
                    cur.bounds.size.height >= 32.0) {
                    *outTextPill = cur;
                    break;
                }
                cur = cur.superview;
            }
        }
        if (!*outTextPill) {
            *outTextPill = WCDFindCenterCapsuleFallback(inputBar, inputBar, 0);
        }
    }
}

static BOOL WCDIsThirdPartyInputButton(UIView *sub, CGSize size) {
    if (!sub || sub.hidden || sub.alpha < 0.01) return NO;
    if (sub.class != UIButton.class) return NO;
    return (size.width >= 16.0 && size.width <= 44.0 &&
            size.height >= 16.0 && size.height <= 44.0);
}

static void WCDAdjustThirdPartyInputButtons(UIView *inputBar) {
    if (!inputBar || inputBar.hidden || WCDAdjustingInputButtons) return;
    CGRect barBounds = inputBar.bounds;
    if (barBounds.size.width < 220.0 || barBounds.size.height < 36.0) return;

    UIView *textPill = nil;
    UIView *growTextView = nil;
    UIView *micView = nil;
    WCDFindInputBarComponents(inputBar, &textPill, &growTextView, &micView);
    if (!textPill) return;

    CGRect pillRectInBar = [textPill convertRect:textPill.bounds toView:inputBar];
    if (CGRectIsEmpty(pillRectInBar)) return;

    NSMutableArray<UIButton *> *extraBtns = [NSMutableArray array];
    for (UIView *sub in inputBar.subviews) {
        if (WCDIsThirdPartyInputButton(sub, sub.frame.size)) {
            [extraBtns addObject:(UIButton *)sub];
        }
    }
    if (extraBtns.count == 0) return;

    WCDAdjustingInputButtons = YES;
    @try {
        // Place injected buttons between dictation mic (left) and emoji icon (starts at pillW - 38).
        CGFloat pillW = CGRectGetWidth(textPill.bounds);
        CGFloat cursorInPill = pillW - 38.0 - 4.0;
        for (UIButton *btn in extraBtns) {
            CGRect bf = btn.frame;
            CGFloat xInPill = floor(cursorInPill - bf.size.width);
            CGFloat xInBar = pillRectInBar.origin.x + xInPill;
            CGFloat yInBar = floor((barBounds.size.height - bf.size.height) * 0.5);
            CGRect target = CGRectMake(xInBar, yInBar, bf.size.width, bf.size.height);
            if (!CGRectEqualToRect(bf, target)) {
                [UIView performWithoutAnimation:^{
                    if (WCDOriginalUIButtonSetFrame) {
                        ((void (*)(id, SEL, CGRect))WCDOriginalUIButtonSetFrame)(btn, @selector(setFrame:), target);
                    } else {
                        btn.frame = target;
                    }
                }];
            }
            if (extraBtns.count == 1) {
                if (inputBar.subviews.lastObject != btn) [inputBar bringSubviewToFront:btn];
            } else {
                [inputBar bringSubviewToFront:btn];
            }
            cursorInPill = xInPill - 4.0;
        }

        if (micView && !micView.hidden && micView.alpha >= 0.01) {
            CGRect mf = micView.frame;
            CGFloat targetMicX = floor([textPill convertPoint:CGPointMake(cursorInPill, 0)
                                                        toView:micView.superview].x - mf.size.width);
            if (fabs(mf.origin.x - targetMicX) > 0.5) {
                mf.origin.x = targetMicX;
                [UIView performWithoutAnimation:^{
                    if (WCDOriginalDictationSetFrame) {
                        ((void (*)(id, SEL, CGRect))WCDOriginalDictationSetFrame)(micView, @selector(setFrame:), mf);
                    } else {
                        micView.frame = mf;
                    }
                }];
            }
            cursorInPill = [micView.superview convertPoint:CGPointMake(targetMicX, 0)
                                                  toView:textPill].x - 4.0;
        }

        if (growTextView) {
            CGRect gf = growTextView.frame;
            CGFloat rightEdge = [textPill convertPoint:CGPointMake(cursorInPill, 0)
                                               toView:growTextView.superview].x;
            CGFloat maxAllowedWidth = rightEdge - gf.origin.x - 2.0;
            if (maxAllowedWidth > 60.0 && gf.size.width > maxAllowedWidth) {
                gf.size.width = floor(maxAllowedWidth);
                growTextView.frame = gf;
            }
        }
    } @finally {
        WCDAdjustingInputButtons = NO;
    }
}

static void WCDHookUIButtonSetFrame(id self, SEL selector, CGRect frame) {
    if (!WCDAdjustingInputButtons && WCDInputToolViewBarClass && [(id)self class] == UIButton.class) {
        UIView *btn = (UIView *)self;
        UIView *sv = btn.superview;
        if (sv && [sv isKindOfClass:WCDInputToolViewBarClass] &&
            frame.size.width >= 16.0 && frame.size.width <= 44.0 &&
            frame.size.height >= 16.0 && frame.size.height <= 44.0) {
            UIView *textPill = nil;
            WCDFindInputBarComponents(sv, &textPill, NULL, NULL);
            if (textPill && sv.bounds.size.width >= 220.0 && sv.bounds.size.height >= 36.0) {
                CGRect pillRectInBar = [textPill convertRect:textPill.bounds toView:sv];
                if (!CGRectIsEmpty(pillRectInBar)) {
                    CGFloat pillW = CGRectGetWidth(textPill.bounds);
                    CGFloat xInPill = floor(pillW - 38.0 - 4.0 - frame.size.width);
                    CGRect target = CGRectMake(pillRectInBar.origin.x + xInPill,
                                               floor((sv.bounds.size.height - frame.size.height) * 0.5),
                                               frame.size.width, frame.size.height);
                    [UIView performWithoutAnimation:^{
                        ((void (*)(id, SEL, CGRect))WCDOriginalUIButtonSetFrame)(self, selector, target);
                    }];
                    WCDAdjustThirdPartyInputButtons(sv);
                    return;
                }
            }
        }
    }
    ((void (*)(id, SEL, CGRect))WCDOriginalUIButtonSetFrame)(self, selector, frame);
}

static UIView *WCDContainingInputToolBar(UIView *view) {
    if (!WCDInputToolViewBarClass) return nil;
    UIView *cur = view.superview;
    int depth = 0;
    while (cur && depth < 10) {
        if ([cur isKindOfClass:WCDInputToolViewBarClass]) return cur;
        cur = cur.superview;
        depth++;
    }
    return nil;
}

static void WCDHookNativeGlassLayout(id self, SEL selector) {
    ((void (*)(id, SEL))WCDOriginalNativeGlassLayout)(self, selector);
    UIView *inputBar = WCDContainingInputToolBar(self);
    if (inputBar) WCDAdjustThirdPartyInputButtons(inputBar);
}

static void WCDHookDictationSetFrame(id self, SEL selector, CGRect frame) {
    if (!WCDAdjustingInputButtons && !CGRectIsEmpty(frame)) {
        UIView *mic = (UIView *)self;
        UIView *inputBar = WCDContainingInputToolBar(mic);
        if (inputBar && !inputBar.hidden && inputBar.bounds.size.width >= 220.0) {
            UIView *textPill = nil;
            WCDFindInputBarComponents(inputBar, &textPill, NULL, NULL);
            if (textPill && mic.superview == textPill) {
                CGFloat cursorInPill = CGRectGetWidth(textPill.bounds) - 38.0 - 4.0;
                BOOL hasExtra = NO;
                for (UIView *sub in inputBar.subviews) {
                    if (WCDIsThirdPartyInputButton(sub, sub.frame.size)) {
                        hasExtra = YES;
                        cursorInPill = floor(cursorInPill - sub.frame.size.width) - 4.0;
                    }
                }
                if (hasExtra) {
                    CGFloat targetMicX = floor(cursorInPill - frame.size.width);
                    if (targetMicX > 60.0) {
                        frame.origin.x = targetMicX;
                    }
                    [UIView performWithoutAnimation:^{
                        ((void (*)(id, SEL, CGRect))WCDOriginalDictationSetFrame)(self, selector, frame);
                    }];
                    return;
                }
            }
        }
    }
    ((void (*)(id, SEL, CGRect))WCDOriginalDictationSetFrame)(self, selector, frame);
}

static void WCDHookLayoutDictationIcon(id self, SEL selector, id growTextView, id dictationIconView) {
    ((void (*)(id, SEL, id, id))WCDOriginalLayoutDictationIcon)(self, selector, growTextView, dictationIconView);
    if (!WCDInputToolViewBarClass || ![self isKindOfClass:UIView.class]) return;
    UIView *toolView = (UIView *)self;
    for (UIView *sub in toolView.subviews) {
        if ([sub isKindOfClass:WCDInputToolViewBarClass]) {
            WCDAdjustThirdPartyInputButtons(sub);
            return;
        }
    }
}

static void WCDHookInputToolBarLayoutSubviews(id self, SEL selector) {
    ((void (*)(id, SEL))WCDOriginalInputToolBarLayout)(self, selector);
    WCDAdjustThirdPartyInputButtons(self);
}

static void WCDHookInputToolBarAddSubview(id self, SEL selector, UIView *subview) {
    ((void (*)(id, SEL, UIView *))WCDOriginalInputToolBarAddSubview)(self, selector, subview);
    if (subview && subview.class == UIButton.class) {
        WCDAdjustThirdPartyInputButtons(self);
    }
}

#pragma mark - Search Bar Layout

static id WCDObjectProperty(id object, const char *name) {
    SEL selector = sel_registerName(name);
    Method method = class_getInstanceMethod(object_getClass(object), selector);
    if (!WCDMethodMatches(method, @encode(id), 2, NULL)) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(object, selector);
}

static UIView *WCDViewProperty(id object, const char *name) {
    id value = WCDObjectProperty(object, name);
    if ([value isKindOfClass:UIBarButtonItem.class]) value = [(UIBarButtonItem *)value customView];
    return [value isKindOfClass:UIView.class] ? value : nil;
}

static BOOL WCDViewIsVisibleIn(UIView *view, UIView *ancestor) {
    for (UIView *current = view; current; current = current.superview) {
        if (current.hidden || current.alpha < 0.01) return NO;
        if (current == ancestor) return YES;
    }
    return NO;
}

static void WCDMountWechatCapsule(UIView *view) {
    if (!view || CGRectIsEmpty(view.bounds)) return;
    if (!WCDIsBelowIOS26()) {
        Class corners = NSClassFromString(@"WCCornerConfiguration");
        id capsule = WCDObjectProperty(corners, "capsuleConfiguration");
        id configuration = WCDObjectProperty(capsule, "uiCornerConfiguration");
        SEL apply = sel_registerName("setCornerConfiguration:");
        if (configuration && WCDMethodMatches(class_getInstanceMethod(object_getClass(view), apply),
                                              @encode(void), 3, @encode(id))) {
            id previous = WCDObjectProperty(view, "cornerConfiguration");
            if (![previous isEqual:configuration]) {
                ((void (*)(id, SEL, id))objc_msgSend)(view, apply, configuration);
            }
            return;
        }
    }
    // This is WeChat's capsule compatibility implementation for older UIKit.
    Class stylerClass = NSClassFromString(@"MpNativeGlassView");
    SEL apply = sel_registerName("applyCapsuleTo:");
    if (![stylerClass isSubclassOfClass:UIView.class] ||
        !WCDMethodMatches(class_getInstanceMethod(stylerClass, apply), @encode(void), 3, @encode(id))) return;
    static UIView *styler;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ styler = [[stylerClass alloc] initWithFrame:CGRectZero]; });
    ((void (*)(id, SEL, id))objc_msgSend)(styler, apply, view);
}

static BOOL WCDIsSearchBackAction(NSString *action) {
    return [@[@"onNavigationBackItemClick:", @"onNavigationBackItemClick", @"onLeftBarButtonClick:",
              @"onBackButtonClick:", @"onBackButtonClick", @"backButtonClicked", @"backButtonClicked:",
              @"onVerticalBarBackClicked", @"onLeftBackButtonClick:", @"onBackBtnClick:",
              @"onBackBtnClick"] containsObject:action];
}

static UIControl *WCDFindSearchBackControl(UIView *view, NSUInteger depth, BOOL skipSearchBars) {
    if (!view || view.hidden || view.alpha < 0.01 || depth == 0) return nil;
    if (skipSearchBars && ([view isKindOfClass:WCDSearchBarClass] || [view isKindOfClass:UISearchBar.class])) return nil;
    if ([view isKindOfClass:UIControl.class]) {
        UIControl *control = (UIControl *)view;
        for (id target in control.allTargets) {
            UIControlEvents events[] = {UIControlEventTouchUpInside, UIControlEventPrimaryActionTriggered};
            for (NSUInteger index = 0; index < sizeof(events) / sizeof(events[0]); index++) {
                for (NSString *action in [control actionsForTarget:target forControlEvent:events[index]]) {
                    if (WCDIsSearchBackAction(action)) return control;
                }
            }
        }
    }
    for (UIView *subview in view.subviews) {
        UIControl *control = WCDFindSearchBackControl(subview, depth - 1, skipSearchBars);
        if (control) return control;
    }
    return nil;
}

static char WCDSearchNavGlassKey;

static void WCDMountSearchBackGlass(UIView *item, UIView *bar) {
    if (!WCDViewIsVisibleIn(item, bar) || CGRectIsEmpty(item.bounds)) return;
    UIView *host = item;
    for (UIView *ancestor = host; ancestor && ancestor != bar; ancestor = ancestor.superview) {
        if ([ancestor isKindOfClass:NSClassFromString(@"WCGlassEffectView")]) return;
        UIView *existing = objc_getAssociatedObject(ancestor, &WCDSearchNavGlassKey);
        if (existing && WCDViewIsVisibleIn(existing, ancestor)) return;
        if ([ancestor viewWithTag:0x57434c47].superview == ancestor || WCDOwnedGlass(ancestor)) return;
    }

    // WeChat uses this attachment for its own floating capsule buttons.
    SEL attach = sel_registerName("attachCapsuleGlassBackgroundToEntryView:");
    if (!WCDMethodMatches(class_getClassMethod(UIView.class, attach), @encode(id), 3, @encode(id))) return;
    id plate;
    BOOL previous = WCDMountingSearchNavGlass;
    WCDMountingSearchNavGlass = WCDIsBelowIOS26();
    @try {
        plate = ((id (*)(id, SEL, UIView *))objc_msgSend)(UIView.class, attach, host);
    } @finally {
        WCDMountingSearchNavGlass = previous;
    }
    if ([plate isKindOfClass:UIView.class]) {
        objc_setAssociatedObject(host, &WCDSearchNavGlassKey, plate, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static UIView *WCDSearchBackBeforeBox(UIView *view, UIView *bar, UIView *box, NSUInteger depth) {
    if (!view || view == box || view.hidden || view.alpha < 0.01 || depth == 0) return nil;
    if ([view isKindOfClass:UIButton.class]) {
        UIButton *button = (UIButton *)view;
        CGRect buttonRect = [button convertRect:button.bounds toView:bar];
        CGRect boxRect = [box convertRect:box.bounds toView:bar];
        BOOL rightToLeft = bar.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
        BOOL before = rightToLeft ? CGRectGetMinX(buttonRect) >= CGRectGetMaxX(boxRect) - 1.0
                                  : CGRectGetMaxX(buttonRect) <= CGRectGetMinX(boxRect) + 1.0;
        if (before && CGRectGetWidth(buttonRect) > 0 && CGRectGetHeight(buttonRect) > 0 &&
            CGRectGetMidY(buttonRect) >= CGRectGetMinY(boxRect) && CGRectGetMidY(buttonRect) <= CGRectGetMaxY(boxRect) &&
            (button.currentImage || button.configuration.image) && button.currentTitle.length == 0 &&
            button.configuration.title.length == 0 && button.configuration.attributedTitle.length == 0) return button;
    }
    for (UIView *subview in view.subviews) {
        UIView *button = WCDSearchBackBeforeBox(subview, bar, box, depth - 1);
        if (button) return button;
    }
    return nil;
}

#pragma mark - Search Result Overlap Fix

// The redesign turns WeChat's search bar into a floating overlay. Pages that
// never reserved room under the bar (FTS results, mini program search) keep a
// zero top inset, so the first row renders under the bar and cannot be tapped.
// We re-measure the overlap and raise the list inset to match.

static char WCDSearchListBaselineKey;
static char WCDSearchListScheduledKey;
static IMP WCDOriginalTableLayout;
static IMP WCDOriginalCollectionLayout;

static UIViewController *WCDOwningViewController(UIView *view) {
    for (UIResponder *responder = view.nextResponder; responder; responder = responder.nextResponder) {
        if ([responder isKindOfClass:UIViewController.class]) return (UIViewController *)responder;
    }
    return nil;
}

static BOOL WCDViewClassNamed(UIView *view, NSString *name) {
    Class cls = NSClassFromString(name);
    return cls && [view isKindOfClass:cls];
}

static BOOL WCDIsSearchBarView(UIView *view) {
    if (!view || view.hidden || view.alpha < 0.01 || CGRectIsEmpty(view.bounds)) return NO;
    if ([view isKindOfClass:UISearchBar.class]) return YES;
    if (WCDSearchBarClass && [view isKindOfClass:WCDSearchBarClass]) return YES;
    return WCDViewClassNamed(view, @"WCSearchBar") ||
           WCDViewClassNamed(view, @"WCWebSearchBar") ||
           WCDViewClassNamed(view, @"MMUISearchBar");
}

static BOOL WCDHasActiveSearchField(UIView *view, NSUInteger depth) {
    if (!view || depth == 0 || view.hidden || view.alpha < 0.01) return NO;
    if ([view isKindOfClass:UITextField.class] && view.isFirstResponder) return YES;
    for (UIView *subview in view.subviews) {
        if (WCDHasActiveSearchField(subview, depth - 1)) return YES;
    }
    return NO;
}

static BOOL WCDIsSearchContext(UIView *bar) {
    UIViewController *controller = WCDOwningViewController(bar);
    NSString *name = controller ? NSStringFromClass(controller.class).lowercaseString : nil;
    if (name.length &&
        ([name containsString:@"search"] || [name containsString:@"fts"])) return YES;
    return WCDHasActiveSearchField(bar, 6);
}

static void WCDScanResultLists(UIView *root, NSUInteger depth, UIScrollView **list, CGFloat *listArea,
                               UIScrollView **fallback, CGFloat *fallbackArea) {
    if (!root || depth == 0 || root.hidden || root.alpha < 0.01) return;
    if ([root isKindOfClass:UIScrollView.class]) {
        UIScrollView *scroll = (UIScrollView *)root;
        CGRect frame = scroll.frame;
        CGFloat width = CGRectGetWidth(frame);
        CGFloat height = CGRectGetHeight(frame);
        if (height > 1.0 && height >= width) {
            CGFloat area = width * height;
            if ([scroll isKindOfClass:UITableView.class] || [scroll isKindOfClass:UICollectionView.class]) {
                if (area > *listArea) {
                    *listArea = area;
                    *list = scroll;
                }
            } else if (area > *fallbackArea && scroll.contentSize.height > height + 1.0) {
                *fallbackArea = area;
                *fallback = scroll;
            }
        }
    }
    for (UIView *subview in root.subviews) {
        WCDScanResultLists(subview, depth - 1, list, listArea, fallback, fallbackArea);
    }
}

static void WCDApplySearchListInset(UIScrollView *list, UIView *bar) {
    if (!list || !bar || !list.superview || !bar.window) return;
    if (CGRectIsEmpty(list.bounds) || CGRectIsEmpty(bar.bounds)) return;
    if (!WCDViewIsVisibleIn(bar, bar.window)) return;
    if (WCDViewIsVisibleIn(bar, list)) return;

    CGRect barRect = [bar convertRect:bar.bounds toView:list.superview];
    CGRect listRect = list.frame;
    if (CGRectIsEmpty(barRect) || CGRectIsEmpty(listRect)) return;
    if (CGRectGetMaxX(barRect) <= CGRectGetMinX(listRect) ||
        CGRectGetMinX(barRect) >= CGRectGetMaxX(listRect)) return;

    CGFloat covered = CGRectGetMaxY(barRect) - CGRectGetMinY(listRect);
    if (!isfinite(covered) || covered <= 1.0) return;

    NSNumber *baseline = objc_getAssociatedObject(list, &WCDSearchListBaselineKey);
    if (!baseline) {
        baseline = @(list.contentInset.top);
        objc_setAssociatedObject(list, &WCDSearchListBaselineKey, baseline,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    CGFloat target = WCDSearchListInset(covered, baseline.doubleValue);
    if (target <= 0 || fabs(list.contentInset.top - target) <= 0.5) return;

    CGFloat previous = list.contentInset.top;
    UIEdgeInsets inset = list.contentInset;
    inset.top = target;
    list.contentInset = inset;
    UIEdgeInsets indicator = list.scrollIndicatorInsets;
    indicator.top = target;
    list.scrollIndicatorInsets = indicator;
    if (list.contentOffset.y <= 0.5 - previous) {
        list.contentOffset = CGPointMake(list.contentOffset.x, -target);
    }
    NSLog(@"[WCDuoStyle] search list top inset %.1f -> %.1f (covered %.1f)", previous, target, covered);
}

static void WCDFixSearchListInsets(UIView *bar) {
    if (!NSThread.isMainThread || !bar || !bar.window) return;
    if (!WCDIsSearchContext(bar)) return;
    UIViewController *controller = WCDOwningViewController(bar);
    UIView *root = controller.viewIfLoaded;
    if (!root || !root.window) return;
    UIScrollView *list = nil;
    UIScrollView *fallback = nil;
    CGFloat listArea = 0;
    CGFloat fallbackArea = 0;
    WCDScanResultLists(root, 6, &list, &listArea, &fallback, &fallbackArea);
    WCDApplySearchListInset(list ?: fallback, bar);
}

static void WCDFixSearchListInsetsDeferred(UIView *bar) {
    if (!bar || objc_getAssociatedObject(bar, &WCDSearchListScheduledKey)) return;
    objc_setAssociatedObject(bar, &WCDSearchListScheduledKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    __weak UIView *weakBar = bar;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIView *strongBar = weakBar;
        if (!strongBar) return;
        objc_setAssociatedObject(strongBar, &WCDSearchListScheduledKey, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        WCDFixSearchListInsets(strongBar);
    });
}

static void WCDReflowSearchResults(UIView *bar) {
    WCDFixSearchListInsets(bar);
    WCDFixSearchListInsetsDeferred(bar);
}

static UIView *WCDOverlappingSearchBar(UIView *view) {
    UIView *current = view;
    for (NSUInteger depth = 0; current && depth < 6; depth++, current = current.superview) {
        UIView *parent = current.superview;
        if (!parent) break;
        for (UIView *sibling in parent.subviews) {
            if (sibling == current) continue;
            if (WCDIsSearchBarView(sibling)) return sibling;
        }
    }
    return nil;
}

static UIView *WCDFirstSearchBarInView(UIView *root, NSUInteger depth) {
    if (!root || depth == 0 || root.hidden || root.alpha < 0.01) return nil;
    if (WCDIsSearchBarView(root)) return root;
    for (UIView *subview in root.subviews) {
        UIView *bar = WCDFirstSearchBarInView(subview, depth - 1);
        if (bar) return bar;
    }
    return nil;
}

static void WCDHookListLayoutSubviews(id self, SEL selector, IMP original) {
    if (original) ((void (*)(id, SEL))original)(self, selector);
    if (!NSThread.isMainThread) return;
    UIView *bar = WCDOverlappingSearchBar((UIView *)self);
    if (!bar || !WCDIsSearchContext(bar)) return;
    WCDApplySearchListInset((UIScrollView *)self, bar);
}

static void WCDHookTableLayoutSubviews(id self, SEL selector) {
    WCDHookListLayoutSubviews(self, selector, WCDOriginalTableLayout);
}

static void WCDHookCollectionLayoutSubviews(id self, SEL selector) {
    WCDHookListLayoutSubviews(self, selector, WCDOriginalCollectionLayout);
}

static void WCDStyleSearchBar(UIView *bar) {
    UIView *box = WCDViewProperty(bar, "searchBoxContainer");
    if (WCDViewIsVisibleIn(box, bar)) WCDMountWechatCapsule(box);

    UIView *back = WCDViewProperty(bar, "leftBarButtonItem");
    if (!WCDViewIsVisibleIn(back, bar)) back = WCDFindSearchBackControl(bar, 6, NO);
    if (!back && WCDViewIsVisibleIn(box, bar)) back = WCDSearchBackBeforeBox(bar, bar, box, 6);
    WCDMountSearchBackGlass(back, bar);
}

static CGFloat WCDHookSearchBackdropProgress(id self, SEL selector) {
    return 0.0;
}

static UIView *WCDHookBrandSearchHeader(id self, SEL selector, UIViewController *owner) {
    UIView *header = ((UIView *(*)(id, SEL, UIViewController *))WCDOriginalBrandSearchHeader)(self, selector, owner);
    if (![owner isKindOfClass:NSClassFromString(@"BrandSessionViewController")] ||
        ![header isKindOfClass:WCDSearchBarClass]) return header;

    SEL apply = sel_registerName("applyLiquidGlassRedesignMainTabStyle");
    if (WCDMethodMatches(class_getInstanceMethod(object_getClass(header), apply), @encode(void), 2, NULL)) {
        ((void (*)(id, SEL))objc_msgSend)(header, apply);
    }
    return header;
}

static void WCDHookSearchBarLayoutSubviews(id self, SEL selector) {
    ((void (*)(id, SEL))WCDOriginalSearchBarLayout)(self, selector);
    if (WCDIsBelowIOS26() && object_getClass(self) == WCDSearchBarClass) {
        SEL unified = sel_registerName("setUnifiedSearchBarVisualStyleEnabled:");
        if (WCDMethodMatches(class_getInstanceMethod(WCDSearchBarClass, unified), @encode(void), 3, @encode(BOOL))) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(self, unified, YES);
        }
    }
    WCDStyleSearchBar(self);
    WCDReflowSearchResults(self);
}

static void WCDHookSearchLeftItem(id self, SEL selector, UIBarButtonItem *item) {
    ((void (*)(id, SEL, UIBarButtonItem *))WCDOriginalSearchLeftItem)(self, selector, item);
    [self setNeedsLayout];
}

static void WCDHookSearchScreenLayout(id self, SEL selector) {
    ((void (*)(id, SEL))WCDOriginalSearchScreenLayout)(self, selector);

    UIView *rootView = ((UIViewController *)self).viewIfLoaded;
    UIView *searchBar = WCDFirstSearchBarInView(rootView, 6);
    if (searchBar) WCDReflowSearchResults(searchBar);

    UIView *container = WCDViewProperty(self, "navBarContainerView");
    if (!container.window || container.hidden) return;

    UIView *back = WCDFindSearchBackControl(container, 6, YES);
    UIView *icon = WCDViewProperty(self, "backIconView");
    if (!back && WCDViewIsVisibleIn(icon, container)) {
        for (UIView *host = icon; host && host != container; host = host.superview) {
            if ([host isKindOfClass:WCDSearchBarClass] || [host isKindOfClass:UISearchBar.class]) break;
            if ([host isKindOfClass:UIControl.class] ||
                (host.userInteractionEnabled && host.gestureRecognizers.count > 0)) {
                back = host;
                break;
            }
        }
    }
    WCDMountSearchBackGlass(back, container);
}

static void WCDHookLegacySearchBarLayout(id self, SEL selector) {
    SEL capsule = sel_registerName("setCapsuleStyleEnabled:");
    if (WCDMethodMatches(class_getInstanceMethod(object_getClass(self), capsule),
                         @encode(void), 3, @encode(BOOL))) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(self, capsule, YES);
    }
    ((void (*)(id, SEL))WCDOriginalLegacySearchBarLayout)(self, selector);
    UIView *field = WCDViewProperty(self, "getTextField");
    if (WCDViewIsVisibleIn(field, self)) {
        Class util = NSClassFromString(@"ContactUIUtil");
        SEL appearance = sel_registerName("layoutDuoSearchBarAppearance:");
        if (WCDMethodMatches(class_getClassMethod(util, appearance), @encode(void), 3, @encode(id))) {
            ((void (*)(id, SEL, id))objc_msgSend)(util, appearance, self);
        }
        WCDMountWechatCapsule(field);
    }

    UIView *back = WCDFindSearchBackControl(self, 6, NO);
    WCDMountSearchBackGlass(back, self);

    WCDReflowSearchResults(field ?: self);
}

static void WCDHookWebSearchBarLayout(id self, SEL selector) {
    ((void (*)(id, SEL))WCDOriginalWebSearchBarLayout)(self, selector);
    WCDStyleSearchBar(self);
    WCDReflowSearchResults(self);
}

static BOOL WCDHookWebSearchCapsuleEnabled(id self, SEL selector) {
    return YES;
}

static void WCDHookContactsImportCellLayout(id self, SEL selector) {
    ((void (*)(id, SEL))WCDOriginalContactsImportCellLayout)(self, selector);
    UIView *button = WCDViewProperty(self, "addButton");
    if (WCDViewIsVisibleIn(button, self)) WCDMountWechatCapsule(button);
}

static UIColor *WCDAddFriendDarkBackground(UIViewController *controller) {
    if (controller.traitCollection.userInterfaceStyle != UIUserInterfaceStyleDark) return nil;
    id color = WCDObjectProperty(NSClassFromString(@"WCColor"), "BG_Layer_2");
    return [color isKindOfClass:UIColor.class] ? color : nil;
}

static void WCDHookAddFriendUpdateSearchBar(id self, SEL selector) {
    ((void (*)(id, SEL))WCDOriginalAddFriendUpdateSearchBar)(self, selector);
    UIViewController *controller = self;
    UIColor *background = WCDAddFriendDarkBackground(controller);
    if (!background) return;

    controller.viewIfLoaded.backgroundColor = background;
    WCDViewProperty(self, "realView").backgroundColor = background;
    WCDViewProperty(self, "extendedContentView").backgroundColor = background;

    Ivar infoIvar = class_getInstanceVariable(object_getClass(self), "m_tableViewInfo");
    id info = infoIvar ? object_getIvar(self, infoIvar) : nil;
    UIView *table = WCDViewProperty(info, "getTableView");
    table.backgroundColor = background;
    if ([table isKindOfClass:UITableView.class]) ((UITableView *)table).backgroundView.backgroundColor = background;

    id state = WCDObjectProperty(self, "duoAdaptationState");
    WCDViewProperty(state, "redesignSearchBar").backgroundColor = background;
}

static UIColor *WCDHookAddFriendListColor(id self, SEL selector) {
    return WCDAddFriendDarkBackground(self) ?:
        ((UIColor *(*)(id, SEL))WCDOriginalAddFriendListColor)(self, selector);
}

static UIColor *WCDHookAddFriendNavigationColor(id self, SEL selector) {
    return WCDAddFriendDarkBackground(self) ?:
        ((UIColor *(*)(id, SEL))WCDOriginalAddFriendNavigationColor)(self, selector);
}

#pragma mark - Table Cell Forwarding Shim

@interface WCDNilTextShim : NSObject
+ (instancetype)shared;
- (NSString *)text;
@end

@implementation WCDNilTextShim
+ (instancetype)shared {
    static WCDNilTextShim *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ instance = [[WCDNilTextShim alloc] init]; });
    return instance;
}
- (NSString *)text { return nil; }
@end

static id WCDHookUIViewForwardingTarget(id self, SEL selector, SEL aSelector) {
    if (aSelector == @selector(text)) {
        UIView *cur = [(UIView *)self superview];
        int depth = 0;
        while (cur && depth < 5) {
            if ([cur isKindOfClass:UITableViewCell.class]) {
                return [WCDNilTextShim shared];
            }
            cur = cur.superview;
            depth++;
        }
    }
    return ((id (*)(id, SEL, SEL))WCDOriginalUIViewForwardingTarget)(self, selector, aSelector);
}

#pragma mark - Sidebar Snapshot (iOS < 26)

static CGRect WCDSidebarCropRect(UIView *view, UIWindow *window, CGRect pageRect) {
    if (!WCDViewIsVisibleIn(view, window)) return CGRectNull;
    CGRect rect = [view convertRect:view.bounds toView:window];
    if (CGRectIsEmpty(rect) || !CGRectContainsRect(pageRect, rect)) return CGRectNull;
    return CGRectOffset(rect, -pageRect.origin.x, -pageRect.origin.y);
}

static UIImage *WCDCaptureSidebarPage(id<UIViewControllerContextTransitioning> transition,
                                      WCDSidebarCapture *capture) {
    if (!NSThread.isMainThread) return nil;
    UIViewController *from = [transition viewControllerForKey:UITransitionContextFromViewControllerKey];
    UIViewController *owner = from.tabBarController ?: from.navigationController ?: from;
    UIView *source = owner.viewIfLoaded;
    UIWindow *window = source.window;
    if (!window || !WCDViewIsVisibleIn(source, window)) return nil;

    CGRect rect = [source convertRect:source.bounds toView:window];
    if (CGRectIsEmpty(rect) || !CGRectContainsRect(window.bounds, rect)) return nil;

    UITabBarController *tabs = [owner isKindOfClass:UITabBarController.class] ? (UITabBarController *)owner : nil;
    UINavigationController *nav = [from isKindOfClass:UINavigationController.class]
        ? (UINavigationController *)from : from.navigationController;
    if (!nav && [tabs.selectedViewController isKindOfClass:UINavigationController.class]) {
        nav = (UINavigationController *)tabs.selectedViewController;
    }
    capture->navigationRect = WCDSidebarCropRect(nav.navigationBar, window, rect);
    capture->tabBarRect = WCDSidebarCropRect(tabs.tabBar, window, rect);

    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.scale = window.screen.scale;
    format.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:rect.size format:format];
    __block BOOL drawn = NO;
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        [[UIColor.systemBackgroundColor resolvedColorWithTraitCollection:source.traitCollection] setFill];
        UIRectFill((CGRect){CGPointZero, rect.size});
        CGRect windowFrame = CGRectOffset(window.bounds, -rect.origin.x, -rect.origin.y);
        drawn = [window drawViewHierarchyInRect:windowFrame afterScreenUpdates:NO];
    }];
    return drawn ? image : nil;
}

static void WCDRunSidebarPush(id self, SEL selector, id<UIViewControllerContextTransitioning> transition,
                              IMP original, BOOL usePreset) {
    WCDSidebarCapture capture = {.navigationRect = CGRectNull, .tabBarRect = CGRectNull};
    __attribute__((objc_precise_lifetime)) UIImage *page = WCDCaptureSidebarPage(transition, &capture);
    capture.page = page;
    WCDSidebarCapture *previous = WCDCurrentSidebarCapture;
    WCDCurrentSidebarCapture = &capture;
    id preset = usePreset ? WCDObjectProperty(self, "presetSnapshotImage") : nil;
    SEL setPreset = sel_registerName("setPresetSnapshotImage:");
    BOOL replacePreset = page && [preset isKindOfClass:UIImage.class] &&
        fabs(page.size.width - ((UIImage *)preset).size.width) * page.scale <= 1.0 &&
        fabs(page.size.height - ((UIImage *)preset).size.height) * page.scale <= 1.0 &&
        WCDMethodMatches(class_getInstanceMethod(object_getClass(self), setPreset), @encode(void), 3, @encode(id));
    @try {
        if (replacePreset) ((void (*)(id, SEL, id))objc_msgSend)(self, setPreset, page);
        ((void (*)(id, SEL, id))original)(self, selector, transition);
    } @finally {
        WCDCurrentSidebarCapture = previous;
        if (replacePreset) ((void (*)(id, SEL, id))objc_msgSend)(self, setPreset, preset);
    }
}

static void WCDHookSidebarPush(id self, SEL selector, id<UIViewControllerContextTransitioning> transition) {
    WCDRunSidebarPush(self, selector, transition, WCDOriginalSidebarPush, NO);
}

static void WCDHookMiniTaskPush(id self, SEL selector, id<UIViewControllerContextTransitioning> transition) {
    WCDRunSidebarPush(self, selector, transition, WCDOriginalMiniTaskPush, YES);
}

static UIImage *WCDCropSidebarBar(UIImage *page, CGRect rect, UIImage *original) {
    if (!page.CGImage || !original || CGRectIsNull(rect)) return original;
    CGFloat scale = page.scale;
    if (fabs(rect.size.width - original.size.width) * scale > 1.0 ||
        fabs(rect.size.height - original.size.height) * scale > 1.0) return original;
    CGRect pixels = CGRectApplyAffineTransform(rect, CGAffineTransformMakeScale(scale, scale));
    CGImageRef crop = CGImageCreateWithImageInRect(page.CGImage, pixels);
    if (!crop) return original;
    UIImage *image = [UIImage imageWithCGImage:crop scale:scale orientation:UIImageOrientationUp];
    CGImageRelease(crop);
    return image;
}

static UIImage *WCDHookSidebarSnapshot(id self, SEL selector, UIImage *content, UIImage *navigation,
                                       CGRect navigationFrame, UIImage *tabBar, CGFloat width, CGFloat height) {
    WCDSidebarCapture *capture = WCDCurrentSidebarCapture;
    UIImage *page = capture ? capture->page : nil;
    if (page && fabs(page.size.width - width) * page.scale < 1.0 &&
        fabs(page.size.height - height) * page.scale < 1.0) {
        return page;
    }
    if (page) {
        navigation = WCDCropSidebarBar(page, capture->navigationRect, navigation);
        tabBar = WCDCropSidebarBar(page, capture->tabBarRect, tabBar);
    }
    return ((UIImage *(*)(id, SEL, UIImage *, UIImage *, CGRect, UIImage *, CGFloat, CGFloat))
            WCDOriginalSidebarSnapshot)(self, selector, content, navigation, navigationFrame, tabBar, width, height);
}

static UIImage *WCDHookMiniTaskSnapshot(id self, SEL selector, UIImage *content, UIImage *tabBar,
                                        BOOL autoNav, CGSize canvas) {
    WCDSidebarCapture *capture = WCDCurrentSidebarCapture;
    UIImage *page = capture ? capture->page : nil;
    CGSize size = canvas.width > 0 && canvas.height > 0 ? canvas : content.size;
    if (page && fabs(page.size.width - size.width) * page.scale < 1.0 &&
        fabs(page.size.height - size.height) * page.scale < 1.0) {
        return page;
    }
    if (page) tabBar = WCDCropSidebarBar(page, capture->tabBarRect, tabBar);
    return ((UIImage *(*)(id, SEL, UIImage *, UIImage *, BOOL, CGSize))WCDOriginalMiniTaskSnapshot)
        (self, selector, content, tabBar, autoNav, canvas);
}

#pragma mark - Existing View Sweep

static void WCDCleanExistingViews(UIView *view) {
    if (!view) return;
    if (WCDBarItemCustomViewClass && [view isKindOfClass:WCDBarItemCustomViewClass]) {
        WCDEnhanceBarItemView(view);
    }
    if (WCDRightTopMenuBtnClass && [view isKindOfClass:WCDRightTopMenuBtnClass]) {
        WCDEnhanceBarItemView(view);
    }
    if (WCDIsBelowIOS26()) {
        if (WCDSoftEdgeViewClass && [view isKindOfClass:WCDSoftEdgeViewClass]) {
            WCDDisableBrokenBackdrop(view);
        }
        if (WCDBizGlassViewClass && [view isKindOfClass:WCDBizGlassViewClass]) {
            WCDHideBizGlassView(view);
        }
        if (WCDFallbackContainerClass && [view isKindOfClass:WCDFallbackContainerClass]) {
            WCDEnhanceFallbackContainer(view);
        }
        if (WCDTabBarClass && [view isKindOfClass:WCDTabBarClass]) {
            WCDEnhanceTabBar((UITabBar *)view);
        }
    }
    for (UIView *subview in view.subviews) {
        WCDCleanExistingViews(subview);
    }
}

#pragma mark - Top Safe-Area Fix (iOS < 26)

static UIWindow *WCDMainWindow(void) {
    if (WCDHasMainWindow) {
        id window = ((id (*)(id, SEL))objc_msgSend)(WCDUiUtil, NSSelectorFromString(@"mainWindow"));
        if ([window isKindOfClass:UIWindow.class] && ![window isHidden]) return window;
    }
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class] ||
            scene.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.isKeyWindow && !window.hidden && window.windowLevel == UIWindowLevelNormal) return window;
        }
    }
    return nil;
}

static UINavigationBar *WCDNavigationBar(UIViewController *controller) {
    UIView *view = controller.viewIfLoaded;
    UIWindow *window = view.window;
    UINavigationController *nav = controller.navigationController;
    UINavigationBar *bar = nav.navigationBar;
    if (!window || !UIInterfaceOrientationIsPortrait(window.windowScene.interfaceOrientation) ||
        controller.prefersStatusBarHidden || nav.navigationBarHidden || bar.hidden ||
        !bar || bar.alpha <= 0 || bar.window != window) return nil;
    return bar;
}

static CGFloat WCDCorrectStatusHeight(CGFloat original, UIInterfaceOrientation requested) {
    if (!NSThread.isMainThread || WCDMeasuringStatus ||
        UIDevice.currentDevice.userInterfaceIdiom != UIUserInterfaceIdiomPhone) return original;
    WCDMeasuringStatus = YES;
    @try {
        UIViewController *controller = (__bridge id)WCDPageContext;
        UIWindow *window = controller.viewIfLoaded.window ?: WCDMainWindow();
        if (!window || !UIInterfaceOrientationIsPortrait(window.windowScene.interfaceOrientation) ||
            controller.prefersStatusBarHidden) return original;
        UIStatusBarManager *manager = window.windowScene.statusBarManager;
        if (!manager || (manager.statusBarHidden && !WCDNavigationBar(controller))) return original;
        UIView *navigationView = controller.navigationController.viewIfLoaded;
        if (navigationView.window == window) {
            CGRect navigationFrame = [navigationView convertRect:navigationView.bounds toView:window];
            if (fabs(CGRectGetMinY(navigationFrame) - CGRectGetMinY(window.bounds)) >
                1.0 / window.screen.scale) return original;
        }
        UIInterfaceOrientation current = window.windowScene.interfaceOrientation;
        if (requested != UIInterfaceOrientationUnknown && requested != current) return original;
        CGFloat statusTop = 0;
        if (!manager.statusBarHidden && !CGRectIsEmpty(manager.statusBarFrame)) {
            CGRect frame = [window convertRect:manager.statusBarFrame
                           fromCoordinateSpace:window.windowScene.coordinateSpace];
            CGRect overlap = CGRectIntersection(window.bounds, frame);
            if (!CGRectIsNull(overlap) && !CGRectIsEmpty(overlap)) {
                statusTop = CGRectGetMaxY(overlap) - CGRectGetMinY(window.bounds);
            }
        }
        return WCDStatusFloor(original, window.safeAreaInsets.top, statusTop);
    } @finally {
        WCDMeasuringStatus = NO;
    }
}

static CGFloat WCDStatusHeight(id self, SEL selector, NSInteger orientation) {
    CGFloat original = ((CGFloat (*)(id, SEL, NSInteger))WCDOriginalStatus)(self, selector, orientation);
    return WCDCorrectStatusHeight(original, (UIInterfaceOrientation)orientation);
}

static CGFloat WCDPageHeight(UIViewController *controller, SEL selector, IMP implementation,
                             BOOL isStatusHeight) {
    if (!NSThread.isMainThread) return ((CGFloat (*)(id, SEL))implementation)(controller, selector);
    void *previous = WCDPageContext;
    WCDPageContext = (__bridge void *)controller;
    @try {
        CGFloat original = ((CGFloat (*)(id, SEL))implementation)(controller, selector);
        if (isStatusHeight) return WCDCorrectStatusHeight(original, UIInterfaceOrientationUnknown);
        if (UIDevice.currentDevice.userInterfaceIdiom != UIUserInterfaceIdiomPhone ||
            !(controller.edgesForExtendedLayout & UIRectEdgeTop)) return original;
        UINavigationBar *bar = WCDNavigationBar(controller);
        if (!bar || (!bar.translucent && !controller.extendedLayoutIncludesOpaqueBars)) return original;
        UIView *view = controller.viewIfLoaded;
        CGRect frame = [bar convertRect:bar.bounds toView:view];
        if (CGRectIsEmpty(CGRectIntersection(view.bounds, frame))) return original;
        return WCDContentFloor(original, CGRectGetMinY(frame), CGRectGetMaxY(frame),
                               CGRectGetMinY(view.bounds), CGRectGetMaxY(view.bounds));
    } @finally {
        WCDPageContext = previous;
    }
}

static CGFloat WCDContentHeight(id self, SEL selector) {
    return WCDPageHeight(self, selector, WCDOriginalContent, NO);
}
static CGFloat WCDSafeTopHeight(id self, SEL selector) {
    return WCDPageHeight(self, selector, WCDOriginalSafeTop, NO);
}
static CGFloat WCDTranslucentHeight(id self, SEL selector) {
    return WCDPageHeight(self, selector, WCDOriginalTranslucent, NO);
}
static CGFloat WCDPageStatusHeight(id self, SEL selector) {
    return WCDPageHeight(self, selector, WCDOriginalPageStatus, YES);
}

static void WCDInvalidateLayout(UIViewController *controller) {
    [controller.viewIfLoaded setNeedsLayout];
    for (UIViewController *child in controller.childViewControllers) WCDInvalidateLayout(child);
    if (controller.presentedViewController) WCDInvalidateLayout(controller.presentedViewController);
}

#pragma mark - Hook Installation

static unsigned WCDInstallVisualSwitchHooks(void) {
    unsigned installed = 0;
    Class uiConfig = NSClassFromString(@"WCUIConfig");
    if (uiConfig) {
        Class uiConfigMeta = object_getClass(uiConfig);
        installed += WCDInstallMethod(uiConfigMeta, sel_registerName("isLiquidGlassRedesignEnabled"),
                                      (IMP)WCDHookReturnYES, &WCDOriginalLiquidGlassEnabled,
                                      @encode(BOOL), 2, NULL);
        installed += WCDInstallMethod(uiConfigMeta, sel_registerName("isLargeNavigationItem"),
                                      (IMP)WCDHookReturnYES, &WCDOriginalLargeNavigationItem,
                                      @encode(BOOL), 2, NULL);
        if (!WCDIsBelowIOS26()) {
            installed += WCDInstallMethod(uiConfigMeta, sel_registerName("isCustomTabBarEnabled"),
                                          (IMP)WCDHookReturnYES, &WCDOriginalCustomTabBarEnabled,
                                          @encode(BOOL), 2, NULL);
        }
    }
    Class glassState = NSClassFromString(@"WCLiquidGlassRedesignState");
    if (glassState) {
        installed += WCDInstallMethod(glassState, sel_registerName("enabled"),
                                      (IMP)WCDHookReturnYES, &WCDOriginalLiquidGlassStateEnabled,
                                      @encode(BOOL), 2, NULL);
    }
    Class ftsSearchMgr = NSClassFromString(@"FTSWebSearchMgr");
    if (ftsSearchMgr) {
        installed += WCDInstallMethod(object_getClass(ftsSearchMgr), sel_registerName("isDuoNewStyleEnabled"),
                                      (IMP)WCDHookReturnYES, &WCDOriginalFTSDuoNewStyleEnabled,
                                      @encode(BOOL), 2, NULL);
    }
    Class mainFrameVC = NSClassFromString(@"NewMainFrameViewController");
    if (mainFrameVC) {
        installed += WCDInstallMethod(mainFrameVC, sel_registerName("usesContactListSearchBarStyle"),
                                      (IMP)WCDHookUsesContactListSearchBarStyle, &WCDOriginalUsesContactListSearchBarStyle,
                                      @encode(BOOL), 2, NULL);
    }
    return installed;
}

static unsigned WCDInstallSoftEdgeHooks(void) {
    if (!WCDIsBelowIOS26()) return 0;
    unsigned installed = 0;
    WCDSoftEdgeViewClass = NSClassFromString(@"MMNavigationBarSoftEdgeEffectView");
    if (!WCDSoftEdgeViewClass) return 0;
    WCDBackdropLayerSelector = sel_registerName("backdropLayer");
    installed += WCDInstallMethod(WCDSoftEdgeViewClass, @selector(initWithFrame:),
                                  (IMP)WCDHookSoftEdgeInitWithFrame, &WCDOriginalSoftEdgeInit,
                                  @encode(id), 3, @encode(CGRect));
    installed += WCDInstallMethod(WCDSoftEdgeViewClass, @selector(layoutSubviews),
                                  (IMP)WCDHookSoftEdgeLayoutSubviews, &WCDOriginalSoftEdgeLayout,
                                  @encode(void), 2, NULL);
    installed += WCDInstallMethod(WCDSoftEdgeViewClass, sel_registerName("refreshBlurEffect"),
                                  (IMP)WCDHookSoftEdgeRefreshBlur, &WCDOriginalSoftEdgeRefresh,
                                  @encode(void), 2, NULL);
    return installed;
}

static unsigned WCDInstallLowIOSGlassHooks(void) {
    unsigned installed = 0;

    // Cross-version UI hooks (iOS 26+ uses native UIGlassEffect, iOS < 26 uses faux glass)
    WCDBarItemCustomViewClass = NSClassFromString(@"MMBarItemCustomView");
    if (WCDBarItemCustomViewClass) {
        installed += WCDInstallMethod(WCDBarItemCustomViewClass, @selector(intrinsicContentSize),
                                      (IMP)WCDHookBarItemIntrinsicContentSize, &WCDOriginalBarItemIntrinsicSize,
                                      @encode(CGSize), 2, NULL);
        installed += WCDInstallMethod(WCDBarItemCustomViewClass, @selector(sizeThatFits:),
                                      (IMP)WCDHookBarItemSizeThatFits, &WCDOriginalBarItemSizeThatFits,
                                      @encode(CGSize), 3, @encode(CGSize));
        installed += WCDInstallMethod(WCDBarItemCustomViewClass, @selector(layoutSubviews),
                                      (IMP)WCDHookBarItemLayoutSubviews, &WCDOriginalBarItemLayout,
                                      @encode(void), 2, NULL);
        installed += WCDInstallMethod(WCDBarItemCustomViewClass, @selector(didMoveToSuperview),
                                      (IMP)WCDHookBarItemDidMoveToSuperview, &WCDOriginalBarItemDidMove,
                                      @encode(void), 2, NULL);
    }
    WCDRightTopMenuBtnClass = NSClassFromString(@"NewMainFrameRightTopMenuBtn");
    if (WCDRightTopMenuBtnClass) {
        installed += WCDInstallMethod(WCDRightTopMenuBtnClass, @selector(layoutSubviews),
                                      (IMP)WCDHookRightTopMenuLayout, &WCDOriginalRightTopMenuLayout,
                                      @encode(void), 2, NULL);
        installed += WCDInstallMethod(WCDRightTopMenuBtnClass, @selector(didMoveToSuperview),
                                      (IMP)WCDHookRightTopMenuDidMove, &WCDOriginalRightTopMenuDidMove,
                                      @encode(void), 2, NULL);
    }
    WCDInputToolViewBarClass = NSClassFromString(@"InputToolViewBar");
    if (WCDInputToolViewBarClass) {
        installed += WCDInstallMethod(WCDInputToolViewBarClass, @selector(layoutSubviews),
                                      (IMP)WCDHookInputToolBarLayoutSubviews, &WCDOriginalInputToolBarLayout,
                                      @encode(void), 2, NULL);
        installed += WCDInstallMethod(WCDInputToolViewBarClass, @selector(addSubview:),
                                      (IMP)WCDHookInputToolBarAddSubview, &WCDOriginalInputToolBarAddSubview,
                                      @encode(void), 3, @encode(id));
        installed += WCDInstallMethod(UIButton.class, @selector(setFrame:),
                                      (IMP)WCDHookUIButtonSetFrame, &WCDOriginalUIButtonSetFrame,
                                      @encode(void), 3, @encode(CGRect));
    }
    WCDInputToolViewClass = NSClassFromString(@"MMInputToolView");
    if (WCDInputToolViewClass) {
        installed += WCDInstallMethod(WCDInputToolViewClass, @selector(layoutSubviews),
                                      (IMP)WCDHookChatInputLayoutSubviews, &WCDOriginalChatInputLayout,
                                      @encode(void), 2, NULL);
        installed += WCDInstallMethod(WCDInputToolViewClass, sel_registerName("growTextView:layoutDictationIconView:"),
                                      (IMP)WCDHookLayoutDictationIcon, &WCDOriginalLayoutDictationIcon,
                                      @encode(void), 4, NULL);
    }
    WCDDictationIconClass = NSClassFromString(@"MMGrowDictationIconView");
    if (WCDDictationIconClass) {
        installed += WCDInstallMethod(WCDDictationIconClass, @selector(setFrame:),
                                      (IMP)WCDHookDictationSetFrame, &WCDOriginalDictationSetFrame,
                                      @encode(void), 3, @encode(CGRect));
    }
    WCDSearchBarClass = NSClassFromString(@"WCSearchBar");
    if (WCDSearchBarClass) {
        installed += WCDInstallMethod(WCDSearchBarClass, @selector(layoutSubviews),
                                      (IMP)WCDHookSearchBarLayoutSubviews, &WCDOriginalSearchBarLayout,
                                      @encode(void), 2, NULL);
    }
    Class addFriendVC = NSClassFromString(@"AddFriendEntryViewController");
    if (addFriendVC) {
        installed += WCDInstallMethod(addFriendVC, sel_registerName("layoutDuoAdaptation"),
                                      (IMP)WCDHookAddFriendUpdateSearchBar, &WCDOriginalAddFriendUpdateSearchBar,
                                      @encode(void), 2, NULL);
    }
    if (addFriendVC) {
        installed += WCDInstallMethod(addFriendVC, sel_registerName("shouldSyncBackgroundColorToExtendedContentView"),
                                      (IMP)WCDHookReturnYES, &WCDOriginalAddFriendSyncBackground,
                                      @encode(BOOL), 2, NULL);
    }
    struct { NSString *name; IMP replacement; IMP *original; } layoutHooks[] = {
        {@"WCWebSearchBar", (IMP)WCDHookWebSearchBarLayout, &WCDOriginalWebSearchBarLayout},
        {@"MMUISearchBar", (IMP)WCDHookLegacySearchBarLayout, &WCDOriginalLegacySearchBarLayout},
        {@"ContactsImportTableViewCell", (IMP)WCDHookContactsImportCellLayout, &WCDOriginalContactsImportCellLayout},
    };
    for (NSUInteger index = 0; index < sizeof(layoutHooks) / sizeof(layoutHooks[0]); index++) {
        installed += WCDInstallMethod(NSClassFromString(layoutHooks[index].name), @selector(layoutSubviews),
                                      layoutHooks[index].replacement, layoutHooks[index].original,
                                      @encode(void), 2, NULL);
    }
    installed += WCDInstallMethod(NSClassFromString(@"WCWebSearchBar"),
                                  sel_registerName("duoCardCapsuleStyleEnabled"),
                                  (IMP)WCDHookWebSearchCapsuleEnabled, &WCDOriginalWebSearchCapsuleEnabled,
                                  @encode(BOOL), 2, NULL);
    installed += WCDInstallMethod(WCDSearchBarClass, sel_registerName("setLeftBarButtonItem:"),
                                  (IMP)WCDHookSearchLeftItem, &WCDOriginalSearchLeftItem,
                                  @encode(void), 3, @encode(id));
    installed += WCDInstallMethod(NSClassFromString(@"WCSearchViewController"), @selector(viewDidLayoutSubviews),
                                  (IMP)WCDHookSearchScreenLayout, &WCDOriginalSearchScreenLayout,
                                  @encode(void), 2, NULL);
    installed += WCDInstallMethod(UITableView.class, @selector(layoutSubviews),
                                  (IMP)WCDHookTableLayoutSubviews, &WCDOriginalTableLayout,
                                  @encode(void), 2, NULL);
    installed += WCDInstallMethod(UICollectionView.class, @selector(layoutSubviews),
                                  (IMP)WCDHookCollectionLayoutSubviews, &WCDOriginalCollectionLayout,
                                  @encode(void), 2, NULL);
    installed += WCDInstallMethod(NSClassFromString(@"VerticalWebSearch"), sel_registerName("associateSearchBarWith:"),
                                  (IMP)WCDHookBrandSearchHeader, &WCDOriginalBrandSearchHeader,
                                  @encode(id), 3, @encode(id));
    installed += WCDInstallMethod(WCDSearchBarClass, sel_registerName("searchBoxGlassProgressValue"),
                                  (IMP)WCDHookSearchBackdropProgress, &WCDOriginalSearchBackdropProgress,
                                  @encode(CGFloat), 2, NULL);
    installed += WCDInstallMethod(addFriendVC, sel_registerName("redesignListBackgroundColor"),
                                  (IMP)WCDHookAddFriendListColor, &WCDOriginalAddFriendListColor,
                                  @encode(id), 2, NULL);
    installed += WCDInstallMethod(addFriendVC, sel_registerName("navigationBarBackgroundColor"),
                                  (IMP)WCDHookAddFriendNavigationColor, &WCDOriginalAddFriendNavigationColor,
                                  @encode(id), 2, NULL);
    installed += WCDInstallMethod(UIView.class, @selector(forwardingTargetForSelector:),
                                  (IMP)WCDHookUIViewForwardingTarget, &WCDOriginalUIViewForwardingTarget,
                                  @encode(id), 3, @encode(SEL));

    if (!WCDIsBelowIOS26()) {
        installed += WCDInstallMethod(NSClassFromString(@"WCGlassEffectView"), @selector(layoutSubviews),
                                      (IMP)WCDHookNativeGlassLayout, &WCDOriginalNativeGlassLayout,
                                      @encode(void), 2, NULL);
        return installed;
    }

    Class sidebarHelper = object_getClass(NSClassFromString(@"ChatBotTransitionAnimatorHelper"));
    SEL snapshot = sel_registerName("buildFakeSnapshotImageWithContent:navBarSnapshot:navBarFrame:tabBarSnapshot:pageWidth:pageHeight:");
    Method snapshotMethod = class_getInstanceMethod(sidebarHelper, snapshot);
    if (WCDMethodMatches(snapshotMethod, @encode(id), 8, NULL)) {
        const char *types[] = {@encode(id), @encode(id), @encode(CGRect), @encode(id), @encode(CGFloat), @encode(CGFloat)};
        BOOL matches = YES;
        for (unsigned index = 0; index < sizeof(types) / sizeof(types[0]); index++) {
            char actual[128];
            method_getArgumentType(snapshotMethod, index + 2, actual, sizeof(actual));
            if (strcmp(actual, types[index])) matches = NO;
        }
        if (matches) {
            installed += WCDInstallMethod(sidebarHelper, snapshot, (IMP)WCDHookSidebarSnapshot,
                                          &WCDOriginalSidebarSnapshot, @encode(id), 8, NULL);
        }
    }
    if (WCDOriginalSidebarSnapshot) {
        installed += WCDInstallMethod(NSClassFromString(@"ChatBotPushAnimator"), @selector(animateTransition:),
                                      (IMP)WCDHookSidebarPush, &WCDOriginalSidebarPush,
                                      @encode(void), 3, @encode(id));
    }

    Class miniTaskUtil = object_getClass(NSClassFromString(@"MiniTaskUIUtil"));
    SEL combine = sel_registerName("combineViewSnapshotImage:withTabBarSnapshot:withAutoGenFakeNavBar:canvasSize:");
    Method combineMethod = class_getInstanceMethod(miniTaskUtil, combine);
    if (WCDMethodMatches(combineMethod, @encode(id), 6, NULL)) {
        const char *types[] = {@encode(id), @encode(id), @encode(BOOL), @encode(CGSize)};
        BOOL matches = YES;
        for (unsigned index = 0; index < sizeof(types) / sizeof(types[0]); index++) {
            char actual[128];
            method_getArgumentType(combineMethod, index + 2, actual, sizeof(actual));
            if (strcmp(actual, types[index])) matches = NO;
        }
        if (matches) {
            installed += WCDInstallMethod(miniTaskUtil, combine, (IMP)WCDHookMiniTaskSnapshot,
                                          &WCDOriginalMiniTaskSnapshot, @encode(id), 6, NULL);
        }
    }
    if (WCDOriginalMiniTaskSnapshot) {
        installed += WCDInstallMethod(NSClassFromString(@"MiniTaskListVCPushAnimiatedTransitioning"),
                                      @selector(animateTransition:), (IMP)WCDHookMiniTaskPush,
                                      &WCDOriginalMiniTaskPush, @encode(void), 3, @encode(id));
    }

    // iOS < 26 fallback glass surfaces
    WCDFallbackContainerClass = NSClassFromString(@"WCGlassEffectFallbackContainerView");
    if (WCDFallbackContainerClass) {
        WCDContentViewsSelector = sel_registerName("contentViews");
        installed += WCDInstallMethod(WCDFallbackContainerClass, @selector(layoutSubviews),
                                      (IMP)WCDHookFallbackLayoutSubviews, &WCDOriginalFallbackLayout,
                                      @encode(void), 2, NULL);
    }

    SEL factorySel = sel_registerName("glassEffectViewWithContentView:style:cornerRadius:tintColor:interactive:");
    installed += WCDInstallMethod(object_getClass(UIView.class), factorySel,
                                  (IMP)WCDHookGlassEffectFactory, &WCDOriginalGlassFactory,
                                  @encode(id), 7, NULL);

    WCDTabBarClass = NSClassFromString(@"MMTabBar");
    if (WCDTabBarClass) {
        installed += WCDInstallMethod(WCDTabBarClass, @selector(layoutSubviews),
                                      (IMP)WCDHookTabBarLayoutSubviews, &WCDOriginalTabBarLayout,
                                      @encode(void), 2, NULL);
        installed += WCDInstallMethod(WCDTabBarClass, @selector(setSelectedItem:),
                                      (IMP)WCDHookTabBarSetSelectedItem, &WCDOriginalTabBarSetSelectedItem,
                                      @encode(void), 3, @encode(id));
    }

    WCDBizGlassViewClass = NSClassFromString(@"BizLiquidGlassBGView");
    if (WCDBizGlassViewClass) {
        WCDBizGlassEffectViewSelector = sel_registerName("effectView");
        installed += WCDInstallMethod(WCDBizGlassViewClass, @selector(init),
                                      (IMP)WCDHookBizGlassInit, &WCDOriginalBizGlassInit,
                                      @encode(id), 2, NULL);
        installed += WCDInstallMethod(WCDBizGlassViewClass, @selector(layoutSubviews),
                                      (IMP)WCDHookBizGlassLayout, &WCDOriginalBizGlassLayout,
                                      @encode(void), 2, NULL);
        installed += WCDInstallMethod(WCDBizGlassViewClass, @selector(setFrame:),
                                      (IMP)WCDHookBizGlassSetFrame, &WCDOriginalBizGlassSetFrame,
                                      @encode(void), 3, @encode(CGRect));
    }

    // 1.3.14：长按弹出菜单玻璃依赖窗口新增子视图与触摸事件主动扫描
    Class windowClass = NSClassFromString(@"UIWindow");
    if (windowClass) {
        installed += WCDInstallMethod(windowClass, @selector(didAddSubview:),
                                      (IMP)WCDHookWindowDidAddSubview,
                                      (IMP *)&WCDOriginalWindowDidAddSubview,
                                      @encode(void), 3, @encode(id));
    }
    Class appClass = NSClassFromString(@"UIApplication");
    if (appClass) {
        installed += WCDInstallMethod(appClass, @selector(sendEvent:),
                                      (IMP)WCDHookApplicationSendEvent,
                                      (IMP *)&WCDOriginalApplicationSendEvent,
                                      @encode(void), 3, @encode(id));
    }

    return installed;
}

static unsigned WCDInstallLayoutHooks(void) {
    if (!WCDIsBelowIOS26()) return 0;
    unsigned installed = 0;
    WCDUiUtil = NSClassFromString(@"UiUtil");
    if (WCDUiUtil) {
        WCDHasMainWindow = WCDMethodMatches(class_getClassMethod(WCDUiUtil, sel_registerName("mainWindow")),
                                            @encode(id), 2, NULL);
        installed += WCDInstallMethod(object_getClass(WCDUiUtil), sel_registerName("statusBarHeight:"),
                                      (IMP)WCDStatusHeight, &WCDOriginalStatus,
                                      @encode(CGFloat), 3, @encode(NSInteger));
    }
    Class base = NSClassFromString(@"MMUIViewController");
    if (base) {
        struct { const char *name; IMP replacement; IMP *original; } hooks[] = {
            {"getContentViewY", (IMP)WCDContentHeight, &WCDOriginalContent},
            {"getSafeTopInset", (IMP)WCDSafeTopHeight, &WCDOriginalSafeTop},
            {"getContentViewYforTranslucentNaviBar", (IMP)WCDTranslucentHeight, &WCDOriginalTranslucent},
            {"statusBarHeight", (IMP)WCDPageStatusHeight, &WCDOriginalPageStatus},
        };
        for (unsigned i = 0; i < sizeof(hooks) / sizeof(hooks[0]); i++) {
            installed += WCDInstallMethod(base, sel_registerName(hooks[i].name), hooks[i].replacement,
                                          hooks[i].original, @encode(CGFloat), 2, NULL);
        }
    }
    return installed;
}

static void WCDInstallAllHooks(void) {
    unsigned visualCount = WCDInstallVisualSwitchHooks();
    unsigned softEdgeCount = WCDInstallSoftEdgeHooks();
    unsigned glassCount = WCDInstallLowIOSGlassHooks();
    unsigned layoutCount = WCDInstallLayoutHooks();
    if (visualCount || softEdgeCount || glassCount || layoutCount) {
        NSLog(@"[WCDuoStyle] installed hooks: visual=%u softEdge=%u lowIOSGlass=%u layout=%u",
              visualCount, softEdgeCount, glassCount, layoutCount);
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                WCDCleanExistingViews(window);
                WCDInvalidateLayout(window.rootViewController);
            }
        }
    }
}

__attribute__((constructor)) static void WCDStart(void) {
    if (strcmp(getprogname(), "WeChat")) return;
    @autoreleasepool {
        WCDInstallVisualSwitchHooks();
        WCDInstallSoftEdgeHooks();
        WCDInstallLowIOSGlassHooks();
        WCDInstallLayoutHooks();

        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        for (NSNotificationName name in @[UIApplicationDidFinishLaunchingNotification,
                                          UIApplicationDidBecomeActiveNotification]) {
            [center addObserverForName:name object:nil queue:NSOperationQueue.mainQueue
                            usingBlock:^(__unused NSNotification *notification) { WCDInstallAllHooks(); }];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (UIApplication.sharedApplication.applicationState != UIApplicationStateInactive) {
                WCDInstallAllHooks();
            }
        });
    }
}
