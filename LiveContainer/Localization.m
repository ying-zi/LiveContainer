//
//  Localization.m
//  LiveContainer
//
//  Created by s s on 2024/9/21.
//
#import "Localization.h"

// 客体在 LiveProcess 扩展进程里运行时，lcMainBundle 指向 PlugIns/LiveProcess.appex，
// 扩展包内没有 Localizable.strings，直接查必然回退 key。向上两级回到主 App 包再查，
// 与 TweakLoader/Dyld 里处理 lcMainBundlePath 的方式一致。
static NSBundle *LCResolvedMainBundle(void) {
    NSBundle *bundle = [NSUserDefaults lcMainBundle];
    NSString *path = bundle.bundlePath;
    if ([path.pathExtension isEqualToString:@"appex"]) {
        NSString *appPath = path.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
        NSBundle *appBundle = [NSBundle bundleWithPath:appPath];
        if (appBundle) return appBundle;
    }
    return bundle;
}

@implementation NSString (Localization)

// Class method for the English language bundle
+ (NSBundle *)enBundle {
    static NSBundle *enBundle = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *language = @"en";
        NSString *path = [LCResolvedMainBundle() pathForResource:language ofType:@"lproj"];
        enBundle = [NSBundle bundleWithPath:path];
    });
    return enBundle;
}

// Instance method to return a localized string
- (NSString *)localized {
    NSString *message = [LCResolvedMainBundle() localizedStringForKey:self value:@"" table:nil];
    
    if (message.length > 0 && ![message isEqualToString:self]) {
        return message;
    }

    NSString *forcedString = [[NSString enBundle] localizedStringForKey:self value:nil table:nil];
    
    if (forcedString.length > 0 && ![forcedString isEqualToString:self]) {
        return forcedString;
    } else {
        return self;
    }
}

// Instance method for localization with format
- (NSString *)localizeWithFormat:(NSString*)arg1, ... {
    va_list args;
    va_start(args, arg1);
    NSString *formattedString = [NSString localizedStringWithFormat:[self localized], arg1, args];
//    NSString *formattedString = [[NSString alloc] localized:[self localized] arguments:arg1, args];
    va_end(args);
    return formattedString;
}

@end
