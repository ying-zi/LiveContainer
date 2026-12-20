#import <Foundation/Foundation.h>

extern int extract(NSString* fileToExtract, NSString* extractionPath, NSProgress* progress);

/// 解包 .deb 插件包：读取 ar 归档内的 data.tar.*（gz/xz/zst/bz2/lzma 等由 libarchive 过滤器处理），
/// 只提取 DynamicLibraries 下的 .dylib/.plist、Library/Frameworks 与 usr/lib 下的依赖库/framework，
/// 平铺写入 destDir。防路径穿越：拒绝 .. 组件、只写普通文件、跳过符号链接。
/// 成功返回 YES，extractedNames 为提取到的顶层文件名（.dylib/.plist/.framework）；
/// 失败返回 NO，errorMessage 为可读的中文报错。
extern BOOL extractDebTweaks(NSString* debPath, NSString* destDir,
                             NSMutableArray<NSString*>* extractedNames,
                             NSString** errorMessage);
