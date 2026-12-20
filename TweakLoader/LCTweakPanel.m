// 插件管理面板实现。
#import "LCTweakPanel.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import "../LiveContainer/utils.h"
#import "Localization.h"
#include <execinfo.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <signal.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>


// ---------- 面板文案取词（兜底） ----------
// 正常经主 App 语言文件取词，语言跟随主 App。取词失败（结果仍是 key 或为空）时
// 回退到内置中英文原文，任何情况下不把 key 显示给用户。
// LiveProcess 扩展进程里 lcMainBundle 指向 .appex，向上两级才是主 App 包。
static NSBundle *LCPanelMainAppBundle(void) {
    NSBundle *bundle = NSUserDefaults.lcMainBundle;
    NSString *path = bundle.bundlePath;
    if ([path.pathExtension isEqualToString:@"appex"]) {
        NSBundle *appBundle = [NSBundle bundleWithPath:
            path.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent];
        if (appBundle) return appBundle;
    }
    return bundle;
}

static NSString *LCTweakPanelLocalized(NSString *key) {
    NSString *result = key.loc;
    if (result.length > 0 && ![result isEqualToString:key]) return result;
    static NSDictionary<NSString *, NSArray<NSString *> *> *fallback;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        fallback = @{
            @"lc.tweakPanel.title": @[@"插件管理", @"Manage Tweaks"],
            @"lc.tweakPanel.enableAll": @[@"全部启用", @"Enable All"],
            @"lc.tweakPanel.disableAll": @[@"全部禁用", @"Disable All"],
            @"lc.tweakPanel.noTweaks": @[@"无插件", @"No Tweaks"],
            @"lc.tweakPanel.global": @[@"全局", @"Global"],
            @"lc.tweakPanel.appSpecific": @[@"专属", @"This App"],
            @"lc.tweakPanel.crashRecords": @[@"崩溃记录", @"Crash Records"],
            @"lc.tweakPanel.disableSuspectAfterCrash": @[@"崩溃后禁用可疑插件", @"Disable Suspect Tweak After Crash"],
            @"lc.tweakPanel.disableAllAfterCrash": @[@"崩溃后禁用全部插件", @"Disable All Tweaks After Crash"],
            @"lc.tweakPanel.noRecords": @[@"无记录", @"No Records"],
            @"lc.tweakPanel.details": @[@"详情", @"Details"],
            @"lc.tweakPanel.autoDisabled %@": @[@"已自动禁用 %@", @"Automatically disabled %@"],
            @"lc.tweakPanel.autoDisabledAll": @[@"已自动禁用全部插件", @"Automatically disabled all tweaks"],
            @"lc.tweakPanel.detailTime %@": @[@"时间：%@", @"Time: %@"],
            @"lc.tweakPanel.detailReason %@": @[@"原因：%@", @"Reason: %@"],
            @"lc.tweakPanel.detailSuspect %@": @[@"可疑插件：%@", @"Suspect tweak: %@"],
            @"lc.tweakPanel.detailAction %@": @[@"动作：%@", @"Action: %@"],
            @"lc.tweakPanel.detailStreak %@ %@": @[@"连续崩溃：总计 %@ 次，可疑插件 %@ 次", @"Consecutive crashes: %@ total, %@ from suspect tweak"],
            @"lc.tweakPanel.detailFrames": @[@"栈帧：", @"Stack Frames:"],
            @"lc.common.none": @[@"无", @"None"],
            @"lc.tweakPanel.back": @[@"返回", @"Back"],
            @"lc.tweakPanel.exportCrashLog": @[@"导出崩溃日志", @"Export Crash Log"],
            @"lc.tweakPanel.exportApp %@": @[@"App：%@", @"App: %@"],
            @"lc.tweakPanel.exportBundleID %@": @[@"Bundle ID：%@", @"Bundle ID: %@"],
            @"lc.tweakPanel.exportLCVersion %@": @[@"LiveContainer 版本：%@", @"LiveContainer Version: %@"],
            @"lc.tweakPanel.exportTime %@": @[@"导出时间：%@", @"Exported: %@"],
            @"lc.tweakPanel.exportTweaks": @[@"当前插件：", @"Current Tweaks:"],
            @"lc.tweakPanel.enabled": @[@"已启用", @"Enabled"],
            @"lc.tweakPanel.disabled": @[@"已禁用", @"Disabled"],
        };
    });
    NSArray<NSString *> *pair = fallback[key];
    if (!pair) return key;
    NSString *preferred = LCPanelMainAppBundle().preferredLocalizations.firstObject
        ?: NSLocale.preferredLanguages.firstObject;
    BOOL chinese = [preferred hasPrefix:@"zh"];
    return pair[chinese ? 0 : 1];
}

static NSString *LCDateString(NSTimeInterval time);

// ---------- 插件条目 ----------
@interface LCTweakEntry : NSObject
@property (nonatomic, copy) NSString *key;       // global/文件名 或 app/相对路径，唯一
@property (nonatomic, copy) NSString *name;      // 显示名（去扩展名）
@property (nonatomic, copy) NSString *baseName;  // 文件名（去 .disabled）
@property (nonatomic, strong) NSURL *url;
@property (nonatomic, assign) BOOL isGlobal;
@property (nonatomic, assign) BOOL fileDisabled; // 文件名带 .disabled，面板不可开启
@end
@implementation LCTweakEntry
@end

@interface LCTweakPanelViewController : UIViewController <UITableViewDataSource, UITableViewDelegate>
@end
// 大半屏 sheet 容器：背景轻微变暗保留客体可见，sheet 高约屏幕 90%、
// 顶部两角大圆角、底部贴底。内容仍是原面板（标题+向下箭头、列表撑满、
// 横排全部启停、崩溃自愈），只借形态比例，不加说明文字。
@interface LCTweakPanelSheetViewController : UIViewController
@property (nonatomic, strong, readonly) UIView *dimView;
@property (nonatomic, strong, readonly) UIView *sheetView;
- (instancetype)initWithContentViewController:(UIViewController *)content;
@end
@interface LCrashRecordsViewController : UITableViewController
@end
@interface LCrashDetailViewController : UIViewController
@property (nonatomic, strong) NSDictionary *record;
@end

@interface LCTweakPanel () <UIGestureRecognizerDelegate>
+ (instancetype)sharedPanel;
+ (void)loadConfig;
+ (void)saveConfig;
+ (BOOL)isTweakBaseName:(NSString *)baseName;
+ (LCTweakEntry *)entryWithURL:(NSURL *)url key:(NSString *)key isGlobal:(BOOL)isGlobal;
+ (void)scanAppFolder:(NSURL *)folderURL relativePrefix:(NSString *)prefix
              entries:(NSMutableArray<LCTweakEntry *> *)entries;
+ (void)scanEntriesWithGlobalFolder:(NSString *)globalFolder
                  tweakFolderName:(NSString *)tweakFolderName;
+ (void)rebuildDisplayEntries;
+ (void)processPendingCrash;
+ (void)installCrashHandlers;
+ (void)scheduleGestureMount;
+ (UIWindow *)guestWindow;
+ (void)tryAttachGestureWithAttempt:(NSInteger)attempt;
+ (void)attachGestureToWindow:(UIWindow *)window;
+ (void)presentPanel;
+ (NSArray<LCTweakEntry *> *)displayEntries;
+ (BOOL)entryEnabled:(LCTweakEntry *)entry;
+ (void)setEntry:(LCTweakEntry *)entry enabled:(BOOL)enabled;
+ (void)enableAllEntries;
+ (void)disableAllEntries;
+ (void)moveDisplayEntryFrom:(NSInteger)from to:(NSInteger)to;
+ (BOOL)crashDisableSuspect;
+ (void)setCrashDisableSuspect:(BOOL)value;
+ (BOOL)crashDisableAll;
+ (void)setCrashDisableAll:(BOOL)value;
+ (NSArray<NSDictionary *> *)crashRecords;
+ (NSString *)crashLogExportText;
+ (NSString *)crashLogExportFileName;
+ (void)closePanel;
- (void)handlePanelGesture:(UILongPressGestureRecognizer *)gesture;
- (void)windowDidBecomeKey:(NSNotification *)note;
- (void)sceneDidActivate:(NSNotification *)note;
@end

// ---------- 崩溃记录的 C 层 ----------
// 信号 handler 里只能做 async-signal-safe 的事：读预先建好的镜像表、
// 用 write() 写预开的 pending 文件。不调用 malloc/ObjC/dladdr。
#define LC_MAX_IMAGES 512
typedef struct {
    uintptr_t start;
    uintptr_t end;
    char name[64];        // 镜像文件名
    char suspectKey[192]; // 命中的插件 key，空表示非插件
    char suspectName[64]; // 命中的插件显示名
} LCImageInfo;

// 双缓冲：刷新时写另一块再切换，handler 读到的始终是完整表。
static LCImageInfo gImages[2][LC_MAX_IMAGES];
static volatile int gImageCounts[2] = {0, 0};
static volatile int gActiveImages = 0;
static int gPendingFD = -1;
static volatile sig_atomic_t gCrashWritten = 0;
static NSUncaughtExceptionHandler *gPreviousExceptionHandler = NULL;

static void LCAppendStr(char *buf, size_t cap, size_t *len, const char *s) {
    if (!s) return;
    while (*s && *len + 1 < cap) buf[(*len)++] = *s++;
    buf[*len] = '\0';
}

static void LCAppendUInt(char *buf, size_t cap, size_t *len, uint64_t v) {
    char tmp[24];
    int i = 0;
    if (v == 0) tmp[i++] = '0';
    while (v > 0 && i < (int)sizeof(tmp)) {
        tmp[i++] = (char)('0' + (v % 10));
        v /= 10;
    }
    while (i > 0) {
        char c[2] = {tmp[--i], '\0'};
        LCAppendStr(buf, cap, len, c);
    }
}

static void LCAppendHex(char *buf, size_t cap, size_t *len, uintptr_t v) {
    LCAppendStr(buf, cap, len, "0x");
    char tmp[20];
    int i = 0;
    if (v == 0) tmp[i++] = '0';
    while (v > 0 && i < (int)sizeof(tmp)) {
        int d = (int)(v & 0xF);
        tmp[i++] = (char)(d < 10 ? '0' + d : 'a' + d - 10);
        v >>= 4;
    }
    while (i > 0) {
        char c[2] = {tmp[--i], '\0'};
        LCAppendStr(buf, cap, len, c);
    }
}

static const char *LCSignalName(int sig) {
    switch (sig) {
        case SIGSEGV: return "SIGSEGV";
        case SIGABRT: return "SIGABRT";
        case SIGBUS:  return "SIGBUS";
        case SIGILL:  return "SIGILL";
        case SIGFPE:  return "SIGFPE";
        case SIGTRAP: return "SIGTRAP";
        default:      return "SIG?";
    }
}

// 在当前镜像表里找包含 addr 的镜像，返回下标或 -1。handler 与异常处理共用。
static int LCFindImage(int active, uintptr_t addr) {
    int count = gImageCounts[active];
    for (int i = 0; i < count; i++) {
        if (addr >= gImages[active][i].start && addr < gImages[active][i].end) return i;
    }
    return -1;
}

static void LCrashSignalHandler(int sig) {
    if (!gCrashWritten && gPendingFD >= 0) {
        gCrashWritten = 1;
        void *frames[32];
        int frameCount = backtrace(frames, 32);
        int active = gActiveImages;

        // 第一个命中插件的帧即为可疑插件（跳过 handler 自身帧）。
        const char *suspectKey = "";
        const char *suspectName = "";
        for (int i = 1; i < frameCount; i++) {
            int idx = LCFindImage(active, (uintptr_t)frames[i]);
            if (idx >= 0 && gImages[active][idx].suspectKey[0]) {
                suspectKey = gImages[active][idx].suspectKey;
                suspectName = gImages[active][idx].suspectName;
                break;
            }
        }

        char buf[8192];
        size_t len = 0;
        buf[0] = '\0';
        LCAppendStr(buf, sizeof(buf), &len, "time=");
        LCAppendUInt(buf, sizeof(buf), &len, (uint64_t)time(NULL));
        LCAppendStr(buf, sizeof(buf), &len, "\nkind=signal\nreason=");
        LCAppendStr(buf, sizeof(buf), &len, LCSignalName(sig));
        LCAppendStr(buf, sizeof(buf), &len, "\nsuspectKey=");
        LCAppendStr(buf, sizeof(buf), &len, suspectKey);
        LCAppendStr(buf, sizeof(buf), &len, "\nsuspectName=");
        LCAppendStr(buf, sizeof(buf), &len, suspectName);
        LCAppendStr(buf, sizeof(buf), &len, "\n");
        int shown = 0;
        for (int i = 1; i < frameCount && shown < 10; i++, shown++) {
            uintptr_t addr = (uintptr_t)frames[i];
            int idx = LCFindImage(active, addr);
            LCAppendStr(buf, sizeof(buf), &len, "frame=");
            if (idx >= 0) {
                LCAppendStr(buf, sizeof(buf), &len, gImages[active][idx].name);
                LCAppendStr(buf, sizeof(buf), &len, "+");
                LCAppendHex(buf, sizeof(buf), &len, addr - gImages[active][idx].start);
            } else {
                LCAppendHex(buf, sizeof(buf), &len, addr);
            }
            LCAppendStr(buf, sizeof(buf), &len, "\n");
        }
        lseek(gPendingFD, 0, SEEK_SET);
        ssize_t written = write(gPendingFD, buf, len);
        (void)written;
        fsync(gPendingFD);
    }
    signal(sig, SIG_DFL);
    raise(sig);
    _exit(128 + sig);
}

// 异常原因/栈帧进 pending 前压成单行并限长。
static NSString *LCSanitizedLine(NSString *s, NSUInteger maxLen) {
    if (!s) return @"";
    NSString *one = [s stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
    one = [one stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
    if (one.length > maxLen) one = [one substringToIndex:maxLen];
    return one;
}

static void LCrashExceptionHandler(NSException *exception) {
    if (!gCrashWritten && gPendingFD >= 0) {
        gCrashWritten = 1;
        int active = gActiveImages;
        NSString *suspectKey = @"";
        NSString *suspectName = @"";
        for (NSNumber *addrNum in exception.callStackReturnAddresses) {
            int idx = LCFindImage(active, (uintptr_t)addrNum.unsignedLongLongValue);
            if (idx >= 0 && gImages[active][idx].suspectKey[0]) {
                suspectKey = @(gImages[active][idx].suspectKey);
                suspectName = @(gImages[active][idx].suspectName);
                break;
            }
        }
        NSMutableString *text = [NSMutableString string];
        [text appendFormat:@"time=%lld\nkind=exception\n", (long long)time(NULL)];
        NSString *reason = [NSString stringWithFormat:@"%@: %@",
                            exception.name ?: @"", exception.reason ?: @""];
        [text appendFormat:@"reason=%@\n", LCSanitizedLine(reason, 300)];
        [text appendFormat:@"suspectKey=%@\n", LCSanitizedLine(suspectKey, 190)];
        [text appendFormat:@"suspectName=%@\n", LCSanitizedLine(suspectName, 60)];
        NSArray<NSString *> *symbols = exception.callStackSymbols;
        NSUInteger shown = MIN(symbols.count, (NSUInteger)10);
        for (NSUInteger i = 0; i < shown; i++) {
            [text appendFormat:@"frame=%@\n", LCSanitizedLine(symbols[i], 200)];
        }
        NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
        lseek(gPendingFD, 0, SEEK_SET);
        ssize_t written = write(gPendingFD, data.bytes, data.length);
        (void)written;
        fsync(gPendingFD);
    }
    // 交还客体原有 handler；返回后运行时 abort，信号 handler 因
    // gCrashWritten 已置位不会覆盖这份记录。
    if (gPreviousExceptionHandler) gPreviousExceptionHandler(exception);
}

// ---------- 面板状态 ----------
static BOOL gPrepared = NO;
static NSString *gConfigPath = nil;
static NSString *gPendingPath = nil;
static NSMutableArray<LCTweakEntry *> *gEntries = nil;        // 扫描顺序（同原遍历）
static NSMutableArray<LCTweakEntry *> *gDisplayEntries = nil; // 面板/混排顺序
static NSDictionary<NSString *, NSString *> *gKeyByPath = nil;
static NSMutableSet<NSString *> *gDisabledKeys = nil;
static NSArray<NSString *> *gOrder = nil; // nil 表示从未排序，走原遍历
static BOOL gCrashDisableSuspect = YES;
static BOOL gCrashDisableAll = YES;
static NSMutableArray<NSDictionary *> *gCrashRecords = nil; // 时间正序，上限 50
static NSTimeInterval gStreakLast = 0;
static NSInteger gStreakTotal = 0;
static NSInteger gStreakSuspectCount = 0;
static NSString *gStreakSuspectKey = nil;
static UIWindow *gPanelWindow = nil;
static BOOL gPanelAnimating = NO;
static __weak UIWindow *gGuestWindow = nil;
static const void *kLCGestureAttachedKey = &kLCGestureAttachedKey;

@implementation LCTweakPanel

+ (instancetype)sharedPanel {
    static LCTweakPanel *shared = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [LCTweakPanel new]; });
    return shared;
}

+ (void)prepareWithGlobalFolder:(NSString *)globalFolder
              tweakFolderName:(NSString *)tweakFolderName {
    if (gPrepared) return;
    gPrepared = YES;

    const char *homeC = getenv("HOME");
    NSString *home = homeC ? @(homeC) : NSHomeDirectory();
    NSString *library = [home stringByAppendingPathComponent:@"Library"];
    [NSFileManager.defaultManager createDirectoryAtPath:library
                            withIntermediateDirectories:YES attributes:nil error:nil];
    gConfigPath = [library stringByAppendingPathComponent:@"LCTweakPanel.plist"];
    gPendingPath = [library stringByAppendingPathComponent:@"LCTweakCrash.pending"];

    [self loadConfig];
    [self scanEntriesWithGlobalFolder:globalFolder tweakFolderName:tweakFolderName];
    [self rebuildDisplayEntries];
    // 先处置上次崩溃（可能自动禁用插件），再打开 pending 供本次写入。
    [self processPendingCrash];

    gPendingFD = open(gPendingPath.fileSystemRepresentation,
                      O_WRONLY | O_CREAT | O_TRUNC, 0644);
    [self installCrashHandlers];
    [self refreshCrashImageTable];
    // 无可显示插件时不挂三指长按手势：空面板没有任何可操作项，
    // 手势也不该拦截客体/主 App 自身的三指操作。历史崩溃记录不作例外——
    // 没有插件了，记录必由插件引起，再看无意义。
    if (gDisplayEntries.count > 0) {
        [self scheduleGestureMount];
    }
    // 启动稳定 60 秒后清连续崩溃计数。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(60 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (gStreakTotal > 0 || gStreakSuspectCount > 0) {
            gStreakLast = 0;
            gStreakTotal = 0;
            gStreakSuspectCount = 0;
            gStreakSuspectKey = nil;
            [self saveConfig];
        }
    });
}

// ---------- 配置 ----------
+ (void)loadConfig {
    gDisabledKeys = [NSMutableSet set];
    gOrder = nil;
    gCrashDisableSuspect = YES;
    gCrashDisableAll = YES;
    gCrashRecords = [NSMutableArray array];
    gStreakLast = 0;
    gStreakTotal = 0;
    gStreakSuspectCount = 0;
    gStreakSuspectKey = nil;

    NSDictionary *config = [NSDictionary dictionaryWithContentsOfFile:gConfigPath];
    if (![config isKindOfClass:NSDictionary.class]) return; // 缺失/损坏回退默认

    id disabled = config[@"disabledKeys"];
    if ([disabled isKindOfClass:NSArray.class]) {
        for (id item in (NSArray *)disabled) {
            if ([item isKindOfClass:NSString.class]) [gDisabledKeys addObject:item];
        }
    }
    id order = config[@"order"];
    if ([order isKindOfClass:NSArray.class]) {
        NSMutableArray<NSString *> *keys = [NSMutableArray array];
        for (id item in (NSArray *)order) {
            if ([item isKindOfClass:NSString.class]) [keys addObject:item];
        }
        if (keys.count > 0) gOrder = [keys copy];
    }
    id suspect = config[@"crashDisableSuspect"];
    if ([suspect isKindOfClass:NSNumber.class]) gCrashDisableSuspect = [suspect boolValue];
    id all = config[@"crashDisableAll"];
    if ([all isKindOfClass:NSNumber.class]) gCrashDisableAll = [all boolValue];
    id records = config[@"crashRecords"];
    if ([records isKindOfClass:NSArray.class]) {
        for (id item in (NSArray *)records) {
            if (![item isKindOfClass:NSDictionary.class]) continue;
            NSDictionary *record = (NSDictionary *)item;
            // 字段类型不对的记录直接丢弃，免得面板展示时崩。
            if (![record[@"time"] isKindOfClass:NSNumber.class]) continue;
            if (record[@"reason"] && ![record[@"reason"] isKindOfClass:NSString.class]) continue;
            if (record[@"suspectName"] && ![record[@"suspectName"] isKindOfClass:NSString.class]) continue;
            if (record[@"action"] && ![record[@"action"] isKindOfClass:NSString.class]) continue;
            id frames = record[@"frames"];
            if (frames && ![frames isKindOfClass:NSArray.class]) continue;
            BOOL framesOK = YES;
            for (id frame in (NSArray *)frames) {
                if (![frame isKindOfClass:NSString.class]) { framesOK = NO; break; }
            }
            if (framesOK) [gCrashRecords addObject:record];
        }
        while (gCrashRecords.count > 50) [gCrashRecords removeObjectAtIndex:0];
    }
    id streak = config[@"crashStreak"];
    if ([streak isKindOfClass:NSDictionary.class]) {
        NSDictionary *dict = (NSDictionary *)streak;
        if ([dict[@"last"] isKindOfClass:NSNumber.class]) gStreakLast = [dict[@"last"] doubleValue];
        if ([dict[@"total"] isKindOfClass:NSNumber.class]) gStreakTotal = [dict[@"total"] integerValue];
        if ([dict[@"suspectCount"] isKindOfClass:NSNumber.class]) gStreakSuspectCount = [dict[@"suspectCount"] integerValue];
        if ([dict[@"suspectKey"] isKindOfClass:NSString.class]) gStreakSuspectKey = dict[@"suspectKey"];
    }
}

+ (void)saveConfig {
    if (!gConfigPath) return;
    NSMutableDictionary *config = [NSMutableDictionary dictionary];
    config[@"disabledKeys"] = [gDisabledKeys.allObjects sortedArrayUsingSelector:@selector(compare:)];
    if (gOrder) config[@"order"] = gOrder;
    config[@"crashDisableSuspect"] = @(gCrashDisableSuspect);
    config[@"crashDisableAll"] = @(gCrashDisableAll);
    config[@"crashRecords"] = [gCrashRecords copy];
    NSMutableDictionary *streak = [NSMutableDictionary dictionary];
    streak[@"last"] = @(gStreakLast);
    streak[@"total"] = @(gStreakTotal);
    streak[@"suspectCount"] = @(gStreakSuspectCount);
    if (gStreakSuspectKey) streak[@"suspectKey"] = gStreakSuspectKey;
    config[@"crashStreak"] = streak;
    [config writeToFile:gConfigPath atomically:YES];
}

// ---------- 扫描 ----------
// 口径与原遍历一致：全局非递归（跳过 TweakLoader 自身），专属递归；
// .framework 目录算一个插件；.disabled 的收进来参与去重/加载决策，
// 但面板不展示（主 App 已关闭即不应用于当前客体，见 rebuildDisplayEntries）。
+ (BOOL)isTweakBaseName:(NSString *)baseName {
    return [baseName hasSuffix:@".dylib"] || [baseName hasSuffix:@".framework"];
}

+ (LCTweakEntry *)entryWithURL:(NSURL *)url key:(NSString *)key isGlobal:(BOOL)isGlobal {
    NSString *fileName = url.lastPathComponent;
    BOOL fileDisabled = [fileName hasSuffix:@".disabled"];
    NSString *baseName = fileDisabled
        ? [fileName substringToIndex:fileName.length - @".disabled".length]
        : fileName;
    if (![self isTweakBaseName:baseName]) return nil;
    LCTweakEntry *entry = [LCTweakEntry new];
    entry.key = key;
    entry.baseName = baseName;
    entry.name = baseName.stringByDeletingPathExtension;
    entry.url = url;
    entry.isGlobal = isGlobal;
    entry.fileDisabled = fileDisabled;
    return entry;
}

+ (void)scanAppFolder:(NSURL *)folderURL relativePrefix:(NSString *)prefix
              entries:(NSMutableArray<LCTweakEntry *> *)entries {
    NSArray<NSURL *> *items = [NSFileManager.defaultManager
        contentsOfDirectoryAtURL:folderURL
        includingPropertiesForKeys:@[NSURLIsDirectoryKey] options:0 error:nil];
    for (NSURL *fileURL in items) {
        NSString *name = fileURL.lastPathComponent;
        NSString *relative = prefix.length > 0
            ? [prefix stringByAppendingPathComponent:name] : name;
        if ([name hasSuffix:@".disabled"]) {
            // 与原遍历一致：.disabled 不深入；是插件才收进来参与去重。
            NSString *baseRelative = [relative substringToIndex:
                relative.length - @".disabled".length];
            LCTweakEntry *entry = [self entryWithURL:fileURL
                                                 key:[@"app/" stringByAppendingString:baseRelative]
                                            isGlobal:NO];
            if (entry) [entries addObject:entry];
            continue;
        }
        NSNumber *isDirectory = nil;
        [fileURL getResourceValue:&isDirectory forKey:NSURLIsDirectoryKey error:nil];
        if (isDirectory.boolValue && ![name hasSuffix:@".framework"]) {
            [self scanAppFolder:fileURL relativePrefix:relative entries:entries];
        } else {
            LCTweakEntry *entry = [self entryWithURL:fileURL
                                                 key:[@"app/" stringByAppendingString:relative]
                                            isGlobal:NO];
            if (entry) [entries addObject:entry];
        }
    }
}

+ (void)scanEntriesWithGlobalFolder:(NSString *)globalFolder
                  tweakFolderName:(NSString *)tweakFolderName {
    NSMutableArray<LCTweakEntry *> *entries = [NSMutableArray array];
    if (globalFolder.length > 0) {
        NSArray<NSURL *> *items = [NSFileManager.defaultManager
            contentsOfDirectoryAtURL:[NSURL fileURLWithPath:globalFolder]
            includingPropertiesForKeys:@[] options:0 error:nil];
        for (NSURL *fileURL in items) {
            NSString *name = fileURL.lastPathComponent;
            NSString *baseName = [name hasSuffix:@".disabled"]
                ? [name substringToIndex:name.length - @".disabled".length] : name;
            if ([baseName isEqualToString:@"TweakLoader.dylib"]) continue;
            LCTweakEntry *entry = [self entryWithURL:fileURL
                                                 key:[@"global/" stringByAppendingString:baseName]
                                            isGlobal:YES];
            if (entry) [entries addObject:entry];
        }
        if (tweakFolderName.length > 0) {
            NSString *appFolder = [globalFolder stringByAppendingPathComponent:tweakFolderName];
            [self scanAppFolder:[NSURL fileURLWithPath:appFolder]
                 relativePrefix:@"" entries:entries];
        }
    }
    // 去重：同一插件可能同时以 .dylib 和 .deb 解包产物、或全局+专属各一份存在。
    // 以解包后文件名（去 .disabled、忽略大小写）为准只保留一份：
    // 专属优先于全局，同级启用优先于 .disabled。面板只显示一项、只加载一份，
    // 落选副本由 shouldSkipTweakAtURL 在无排序遍历时跳过。
    NSMutableDictionary<NSString *, LCTweakEntry *> *winnerByBaseName = [NSMutableDictionary dictionary];
    for (LCTweakEntry *entry in entries) {
        NSString *dedupKey = entry.baseName.lowercaseString;
        LCTweakEntry *current = winnerByBaseName[dedupKey];
        if (!current) {
            winnerByBaseName[dedupKey] = entry;
            continue;
        }
        BOOL entryWins = NO;
        if (current.isGlobal && !entry.isGlobal) {
            entryWins = YES;
        } else if (current.isGlobal == entry.isGlobal &&
                   current.fileDisabled && !entry.fileDisabled) {
            entryWins = YES;
        }
        if (entryWins) {
            winnerByBaseName[dedupKey] = entry;
        }
        NSLog(@"[LCTweakPanel] duplicate tweak %@ (%@) vs %@ (%@), keeping %@",
              entry.baseName, entry.key, current.baseName, current.key,
              winnerByBaseName[dedupKey].key);
    }
    NSMutableArray<LCTweakEntry *> *deduped = [NSMutableArray array];
    for (LCTweakEntry *entry in entries) {
        if (winnerByBaseName[entry.baseName.lowercaseString] == entry) {
            [deduped addObject:entry];
        }
    }
    gEntries = deduped;
    NSMutableDictionary<NSString *, NSString *> *keyByPath = [NSMutableDictionary dictionary];
    for (LCTweakEntry *entry in deduped) keyByPath[entry.url.path] = entry.key;
    gKeyByPath = [keyByPath copy];
}

// 全部条目按 order 混排，未列入的按扫描顺序排最后；已删的自然不在扫描结果里。
// order 记录包含被面板排除的条目，主 App 重新打开后位置不乱。
+ (NSArray<LCTweakEntry *> *)orderedEntries {
    if (!gOrder) return gEntries;
    NSMutableDictionary<NSString *, LCTweakEntry *> *byKey = [NSMutableDictionary dictionary];
    for (LCTweakEntry *entry in gEntries) byKey[entry.key] = entry;
    NSMutableArray<LCTweakEntry *> *sorted = [NSMutableArray array];
    NSMutableSet<NSString *> *listed = [NSMutableSet set];
    for (NSString *key in gOrder) {
        LCTweakEntry *entry = byKey[key];
        if (entry && ![listed containsObject:key]) {
            [sorted addObject:entry];
            [listed addObject:key];
        }
    }
    for (LCTweakEntry *entry in gEntries) {
        if (![listed containsObject:entry.key]) [sorted addObject:entry];
    }
    return sorted;
}

// 面板只显示明确应用于当前客体的插件：当前客体专属 + 全局未被主 App 关闭的。
// 主 App 已关闭（.disabled 总开关）直接排除、不置灰；崩溃自愈自动禁用的是
// gDisabledKeys 而非 .disabled，仍保留显示供面板重新打开。
+ (void)rebuildDisplayEntries {
    NSMutableArray<LCTweakEntry *> *visible = [NSMutableArray array];
    for (LCTweakEntry *entry in [self orderedEntries]) {
        if (!entry.fileDisabled) [visible addObject:entry];
    }
    gDisplayEntries = visible;
}

// ---------- 加载决策 ----------
+ (NSArray<NSURL *> *)orderedTweakURLsIfConfigured {
    if (!gOrder) return nil;
    NSMutableArray<NSURL *> *urls = [NSMutableArray array];
    for (LCTweakEntry *entry in gDisplayEntries) {
        if (entry.fileDisabled) continue;
        if ([gDisabledKeys containsObject:entry.key]) continue;
        [urls addObject:entry.url];
    }
    return [urls copy];
}

+ (BOOL)shouldSkipTweakAtURL:(NSURL *)url {
    NSString *key = gKeyByPath[url.path];
    if (key != nil) {
        return [gDisabledKeys containsObject:key];
    }
    // 不在去重后名单里、但同名插件已有一份胜出：这是落选副本，跳过防重复加载。
    NSString *fileName = url.lastPathComponent;
    NSString *baseName = [fileName hasSuffix:@".disabled"]
        ? [fileName substringToIndex:fileName.length - @".disabled".length]
        : fileName;
    if (![self isTweakBaseName:baseName]) return NO;
    for (LCTweakEntry *entry in gEntries) {
        if ([entry.baseName.lowercaseString isEqualToString:baseName.lowercaseString]) {
            return YES;
        }
    }
    return NO;
}

// ---------- 面板数据 ----------
+ (NSArray<LCTweakEntry *> *)displayEntries { return gDisplayEntries; }

+ (BOOL)entryEnabled:(LCTweakEntry *)entry {
    return !entry.fileDisabled && ![gDisabledKeys containsObject:entry.key];
}

+ (void)setEntry:(LCTweakEntry *)entry enabled:(BOOL)enabled {
    if (enabled) [gDisabledKeys removeObject:entry.key];
    else [gDisabledKeys addObject:entry.key];
    [self saveConfig];
}

// 全部启停只作用于面板可见条目，不动被排除插件的禁用记录。
+ (void)enableAllEntries {
    for (LCTweakEntry *entry in gDisplayEntries) [gDisabledKeys removeObject:entry.key];
    [self saveConfig];
}

+ (void)disableAllEntries {
    for (LCTweakEntry *entry in gDisplayEntries) [gDisabledKeys addObject:entry.key];
    [self saveConfig];
}

+ (void)moveDisplayEntryFrom:(NSInteger)from to:(NSInteger)to {
    if (from == to) return;
    LCTweakEntry *entry = gDisplayEntries[(NSUInteger)from];
    LCTweakEntry *target = gDisplayEntries[(NSUInteger)to];
    // 在完整顺序（含被排除条目）里移动，order 记录不丢被排除插件的位置。
    NSMutableArray<LCTweakEntry *> *full = [[self orderedEntries] mutableCopy];
    [full removeObject:entry];
    NSUInteger targetIndex = [full indexOfObject:target];
    if (to > from) targetIndex += 1;
    [full insertObject:entry atIndex:targetIndex];
    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    for (LCTweakEntry *item in full) [keys addObject:item.key];
    gOrder = [keys copy];
    [self rebuildDisplayEntries];
    [self saveConfig];
}

+ (BOOL)crashDisableSuspect { return gCrashDisableSuspect; }
+ (void)setCrashDisableSuspect:(BOOL)value { gCrashDisableSuspect = value; [self saveConfig]; }
+ (BOOL)crashDisableAll { return gCrashDisableAll; }
+ (void)setCrashDisableAll:(BOOL)value { gCrashDisableAll = value; [self saveConfig]; }
+ (NSArray<NSDictionary *> *)crashRecords { return gCrashRecords; }

// ---------- 崩溃日志导出 ----------
// 纯文本：App 信息、LiveContainer 版本、导出时间、当前插件及开关状态、
// 全部崩溃记录（新到旧）。文案跟随主 App 语言，取词失败回退原文。
+ (NSString *)crashLogExportText {
    NSBundle *appBundle = NSBundle.mainBundle;
    NSDictionary *appInfo = appBundle.infoDictionary ?: @{};
    NSString *appName = appInfo[@"CFBundleDisplayName"] ?: appInfo[@"CFBundleName"]
        ?: appBundle.bundleIdentifier ?: @"App";
    NSDictionary *lcInfo = LCPanelMainAppBundle().infoDictionary ?: @{};
    NSString *lcVersion = lcInfo[@"CFBundleShortVersionString"] ?: @"";
    NSString *lcBuild = lcInfo[@"CFBundleVersion"] ?: @"";
    if (lcBuild.length > 0 && ![lcBuild isEqualToString:lcVersion]) {
        lcVersion = [NSString stringWithFormat:@"%@ (%@)", lcVersion, lcBuild];
    }
    NSMutableString *text = [NSMutableString string];
    [text appendFormat:@"%@\n", [NSString stringWithFormat:
        LCTweakPanelLocalized(@"lc.tweakPanel.exportApp %@"), appName]];
    [text appendFormat:@"%@\n", [NSString stringWithFormat:
        LCTweakPanelLocalized(@"lc.tweakPanel.exportBundleID %@"),
        appBundle.bundleIdentifier ?: @""]];
    [text appendFormat:@"%@\n", [NSString stringWithFormat:
        LCTweakPanelLocalized(@"lc.tweakPanel.exportLCVersion %@"), lcVersion]];
    [text appendFormat:@"%@\n\n", [NSString stringWithFormat:
        LCTweakPanelLocalized(@"lc.tweakPanel.exportTime %@"),
        LCDateString(NSDate.date.timeIntervalSince1970)]];
    [text appendFormat:@"%@\n", LCTweakPanelLocalized(@"lc.tweakPanel.exportTweaks")];
    if (gDisplayEntries.count == 0) {
        [text appendFormat:@"%@\n", LCTweakPanelLocalized(@"lc.tweakPanel.noTweaks")];
    }
    for (LCTweakEntry *entry in gDisplayEntries) {
        [text appendFormat:@"- %@ (%@, %@)\n", entry.name,
            LCTweakPanelLocalized(entry.isGlobal
                ? @"lc.tweakPanel.global" : @"lc.tweakPanel.appSpecific"),
            LCTweakPanelLocalized([self entryEnabled:entry]
                ? @"lc.tweakPanel.enabled" : @"lc.tweakPanel.disabled")];
    }
    [text appendFormat:@"\n%@ (%lu)\n",
        LCTweakPanelLocalized(@"lc.tweakPanel.crashRecords"),
        (unsigned long)gCrashRecords.count];
    for (NSInteger i = (NSInteger)gCrashRecords.count - 1; i >= 0; i--) {
        NSDictionary *record = gCrashRecords[(NSUInteger)i];
        NSString *suspect = record[@"suspectName"];
        NSString *action = record[@"action"];
        [text appendFormat:@"\n[%lu] %@\n",
            (unsigned long)(gCrashRecords.count - (NSUInteger)i),
            [NSString stringWithFormat:LCTweakPanelLocalized(@"lc.tweakPanel.detailTime %@"),
                LCDateString([record[@"time"] doubleValue])]];
        [text appendFormat:@"%@\n", [NSString stringWithFormat:
            LCTweakPanelLocalized(@"lc.tweakPanel.detailReason %@"),
            record[@"reason"] ?: @""]];
        [text appendFormat:@"%@\n", [NSString stringWithFormat:
            LCTweakPanelLocalized(@"lc.tweakPanel.detailSuspect %@"),
            suspect.length > 0 ? suspect : LCTweakPanelLocalized(@"lc.common.none")]];
        [text appendFormat:@"%@\n", [NSString stringWithFormat:
            LCTweakPanelLocalized(@"lc.tweakPanel.detailAction %@"),
            action.length > 0 ? action : LCTweakPanelLocalized(@"lc.common.none")]];
        [text appendFormat:@"%@\n", [NSString stringWithFormat:
            LCTweakPanelLocalized(@"lc.tweakPanel.detailStreak %@ %@"),
            record[@"streakTotal"] ?: @0, record[@"streakSuspectCount"] ?: @0]];
        NSArray<NSString *> *frames = record[@"frames"];
        if ([frames isKindOfClass:NSArray.class] && frames.count > 0) {
            [text appendFormat:@"%@\n", LCTweakPanelLocalized(@"lc.tweakPanel.detailFrames")];
            for (NSString *frame in frames) [text appendFormat:@"%@\n", frame];
        }
    }
    return text;
}

+ (NSString *)crashLogExportFileName {
    NSDictionary *appInfo = NSBundle.mainBundle.infoDictionary ?: @{};
    NSString *appName = appInfo[@"CFBundleDisplayName"] ?: appInfo[@"CFBundleName"]
        ?: NSBundle.mainBundle.bundleIdentifier ?: @"App";
    NSCharacterSet *bad = [NSCharacterSet characterSetWithCharactersInString:@"/\\:*?\"<>|"];
    appName = [[appName componentsSeparatedByCharactersInSet:bad]
        componentsJoinedByString:@"-"];
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.dateFormat = @"yyyyMMdd-HHmmss";
    return [NSString stringWithFormat:@"%@-crash-log-%@.txt", appName,
        [formatter stringFromDate:NSDate.date]];
}

// ---------- 崩溃处置 ----------
// 启动早期读 pending 并入记录：同插件 2 分钟内连续 ≥2 次禁用它，
// 2 分钟内总崩溃 ≥3 次禁用全部（各自受面板开关控制）。
+ (void)processPendingCrash {
    NSString *text = [NSString stringWithContentsOfFile:gPendingPath
                                               encoding:NSUTF8StringEncoding error:nil];
    if (text.length == 0) return;
    NSMutableDictionary<NSString *, NSString *> *fields = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *frames = [NSMutableArray array];
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        NSRange eq = [line rangeOfString:@"="];
        if (eq.location == NSNotFound) continue;
        NSString *key = [line substringToIndex:eq.location];
        NSString *value = [line substringFromIndex:eq.location + 1];
        if ([key isEqualToString:@"frame"]) [frames addObject:value];
        else fields[key] = value;
    }
    NSTimeInterval crashTime = fields[@"time"].doubleValue;
    if (crashTime <= 0 || fields[@"kind"].length == 0) return;
    NSString *suspectKey = fields[@"suspectKey"] ?: @"";
    NSString *suspectName = fields[@"suspectName"] ?: @"";

    if (gStreakLast <= 0 || crashTime < gStreakLast || crashTime - gStreakLast > 120) {
        gStreakTotal = 0;
        gStreakSuspectCount = 0;
        gStreakSuspectKey = nil;
    }
    gStreakTotal += 1;
    if (suspectKey.length > 0) {
        if ([suspectKey isEqualToString:gStreakSuspectKey]) {
            gStreakSuspectCount += 1;
        } else {
            gStreakSuspectKey = suspectKey;
            gStreakSuspectCount = 1;
        }
    }
    gStreakLast = crashTime;

    NSMutableArray<NSString *> *actions = [NSMutableArray array];
    if (suspectKey.length > 0 && gStreakSuspectCount >= 2 && gCrashDisableSuspect &&
        ![gDisabledKeys containsObject:suspectKey]) {
        [gDisabledKeys addObject:suspectKey];
        [actions addObject:[NSString stringWithFormat:LCTweakPanelLocalized(@"lc.tweakPanel.autoDisabled %@"),
                            suspectName.length > 0 ? suspectName : suspectKey]];
    }
    if (gStreakTotal >= 3 && gCrashDisableAll) {
        BOOL added = NO;
        for (LCTweakEntry *entry in gEntries) {
            if (![gDisabledKeys containsObject:entry.key]) {
                [gDisabledKeys addObject:entry.key];
                added = YES;
            }
        }
        if (added) [actions addObject:LCTweakPanelLocalized(@"lc.tweakPanel.autoDisabledAll")];
    }

    NSDictionary *record = @{
        @"time": @(crashTime),
        @"reason": fields[@"reason"] ?: @"",
        @"suspectKey": suspectKey,
        @"suspectName": suspectName,
        @"action": [actions componentsJoinedByString:@"；"],
        @"streakTotal": @(gStreakTotal),
        @"streakSuspectCount": @(gStreakSuspectCount),
        @"frames": [frames copy],
    };
    [gCrashRecords addObject:record];
    while (gCrashRecords.count > 50) [gCrashRecords removeObjectAtIndex:0];
    [self saveConfig];
}

+ (void)installCrashHandlers {
    // 先热身 backtrace，避免首次调用在 handler 里分配内存。
    void *warmup[4];
    (void)backtrace(warmup, 4);

    gPreviousExceptionHandler = NSGetUncaughtExceptionHandler();
    NSSetUncaughtExceptionHandler(&LCrashExceptionHandler);

    const int signals[] = {SIGSEGV, SIGABRT, SIGBUS, SIGILL, SIGFPE, SIGTRAP};
    for (NSUInteger i = 0; i < sizeof(signals) / sizeof(signals[0]); i++) {
        struct sigaction action;
        memset(&action, 0, sizeof(action));
        action.sa_handler = &LCrashSignalHandler;
        sigemptyset(&action.sa_mask);
        action.sa_flags = 0;
        sigaction(signals[i], &action, NULL);
    }
}

// 刷新镜像表：记录每个镜像 __TEXT 范围与命中的插件。插件镜像优先占位。
+ (void)refreshCrashImageTable {
    int next = 1 - gActiveImages;
    int count = 0;
    uint32_t imageCount = _dyld_image_count();
    for (int pass = 0; pass < 2 && count < LC_MAX_IMAGES; pass++) {
        for (uint32_t i = 0; i < imageCount && count < LC_MAX_IMAGES; i++) {
            const char *pathC = _dyld_get_image_name(i);
            if (!pathC) continue;
            NSString *path = @(pathC);

            // 路径命中优先（插件本体或 framework 内二进制），其次文件名命中。
            LCTweakEntry *matched = nil;
            for (LCTweakEntry *entry in gEntries) {
                NSString *entryPath = entry.url.path;
                if ([path isEqualToString:entryPath] ||
                    [path hasPrefix:[entryPath stringByAppendingString:@"/"]]) {
                    matched = entry;
                    break;
                }
            }
            if (!matched) {
                NSString *fileName = path.lastPathComponent;
                for (LCTweakEntry *entry in gEntries) {
                    if ([fileName isEqualToString:entry.baseName]) {
                        matched = entry;
                        break;
                    }
                }
            }
            BOOL isPlugin = matched != nil;
            if ((pass == 0) != isPlugin) continue;

            const struct mach_header_64 *header =
                (const struct mach_header_64 *)_dyld_get_image_header(i);
            if (!header || header->magic != MH_MAGIC_64) continue;
            intptr_t slide = _dyld_get_image_vmaddr_slide(i);
            uintptr_t start = 0, end = 0;
            const uint8_t *cursor = (const uint8_t *)(header + 1);
            for (uint32_t c = 0; c < header->ncmds; c++) {
                const struct load_command *cmd = (const struct load_command *)cursor;
                if (cmd->cmd == LC_SEGMENT_64) {
                    const struct segment_command_64 *seg =
                        (const struct segment_command_64 *)cursor;
                    if (strncmp(seg->segname, "__TEXT", 16) == 0) {
                        start = (uintptr_t)(seg->vmaddr + (uint64_t)slide);
                        end = start + (uintptr_t)seg->vmsize;
                        break;
                    }
                }
                cursor += cmd->cmdsize;
            }
            if (start == 0 || end <= start) continue;

            LCImageInfo *info = &gImages[next][count++];
            memset(info, 0, sizeof(*info));
            info->start = start;
            info->end = end;
            strncpy(info->name, path.lastPathComponent.UTF8String,
                    sizeof(info->name) - 1);
            if (matched) {
                strncpy(info->suspectKey, matched.key.UTF8String,
                        sizeof(info->suspectKey) - 1);
                strncpy(info->suspectName, matched.name.UTF8String,
                        sizeof(info->suspectName) - 1);
            }
        }
    }
    gImageCounts[next] = count;
    gActiveImages = next;
}

// ---------- 手势挂载 ----------
+ (void)scheduleGestureMount {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center addObserver:self.sharedPanel selector:@selector(windowDidBecomeKey:)
                       name:UIWindowDidBecomeKeyNotification object:nil];
        [center addObserver:self.sharedPanel selector:@selector(sceneDidActivate:)
                       name:UISceneDidActivateNotification object:nil];
        [self tryAttachGestureWithAttempt:0];
    });
}

+ (UIWindow *)guestWindow {
    UIWindow *fallback = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window == gPanelWindow || window.hidden || !window.rootViewController) continue;
            if (window.isKeyWindow) return window;
            if (!fallback) fallback = window;
        }
    }
    return fallback;
}

+ (void)tryAttachGestureWithAttempt:(NSInteger)attempt {
    UIWindow *window = [self guestWindow];
    if (window) {
        [self attachGestureToWindow:window];
        return;
    }
    if (attempt < 60) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self tryAttachGestureWithAttempt:attempt + 1];
        });
    }
}

+ (void)attachGestureToWindow:(UIWindow *)window {
    if (gDisplayEntries.count == 0) return;
    if (!window || window == gPanelWindow) return;
    if (objc_getAssociatedObject(window, kLCGestureAttachedKey)) return;
    objc_setAssociatedObject(window, kLCGestureAttachedKey, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UILongPressGestureRecognizer *gesture = [[UILongPressGestureRecognizer alloc]
        initWithTarget:self.sharedPanel action:@selector(handlePanelGesture:)];
    gesture.numberOfTouchesRequired = 3;
    gesture.minimumPressDuration = 0.5;
    gesture.cancelsTouchesInView = YES;
    gesture.delegate = self.sharedPanel;
    [window addGestureRecognizer:gesture];
}

- (void)windowDidBecomeKey:(NSNotification *)note {
    if ([note.object isKindOfClass:UIWindow.class]) {
        [LCTweakPanel attachGestureToWindow:(UIWindow *)note.object];
    }
}

- (void)sceneDidActivate:(NSNotification *)note {
    [LCTweakPanel tryAttachGestureWithAttempt:60];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return YES;
}

- (void)handlePanelGesture:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateBegan) {
        [LCTweakPanel presentPanel];
    }
}

// ---------- 面板窗口 ----------
+ (void)presentPanel {
    if (gDisplayEntries.count == 0) return;
    if (gPanelWindow || gPanelAnimating) return;
    UIWindow *guest = [self guestWindow];
    gGuestWindow = guest;
    UIWindow *window = nil;
    if ([guest.windowScene isKindOfClass:UIWindowScene.class]) {
        window = [[UIWindow alloc] initWithWindowScene:guest.windowScene];
    } else {
        window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    }
    window.windowLevel = UIWindowLevelAlert + 100;
    window.backgroundColor = UIColor.clearColor;
    LCTweakPanelViewController *panel = [LCTweakPanelViewController new];
    UINavigationController *nav = [[UINavigationController alloc]
        initWithRootViewController:panel];
    LCTweakPanelSheetViewController *sheet = [[LCTweakPanelSheetViewController alloc]
        initWithContentViewController:nav];
    window.rootViewController = sheet;
    gPanelWindow = window;
    gPanelAnimating = YES;
    // 必须先让窗口可见并完成布局，再设置 transform：transform 非 identity 时
    // 窗口给 rootView 赋 frame 会把 center 顶偏，动画落点跑到屏幕外。
    [window makeKeyAndVisible];
    [window layoutIfNeeded];
    UIView *sheetView = sheet.sheetView;
    CGFloat height = sheetView.bounds.size.height;
    // sheet 自下而上滑入，背景遮罩同步淡入，与向下箭头收起方向呼应。
    sheetView.transform = CGAffineTransformMakeTranslation(0, height);
    sheet.dimView.alpha = 0;
    [UIView animateWithDuration:0.32 delay:0
                        options:UIViewAnimationOptionCurveEaseOut |
                                UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        sheetView.transform = CGAffineTransformIdentity;
        sheet.dimView.alpha = 1;
    } completion:^(BOOL finished) {
        // 无论动画是否被打断，落点都强制归位，面板稳定停留。
        sheetView.transform = CGAffineTransformIdentity;
        sheet.dimView.alpha = 1;
        gPanelAnimating = NO;
    }];
}

+ (void)closePanel {
    UIWindow *window = gPanelWindow;
    if (!window || gPanelAnimating) return;
    gPanelAnimating = YES;
    LCTweakPanelSheetViewController *sheet =
        (LCTweakPanelSheetViewController *)window.rootViewController;
    UIView *sheetView = sheet.sheetView;
    CGFloat height = sheetView.bounds.size.height;
    // sheet 向下滑出、遮罩淡出，箭头朝下即收回去。
    [UIView animateWithDuration:0.28 delay:0
                        options:UIViewAnimationOptionCurveEaseIn |
                                UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        sheetView.transform = CGAffineTransformMakeTranslation(0, height);
        sheet.dimView.alpha = 0;
    } completion:^(BOOL finished) {
        if (gPanelWindow == window) gPanelWindow = nil;
        window.hidden = YES;
        window.windowScene = nil;
        window.rootViewController = nil;
        [gGuestWindow makeKeyAndVisible];
        gGuestWindow = nil;
        gPanelAnimating = NO;
    }];
}
@end

// ---------- 大半屏 sheet 容器 ----------
@implementation LCTweakPanelSheetViewController {
    UIViewController *_content;
    UIView *_dimView;
    UIView *_sheetView;
}

- (instancetype)initWithContentViewController:(UIViewController *)content {
    if (self = [super initWithNibName:nil bundle:nil]) {
        _content = content;
    }
    return self;
}

- (UIView *)dimView { return _dimView; }
- (UIView *)sheetView { return _sheetView; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;
    // 背景轻微变暗，客体内容仍可见。
    _dimView = [UIView new];
    _dimView.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.35];
    _dimView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_dimView];
    // sheet 本体：浅灰底（与面板 systemGroupedBackground 一致），
    // 顶部两角大圆角，底部贴底，高度约屏幕 90%（横屏同比例）。
    _sheetView = [UIView new];
    _sheetView.backgroundColor = UIColor.systemGroupedBackgroundColor;
    _sheetView.layer.cornerRadius = 24;
    _sheetView.layer.maskedCorners = kCALayerMinXMinYCorner | kCALayerMaxXMinYCorner;
    _sheetView.clipsToBounds = YES;
    _sheetView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_sheetView];
    [self addChildViewController:_content];
    _content.view.translatesAutoresizingMaskIntoConstraints = NO;
    [_sheetView addSubview:_content.view];
    [_content didMoveToParentViewController:self];
    [NSLayoutConstraint activateConstraints:@[
        [_dimView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [_dimView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_dimView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_dimView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [_sheetView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_sheetView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_sheetView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [_sheetView.heightAnchor constraintEqualToAnchor:self.view.heightAnchor
                                              multiplier:0.90],
        [_content.view.topAnchor constraintEqualToAnchor:_sheetView.topAnchor],
        [_content.view.leadingAnchor constraintEqualToAnchor:_sheetView.leadingAnchor],
        [_content.view.trailingAnchor constraintEqualToAnchor:_sheetView.trailingAnchor],
        [_content.view.bottomAnchor constraintEqualToAnchor:_sheetView.bottomAnchor],
    ]];
}

@end

// ---------- 面板界面 ----------
static NSString *LCDateString(NSTimeInterval time) {
    NSDateFormatter *formatter = [NSDateFormatter new];
    // 日期格式跟随主 App 语言/区域（面板语言跟随主 App，不跟随客体）。
    NSString *language = LCPanelMainAppBundle().preferredLocalizations.firstObject;
    formatter.locale = language.length > 0
        ? [NSLocale localeWithLocaleIdentifier:language]
        : NSLocale.currentLocale;
    formatter.dateStyle = NSDateFormatterMediumStyle;
    formatter.timeStyle = NSDateFormatterMediumStyle;
    return [formatter stringFromDate:[NSDate dateWithTimeIntervalSince1970:time]];
}

@implementation LCTweakPanelViewController {
    BOOL _changed;
    UIView *_pluginCard;
    UITableView *_pluginTable;
    UITableView *_bottomTable;
    NSLayoutConstraint *_bottomHeight;
    UIView *_dragSnapshot;
    NSIndexPath *_dragIndexPath;
    CGFloat _dragOffsetY;
    CGPoint _dragLocation;
    CADisplayLink *_dragScrollLink;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = LCTweakPanelLocalized(@"lc.tweakPanel.title");
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    // 布局定版：下部（全部启停+崩溃自愈）固定高度贴底，上部剩余空间
    // 全部给插件列表卡片。卡片撑满剩余高度不随内容收缩，插件少时
    // 空白留在卡片内，插件多时卡片内滚动。
    _pluginCard = [UIView new];
    _pluginCard.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    _pluginCard.layer.cornerRadius = 12;
    _pluginCard.clipsToBounds = YES;
    _pluginCard.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_pluginCard];
    _pluginTable = [[UITableView alloc] initWithFrame:CGRectZero
                                                style:UITableViewStylePlain];
    _pluginTable.backgroundColor = UIColor.clearColor;
    _pluginTable.separatorInset = UIEdgeInsetsMake(0, 60, 0, 0);
    _bottomTable = [[UITableView alloc] initWithFrame:CGRectZero
                                                style:UITableViewStyleInsetGrouped];
    for (UITableView *table in @[_pluginTable, _bottomTable]) {
        table.dataSource = self;
        table.delegate = self;
        table.translatesAutoresizingMaskIntoConstraints = NO;
    }
    [_pluginCard addSubview:_pluginTable];
    [self.view addSubview:_bottomTable];
    _bottomTable.scrollEnabled = NO;
    _bottomHeight = [_bottomTable.heightAnchor constraintEqualToConstant:260];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [_pluginCard.topAnchor constraintEqualToAnchor:safe.topAnchor constant:16],
        [_pluginCard.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16],
        [_pluginCard.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16],
        [_pluginCard.bottomAnchor constraintEqualToAnchor:_bottomTable.topAnchor],
        [_pluginTable.topAnchor constraintEqualToAnchor:_pluginCard.topAnchor],
        [_pluginTable.leadingAnchor constraintEqualToAnchor:_pluginCard.leadingAnchor],
        [_pluginTable.trailingAnchor constraintEqualToAnchor:_pluginCard.trailingAnchor],
        [_pluginTable.bottomAnchor constraintEqualToAnchor:_pluginCard.bottomAnchor],
        [_bottomTable.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_bottomTable.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_bottomTable.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        _bottomHeight,
    ]];
    // 右上向下箭头收起面板：所有改动已在操作当下立即写 plist 落盘。
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"chevron.down"]
                style:UIBarButtonItemStylePlain
               target:self action:@selector(closeTapped)];
    // 不用系统编辑模式：它的 reorder 控件固定在右侧，会与开关重叠。
    // 拖动柄自绘在左侧，长按拖动排序（见 handleDragGesture:）。
}

- (void)closeTapped {
    [LCTweakPanel closePanel];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [_bottomTable layoutIfNeeded];
    // 下部按内容固定高度；横屏等可用高度不足时封顶并允许其内部滚动，
    // 给插件列表卡片至少留 120 高，底部区不被顶出屏幕。
    CGFloat safeH = self.view.safeAreaLayoutGuide.layoutFrame.size.height;
    CGFloat contentH = _bottomTable.contentSize.height;
    CGFloat maxBottomH = MAX(safeH - 16 - 120, 0);
    CGFloat bottomH = MIN(contentH, maxBottomH);
    _bottomTable.scrollEnabled = contentH > bottomH + 1;
    if (bottomH > 0 && fabs(_bottomHeight.constant - bottomH) > 1) {
        _bottomHeight.constant = bottomH;
    }
    // 插件列表卡片高度由约束决定（顶栏下到下部区顶部），不随内容变化。
}

// 逻辑分区：插件表=0，底部表 0->1（全部启停）、1->2（崩溃自愈）
- (NSInteger)logicalSectionForTable:(UITableView *)tableView section:(NSInteger)section {
    return tableView == _pluginTable ? 0 : section + 1;
}


- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return tableView == _pluginTable ? 1 : 2;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    section = [self logicalSectionForTable:tableView section:section];
    if (section == 0) return MAX((NSInteger)LCTweakPanel.displayEntries.count, 1);
    if (section == 1) return 1;
    return 3;
}

// 无分组标题、无 footer，只留卡片间距。
- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section {
    section = [self logicalSectionForTable:tableView section:section];
    return section == 0 ? 0.01 : 14;
}

- (CGFloat)tableView:(UITableView *)tableView heightForFooterInSection:(NSInteger)section {
    return 0.01;
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSInteger section = [self logicalSectionForTable:tableView section:indexPath.section];
    return section == 1 ? 64 : UITableViewAutomaticDimension;
}

// 自绘行布局：拖动柄（左）+ 名称 + 全局/专属标签 + 开关（右），互不重叠。
// tag: 101 拖动柄 102 名称 103 标签 104 开关
- (UITableViewCell *)layoutCellInTable:(UITableView *)tableView
                            identifier:(NSString *)identifier
                              showGrip:(BOOL)showGrip
                               showTag:(BOOL)showTag
                            showSwitch:(BOOL)showSwitch {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:identifier];
    if (cell) return cell;
    cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                  reuseIdentifier:identifier];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    // 与卡片底色一致：插件表已改 plain 样式置于撑满的卡片容器内，
    // 深色模式下 cell 默认底色与卡片不一致会显出色块。
    cell.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    UIView *content = cell.contentView;

    UILabel *grip = [UILabel new];
    grip.tag = 101;
    grip.text = @"≡";
    grip.font = [UIFont systemFontOfSize:20 weight:UIFontWeightMedium];
    grip.textColor = UIColor.tertiaryLabelColor;
    grip.textAlignment = NSTextAlignmentCenter;
    grip.userInteractionEnabled = YES;
    grip.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:grip];
    UILongPressGestureRecognizer *drag = [[UILongPressGestureRecognizer alloc]
        initWithTarget:self action:@selector(handleDragGesture:)];
    drag.minimumPressDuration = 0.15;
    [grip addGestureRecognizer:drag];

    UILabel *name = [UILabel new];
    name.tag = 102;
    name.font = [UIFont systemFontOfSize:17];
    name.textColor = UIColor.labelColor;
    name.lineBreakMode = NSLineBreakByTruncatingTail;
    name.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:name];

    UILabel *tag = [UILabel new];
    tag.tag = 103;
    tag.font = [UIFont systemFontOfSize:11];
    tag.textColor = UIColor.secondaryLabelColor;
    tag.translatesAutoresizingMaskIntoConstraints = NO;
    [tag setContentHuggingPriority:UILayoutPriorityRequired
                           forAxis:UILayoutConstraintAxisHorizontal];
    [tag setContentCompressionResistancePriority:UILayoutPriorityRequired
                                        forAxis:UILayoutConstraintAxisHorizontal];
    [content addSubview:tag];

    UISwitch *toggle = [UISwitch new];
    toggle.tag = 104;
    toggle.translatesAutoresizingMaskIntoConstraints = NO;
    [toggle addTarget:self action:@selector(switchChanged:)
     forControlEvents:UIControlEventValueChanged];
    [content addSubview:toggle];

    grip.hidden = !showGrip;
    tag.hidden = !showTag;
    toggle.hidden = !showSwitch;

    UILayoutGuide *safe = content.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [grip.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:8],
        [grip.widthAnchor constraintEqualToConstant:showGrip ? 32 : 0],
        [grip.centerYAnchor constraintEqualToAnchor:content.centerYAnchor],
        [grip.heightAnchor constraintEqualToAnchor:content.heightAnchor],
        [name.leadingAnchor constraintEqualToAnchor:grip.trailingAnchor constant:4],
        [name.centerYAnchor constraintEqualToAnchor:content.centerYAnchor],
        [name.topAnchor constraintGreaterThanOrEqualToAnchor:content.topAnchor constant:12],
        [name.bottomAnchor constraintLessThanOrEqualToAnchor:content.bottomAnchor constant:-12],
        [tag.leadingAnchor constraintGreaterThanOrEqualToAnchor:name.trailingAnchor constant:8],
        [tag.centerYAnchor constraintEqualToAnchor:content.centerYAnchor],
        [toggle.leadingAnchor constraintEqualToAnchor:tag.trailingAnchor constant:10],
        [toggle.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
        [toggle.centerYAnchor constraintEqualToAnchor:content.centerYAnchor],
    ]];
    return cell;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSInteger section = [self logicalSectionForTable:tableView section:indexPath.section];
    if (section == 1) return [self batchCellForTableView:tableView];

    if (section == 0) {
        NSArray<LCTweakEntry *> *entries = LCTweakPanel.displayEntries;
        if (entries.count == 0) {
            UITableViewCell *cell = [self layoutCellInTable:tableView identifier:@"empty"
                                                          showGrip:NO showTag:NO showSwitch:NO];
            UILabel *name = [cell.contentView viewWithTag:102];
            name.text = LCTweakPanelLocalized(@"lc.tweakPanel.noTweaks");
            name.textColor = UIColor.secondaryLabelColor;
            return cell;
        }
        LCTweakEntry *entry = entries[(NSUInteger)indexPath.row];
        UITableViewCell *cell = [self layoutCellInTable:tableView identifier:@"plugin"
                                                      showGrip:YES showTag:YES showSwitch:YES];
        UILabel *name = [cell.contentView viewWithTag:102];
        name.text = entry.name;
        name.textColor = entry.fileDisabled ? UIColor.secondaryLabelColor
                                            : UIColor.labelColor;
        UILabel *tag = [cell.contentView viewWithTag:103];
        tag.text = entry.isGlobal ? LCTweakPanelLocalized(@"lc.tweakPanel.global") : LCTweakPanelLocalized(@"lc.tweakPanel.appSpecific");
        UISwitch *toggle = [cell.contentView viewWithTag:104];
        toggle.on = [LCTweakPanel entryEnabled:entry];
        toggle.enabled = !entry.fileDisabled;
        return cell;
    }

    // 崩溃自愈：两个开关 + 记录入口。
    if (indexPath.row == 2) {
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"recordRow"];
        if (!cell) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1
                                          reuseIdentifier:@"recordRow"];
        }
        cell.textLabel.text = LCTweakPanelLocalized(@"lc.tweakPanel.crashRecords");
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%lu",
                                     (unsigned long)LCTweakPanel.crashRecords.count];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        return cell;
    }
    UITableViewCell *cell = [self layoutCellInTable:tableView identifier:@"crashSwitch"
                                                  showGrip:NO showTag:NO showSwitch:YES];
    UILabel *name = [cell.contentView viewWithTag:102];
    name.text = indexPath.row == 0 ? LCTweakPanelLocalized(@"lc.tweakPanel.disableSuspectAfterCrash")
                                   : LCTweakPanelLocalized(@"lc.tweakPanel.disableAllAfterCrash");
    name.textColor = UIColor.labelColor;
    UISwitch *toggle = [cell.contentView viewWithTag:104];
    toggle.enabled = YES;
    toggle.on = indexPath.row == 0 ? LCTweakPanel.crashDisableSuspect
                                   : LCTweakPanel.crashDisableAll;
    return cell;
}

// 长按左侧拖动柄拖动排序：快照跟随手指，跨行即换位并即时落盘。
- (void)handleDragGesture:(UILongPressGestureRecognizer *)gesture {
    UITableView *tableView = _pluginTable;
    CGPoint location = [gesture locationInView:tableView];
    _dragLocation = location;
    if (gesture.state == UIGestureRecognizerStateBegan) {
        UIView *view = gesture.view;
        while (view && ![view isKindOfClass:UITableViewCell.class]) view = view.superview;
        NSIndexPath *indexPath = [tableView indexPathForCell:(UITableViewCell *)view];
        if (!indexPath || indexPath.section != 0 ||
            LCTweakPanel.displayEntries.count < 2) return;
        UITableViewCell *cell = [tableView cellForRowAtIndexPath:indexPath];
        _dragIndexPath = indexPath;
        _dragOffsetY = location.y - cell.center.y;
        _dragSnapshot = [cell snapshotViewAfterScreenUpdates:YES];
        _dragSnapshot.frame = cell.frame;
        _dragSnapshot.layer.shadowColor = UIColor.blackColor.CGColor;
        _dragSnapshot.layer.shadowOpacity = 0.18;
        _dragSnapshot.layer.shadowRadius = 8;
        _dragSnapshot.layer.shadowOffset = CGSizeMake(0, 4);
        [tableView addSubview:_dragSnapshot];
        cell.hidden = YES;
        tableView.scrollEnabled = NO;
        // 拖到列表边缘自动滚动，超长列表也能拖到任意位置。
        _dragScrollLink = [CADisplayLink displayLinkWithTarget:self
                                                       selector:@selector(dragAutoScroll)];
        [_dragScrollLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        [UIView animateWithDuration:0.18 animations:^{
            self->_dragSnapshot.transform = CGAffineTransformMakeScale(1.02, 1.02);
            self->_dragSnapshot.alpha = 0.95;
        }];
    } else if (gesture.state == UIGestureRecognizerStateChanged) {
        [self updateDragAtLocation:location];
    } else if (gesture.state == UIGestureRecognizerStateEnded ||
               gesture.state == UIGestureRecognizerStateCancelled ||
               gesture.state == UIGestureRecognizerStateFailed) {
        if (!_dragSnapshot) return;
        UIView *snapshot = _dragSnapshot;
        NSIndexPath *indexPath = _dragIndexPath;
        _dragSnapshot = nil;
        _dragIndexPath = nil;
        [_dragScrollLink invalidate];
        _dragScrollLink = nil;
        tableView.scrollEnabled = YES;
        UITableViewCell *cell = [tableView cellForRowAtIndexPath:indexPath];
        [UIView animateWithDuration:0.2 animations:^{
            snapshot.transform = CGAffineTransformIdentity;
            snapshot.alpha = 1;
            if (cell) snapshot.center = cell.center;
        } completion:^(BOOL finished) {
            [snapshot removeFromSuperview];
            cell.hidden = NO;
            [tableView reloadData];
        }];
    }
}

- (void)updateDragAtLocation:(CGPoint)location {
    if (!_dragSnapshot) return;
    UITableView *tableView = _pluginTable;
    CGPoint center = _dragSnapshot.center;
    center.y = location.y - _dragOffsetY;
    _dragSnapshot.center = center;
    NSIndexPath *target = [tableView indexPathForRowAtPoint:
        CGPointMake(center.x, center.y)];
    if (!target || target.section != 0 ||
        [target isEqual:_dragIndexPath]) return;
    [LCTweakPanel moveDisplayEntryFrom:_dragIndexPath.row to:target.row];
    _changed = YES;
    [tableView moveRowAtIndexPath:_dragIndexPath toIndexPath:target];
    _dragIndexPath = target;
    for (UITableViewCell *visible in tableView.visibleCells) {
        NSIndexPath *path = [tableView indexPathForCell:visible];
        visible.hidden = [path isEqual:_dragIndexPath];
    }
}

- (void)dragAutoScroll {
    if (!_dragSnapshot) return;
    UITableView *tableView = _pluginTable;
    CGFloat visibleTop = tableView.contentOffset.y;
    CGFloat visibleBottom = visibleTop + tableView.bounds.size.height;
    CGFloat edge = 56;
    CGFloat delta = 0;
    if (_dragLocation.y < visibleTop + edge) delta = -8;
    else if (_dragLocation.y > visibleBottom - edge) delta = 8;
    if (delta == 0) return;
    CGFloat maxOffset = MAX(tableView.contentSize.height - tableView.bounds.size.height, 0);
    CGFloat newOffset = MIN(MAX(tableView.contentOffset.y + delta, 0), maxOffset);
    if (newOffset == tableView.contentOffset.y) return;
    tableView.contentOffset = CGPointMake(tableView.contentOffset.x, newOffset);
    _dragLocation.y += delta;
    [self updateDragAtLocation:_dragLocation];
}

// 全部启用 / 全部禁用横排双按钮，夹在插件列表与崩溃自愈之间。
- (UITableViewCell *)batchCellForTableView:(UITableView *)tableView {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"batch"];
    if (cell) return cell;
    cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                  reuseIdentifier:@"batch"];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.backgroundColor = UIColor.clearColor;

    UIButton *enable = [self batchButtonWithTitle:LCTweakPanelLocalized(@"lc.tweakPanel.enableAll") action:@selector(enableAllTapped)];
    UIButton *disable = [self batchButtonWithTitle:LCTweakPanelLocalized(@"lc.tweakPanel.disableAll") action:@selector(disableAllTapped)];
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[enable, disable]];
    stack.axis = UILayoutConstraintAxisHorizontal;
    stack.distribution = UIStackViewDistributionFillEqually;
    stack.spacing = 12;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [cell.contentView addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor],
        [stack.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:10],
        [stack.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-10],
    ]];
    return cell;
}

- (UIButton *)batchButtonWithTitle:(NSString *)title action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:16];
    [button setTitleColor:UIColor.labelColor forState:UIControlStateNormal];
    button.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    button.layer.cornerRadius = 10;
    button.layer.masksToBounds = YES;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (void)enableAllTapped {
    [LCTweakPanel enableAllEntries];
    _changed = YES;
    [_pluginTable reloadData];
}

- (void)disableAllTapped {
    [LCTweakPanel disableAllEntries];
    _changed = YES;
    [_pluginTable reloadData];
}

- (void)switchChanged:(UISwitch *)toggle {
    UIView *view = toggle;
    while (view && ![view isKindOfClass:UITableViewCell.class]) view = view.superview;
    UITableView *tableView = nil;
    for (UIView *v = view; v; v = v.superview) {
        if ([v isKindOfClass:UITableView.class]) { tableView = (UITableView *)v; break; }
    }
    NSIndexPath *indexPath = [tableView indexPathForCell:(UITableViewCell *)view];
    if (!indexPath) return;
    if (tableView == _pluginTable) {
        LCTweakEntry *entry = LCTweakPanel.displayEntries[(NSUInteger)indexPath.row];
        [LCTweakPanel setEntry:entry enabled:toggle.on];
        _changed = YES;
    } else if (indexPath.row == 0) {
        [LCTweakPanel setCrashDisableSuspect:toggle.on];
    } else {
        [LCTweakPanel setCrashDisableAll:toggle.on];
    }
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (tableView == _bottomTable && indexPath.section == 1 && indexPath.row == 2) {
        LCrashRecordsViewController *records = [[LCrashRecordsViewController alloc]
            initWithStyle:UITableViewStyleInsetGrouped];
        [self.navigationController pushViewController:records animated:YES];
    }
}

@end


// 分享崩溃日志：写纯文本临时文件，走系统分享面板。无记录时入口不出现。
static void LCPresentCrashLogShare(UIViewController *viewController,
                                   UIBarButtonItem *item) {
    if (LCTweakPanel.crashRecords.count == 0) return;
    NSString *path = [NSTemporaryDirectory()
        stringByAppendingPathComponent:LCTweakPanel.crashLogExportFileName];
    NSError *error = nil;
    if (![LCTweakPanel.crashLogExportText writeToFile:path atomically:YES
            encoding:NSUTF8StringEncoding error:&error]) {
        NSLog(@"[LCTweakPanel] crash log export failed: %@", error);
        return;
    }
    UIActivityViewController *share = [[UIActivityViewController alloc]
        initWithActivityItems:@[[NSURL fileURLWithPath:path]] applicationActivities:nil];
    share.popoverPresentationController.barButtonItem = item;
    [viewController presentViewController:share animated:YES completion:nil];
}

static UIBarButtonItem *LCCrashLogShareItem(id target, SEL action) {
    if (LCTweakPanel.crashRecords.count == 0) return nil;
    UIBarButtonItem *item = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemAction
                             target:target action:action];
    item.accessibilityLabel = LCTweakPanelLocalized(@"lc.tweakPanel.exportCrashLog");
    return item;
}

// 二级页左上返回：纯图标，不带上一级标题文字。整卡内容切换，
// 卡片高度形态不变，返回切回主面板内容。
static UIBarButtonItem *LCCrashLogBackItem(id target, SEL action) {
    UIBarButtonItem *item = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"chevron.left"]
                style:UIBarButtonItemStylePlain
               target:target action:action];
    item.accessibilityLabel = LCTweakPanelLocalized(@"lc.tweakPanel.back");
    return item;
}

@implementation LCrashRecordsViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = LCTweakPanelLocalized(@"lc.tweakPanel.crashRecords");
    self.navigationItem.rightBarButtonItem =
        LCCrashLogShareItem(self, @selector(shareCrashLog:));
    self.navigationItem.leftBarButtonItem =
        LCCrashLogBackItem(self, @selector(backTapped));
}

- (void)shareCrashLog:(UIBarButtonItem *)item {
    LCPresentCrashLogShare(self, item);
}

- (void)backTapped {
    [self.navigationController popViewControllerAnimated:YES];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return MAX((NSInteger)LCTweakPanel.crashRecords.count, 1);
}

- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section {
    return 0.01;
}

- (CGFloat)tableView:(UITableView *)tableView heightForFooterInSection:(NSInteger)section {
    return 0.01;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"record"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:@"record"];
    }
    NSArray<NSDictionary *> *records = LCTweakPanel.crashRecords;
    if (records.count == 0) {
        cell.textLabel.text = LCTweakPanelLocalized(@"lc.tweakPanel.noRecords");
        cell.textLabel.textColor = UIColor.secondaryLabelColor;
        cell.detailTextLabel.text = nil;
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    NSDictionary *record = records[records.count - 1 - (NSUInteger)indexPath.row];
    cell.textLabel.text = record[@"reason"];
    cell.textLabel.textColor = UIColor.labelColor;
    NSString *suspect = record[@"suspectName"];
    NSString *action = record[@"action"];
    NSMutableString *detail = [NSMutableString stringWithString:
        LCDateString([record[@"time"] doubleValue])];
    if (suspect.length > 0) [detail appendFormat:@" · %@", suspect];
    if (action.length > 0) [detail appendFormat:@" · %@", action];
    cell.detailTextLabel.text = detail;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSArray<NSDictionary *> *records = LCTweakPanel.crashRecords;
    if (records.count == 0) return;
    LCrashDetailViewController *detail = [LCrashDetailViewController new];
    detail.record = records[records.count - 1 - (NSUInteger)indexPath.row];
    [self.navigationController pushViewController:detail animated:YES];
}

@end

@implementation LCrashDetailViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = LCTweakPanelLocalized(@"lc.tweakPanel.details");
    self.navigationItem.rightBarButtonItem =
        LCCrashLogShareItem(self, @selector(shareCrashLog:));
    self.navigationItem.leftBarButtonItem =
        LCCrashLogBackItem(self, @selector(backTapped));
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    NSDictionary *record = self.record ?: @{};
    NSString *suspect = record[@"suspectName"];
    NSString *action = record[@"action"];
    NSMutableString *text = [NSMutableString string];
    [text appendFormat:@"%@\n", [NSString stringWithFormat:LCTweakPanelLocalized(@"lc.tweakPanel.detailTime %@"),
        LCDateString([record[@"time"] doubleValue])]];
    [text appendFormat:@"%@\n", [NSString stringWithFormat:LCTweakPanelLocalized(@"lc.tweakPanel.detailReason %@"),
        record[@"reason"] ?: @""]];
    [text appendFormat:@"%@\n", [NSString stringWithFormat:LCTweakPanelLocalized(@"lc.tweakPanel.detailSuspect %@"),
        suspect.length > 0 ? suspect : LCTweakPanelLocalized(@"lc.common.none")]];
    [text appendFormat:@"%@\n", [NSString stringWithFormat:LCTweakPanelLocalized(@"lc.tweakPanel.detailAction %@"),
        action.length > 0 ? action : LCTweakPanelLocalized(@"lc.common.none")]];
    [text appendFormat:@"%@\n", [NSString stringWithFormat:LCTweakPanelLocalized(@"lc.tweakPanel.detailStreak %@ %@"),
        record[@"streakTotal"] ?: @0, record[@"streakSuspectCount"] ?: @0]];
    NSArray<NSString *> *frames = record[@"frames"];
    if ([frames isKindOfClass:NSArray.class] && frames.count > 0) {
        [text appendFormat:@"\n%@\n", LCTweakPanelLocalized(@"lc.tweakPanel.detailFrames")];
        for (NSString *frame in frames) [text appendFormat:@"%@\n", frame];
    }
    UITextView *textView = [UITextView new];
    textView.text = text;
    textView.font = [UIFont systemFontOfSize:14];
    textView.editable = NO;
    textView.backgroundColor = UIColor.clearColor;
    textView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:textView];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [textView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [textView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
        [textView.topAnchor constraintEqualToAnchor:safe.topAnchor constant:12],
        [textView.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
    ]];
}


- (void)shareCrashLog:(UIBarButtonItem *)item {
    LCPresentCrashLogShare(self, item);
}

- (void)backTapped {
    [self.navigationController popViewControllerAnimated:YES];
}

@end
