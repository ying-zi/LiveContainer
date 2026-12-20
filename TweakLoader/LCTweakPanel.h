// 插件管理面板：三指长按呼出，开关/排序只影响当前客体，另含崩溃自愈。
// LCTweakPanel.m 已加入 pbxproj 的 membershipExceptions 参与 TweakLoader 编译。
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface LCTweakPanel : NSObject

// constructor 早期调用：读配置、扫描插件、处理上次崩溃、装崩溃处理与手势。
// 必须在加载任何插件之前调用，自动禁用才能作用于本次启动。
+ (void)prepareWithGlobalFolder:(NSString *)globalFolder
              tweakFolderName:(nullable NSString *)tweakFolderName
                       mainOnly:(BOOL)mainOnly;

// 有排序配置时返回按统一顺序排好、已过滤禁用项的待加载 URL；
// 无排序配置返回 nil，调用方走原有遍历（零变化）。
+ (nullable NSArray<NSURL *> *)orderedTweakURLsIfConfigured;

// 原有遍历时逐项询问：该文件是否被面板禁用（当前客体）。
+ (BOOL)shouldSkipTweakAtURL:(NSURL *)url;

// 每个插件 dlopen 成功后调用，刷新崩溃栈的镜像表以便识别可疑插件。
+ (void)refreshCrashImageTable;

@end

NS_ASSUME_NONNULL_END
