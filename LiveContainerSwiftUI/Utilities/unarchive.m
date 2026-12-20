#import "unarchive.h"

#include "archive.h"
#include "archive_entry.h"

static int
copy_data(struct archive *ar, struct archive *aw, NSProgress *progress)
{
  int r;
  const void *buff;
  size_t size;
  la_int64_t offset;

  for (;;) {
    r = archive_read_data_block(ar, &buff, &size, &offset);
    if (r == ARCHIVE_EOF)
      return (ARCHIVE_OK);
    if (r < ARCHIVE_OK)
      return (r);
    r = archive_write_data_block(aw, buff, size, offset);
    if (r < ARCHIVE_OK) {
      fprintf(stderr, "%s\n", archive_error_string(aw));
      return (r);
    }
    progress.completedUnitCount += size;
  }
}

int extract(NSString* fileToExtract, NSString* extractionPath, NSProgress* progress)
{
    struct archive *a;
    struct archive *ext;
    struct archive_entry *entry;
    int flags;
    int r;

    /* Select which attributes we want to restore. */
    flags = ARCHIVE_EXTRACT_TIME;
    flags |= ARCHIVE_EXTRACT_PERM;
    flags |= ARCHIVE_EXTRACT_ACL;
    flags |= ARCHIVE_EXTRACT_FFLAGS;

    // Calculate decompressed size
    a = archive_read_new();
    archive_read_support_format_all(a);
    archive_read_support_filter_all(a);
    if ((r = archive_read_open_filename(a, fileToExtract.fileSystemRepresentation, 10240))) {
        archive_read_free(a);
        return 1;
    }
    while ((r = archive_read_next_header(a, &entry)) != ARCHIVE_EOF) {
        if (r < ARCHIVE_OK)
            fprintf(stderr, "%s\n", archive_error_string(a));
        if (r < ARCHIVE_WARN) {
            archive_read_close(a);
            archive_read_free(a);
            return 1;
        }
        progress.totalUnitCount += archive_entry_size(entry);
    }
    archive_read_close(a);
    archive_read_free(a);

    // Re-open the archive and extract
    a = archive_read_new();
    archive_read_support_format_all(a);
    archive_read_support_filter_all(a);
    if ((r = archive_read_open_filename(a, fileToExtract.fileSystemRepresentation, 10240))) {
        archive_read_free(a);
        return 1;
    }
    ext = archive_write_disk_new();
    archive_write_disk_set_options(ext, flags);
    archive_write_disk_set_standard_lookup(ext);

    while ((r = archive_read_next_header(a, &entry)) != ARCHIVE_EOF) {
        if (r == ARCHIVE_EOF)
            break;
        if (r < ARCHIVE_OK)
            fprintf(stderr, "%s\n", archive_error_string(a));
        if (r < ARCHIVE_WARN)
            break;
        
        NSString* currentFile = [NSString stringWithUTF8String:archive_entry_pathname(entry)];
        NSString* fullOutputPath = [extractionPath stringByAppendingPathComponent:currentFile];
        //printf("extracting %@ to %@\n", currentFile, fullOutputPath);
        archive_entry_set_pathname(entry, fullOutputPath.fileSystemRepresentation);
        
        r = archive_write_header(ext, entry);
        if (r < ARCHIVE_OK)
            fprintf(stderr, "%s\n", archive_error_string(ext));
        else if (archive_entry_size(entry) > 0) {
            r = copy_data(a, ext, progress);
            if (r < ARCHIVE_OK)
                fprintf(stderr, "%s\n", archive_error_string(ext));
            if (r < ARCHIVE_WARN)
                break;
        }
        r = archive_write_finish_entry(ext);
        if (r < ARCHIVE_OK)
            fprintf(stderr, "%s\n", archive_error_string(ext));
        if (r < ARCHIVE_WARN)
            break;
    }
    archive_read_close(a);
    archive_read_free(a);
    archive_write_close(ext);
    archive_write_free(ext);
    
    return 0;
}

// MARK: - .deb 插件解包

static const long long kDebMaxDataTarSize = 512LL * 1024 * 1024;
static const long long kDebMaxExtractedSize = 512LL * 1024 * 1024;

/// 判断 tar 内路径是否为要提取的插件文件，返回写入目标目录的相对路径，nil 表示跳过。
static NSString* debDestinationRelativePath(NSArray<NSString*>* components) {
    NSUInteger count = components.count;
    if (count == 0) {
        return nil;
    }
    NSString* last = components.lastObject;
    NSString* ext = last.pathExtension.lowercaseString;

    for (NSUInteger i = 0; i < count; i++) {
        NSString* comp = components[i];
        // MobileSubstrate/DynamicLibraries 下的插件本体与过滤器 plist（允许再套一层子目录）
        if ([comp isEqualToString:@"DynamicLibraries"] && i > 0 &&
            [components[i - 1] isEqualToString:@"MobileSubstrate"]) {
            if (i + 1 < count && ([ext isEqualToString:@"dylib"] || [ext isEqualToString:@"plist"])) {
                return last;
            }
            return nil;
        }
        // Library/Frameworks/X.framework/... 整包保留内部结构
        if ([comp hasSuffix:@".framework"] && i > 0 &&
            [components[i - 1] isEqualToString:@"Frameworks"]) {
            NSArray<NSString*>* rest = [components subarrayWithRange:NSMakeRange(i, count - i)];
            return [rest componentsJoinedByString:@"/"];
        }
        // Library/Frameworks/*.dylib 依赖库
        if ([comp isEqualToString:@"Frameworks"] && i + 2 == count &&
            [ext isEqualToString:@"dylib"]) {
            return last;
        }
        // usr/lib/*.dylib 依赖库（rootless 为 var/jb/usr/lib）
        if ([comp isEqualToString:@"lib"] && i > 0 &&
            [components[i - 1] isEqualToString:@"usr"] && i + 2 == count &&
            [ext isEqualToString:@"dylib"]) {
            return last;
        }
    }
    return nil;
}

BOOL extractDebTweaks(NSString* debPath, NSString* destDir,
                      NSMutableArray<NSString*>* extractedNames,
                      NSString** errorMessage) {
    NSFileManager* fm = [NSFileManager defaultManager];
    NSString* stdDestDir = destDir.stringByStandardizingPath;

    // 第一步：从 ar 归档里取出 data.tar.* 的原始字节
    struct archive* ar = archive_read_new();
    archive_read_support_format_all(ar);
    archive_read_support_filter_all(ar);
    if (archive_read_open_filename(ar, debPath.fileSystemRepresentation, 10240) != ARCHIVE_OK) {
        if (errorMessage) {
            *errorMessage = [NSString stringWithFormat:@"无法打开 .deb 文件：%s",
                             archive_error_string(ar) ?: "未知错误"];
        }
        archive_read_free(ar);
        return NO;
    }
    NSMutableData* dataTar = nil;
    struct archive_entry* entry = NULL;
    int r;
    while ((r = archive_read_next_header(ar, &entry)) == ARCHIVE_OK) {
        NSString* name = [NSString stringWithUTF8String:archive_entry_pathname(entry) ?: ""];
        NSString* base = name.lastPathComponent;
        if (![base hasPrefix:@"data.tar"]) {
            continue;
        }
        dataTar = [NSMutableData data];
        const void* buff = NULL;
        size_t size = 0;
        la_int64_t offset = 0;
        while ((r = archive_read_data_block(ar, &buff, &size, &offset)) == ARCHIVE_OK) {
            [dataTar appendBytes:buff length:size];
            if ((long long)dataTar.length > kDebMaxDataTarSize) {
                if (errorMessage) {
                    *errorMessage = @"插件包过大，已取消解包";
                }
                archive_read_close(ar);
                archive_read_free(ar);
                return NO;
            }
        }
        break;
    }
    archive_read_close(ar);
    archive_read_free(ar);
    if (dataTar == nil || dataTar.length == 0) {
        if (errorMessage) {
            *errorMessage = @"这不是有效的 .deb 插件包（包内没有 data.tar）";
        }
        return NO;
    }

    // 第二步：解 data.tar.*，只提取插件相关文件
    struct archive* tar = archive_read_new();
    archive_read_support_format_all(tar);
    archive_read_support_filter_all(tar);
    if (archive_read_open_memory(tar, dataTar.bytes, dataTar.length) != ARCHIVE_OK) {
        if (errorMessage) {
            *errorMessage = [NSString stringWithFormat:@"插件包解压失败：%s",
                             archive_error_string(tar) ?: "不支持的压缩格式"];
        }
        archive_read_free(tar);
        return NO;
    }
    NSMutableSet<NSString*>* names = [NSMutableSet set];
    long long totalWritten = 0;
    BOOL foundDylib = NO;
    NSString* failure = nil;
    while ((r = archive_read_next_header(tar, &entry)) == ARCHIVE_OK) {
        // 只写普通文件，目录/符号链接/硬链接一律跳过，防链接逃逸
        if (archive_entry_filetype(entry) != AE_IFREG) {
            continue;
        }
        NSString* path = [NSString stringWithUTF8String:archive_entry_pathname(entry) ?: ""];
        NSMutableArray<NSString*>* components = [NSMutableArray array];
        BOOL traversal = NO;
        for (NSString* comp in [path componentsSeparatedByString:@"/"]) {
            if (comp.length == 0 || [comp isEqualToString:@"."]) {
                continue;
            }
            if ([comp isEqualToString:@".."]) {
                traversal = YES;
                break;
            }
            [components addObject:comp];
        }
        if (traversal || components.count == 0) {
            continue;
        }
        NSString* relative = debDestinationRelativePath(components);
        if (relative == nil) {
            continue;
        }
        NSString* destPath = [stdDestDir stringByAppendingPathComponent:relative];
        // 重名冲突：同名已存在则覆盖（更新语义）；若只有 .disabled 版，
        // 写回 .disabled 保留禁用状态，避免出现两个同名条目
        if (![relative containsString:@"/"]) {
            NSString* disabledPath = [destPath stringByAppendingString:@".disabled"];
            if (![fm fileExistsAtPath:destPath] && [fm fileExistsAtPath:disabledPath]) {
                destPath = disabledPath;
            }
        }
        if (![destPath.stringByStandardizingPath hasPrefix:[stdDestDir stringByAppendingString:@"/"]]) {
            continue;
        }
        NSMutableData* fileData = [NSMutableData data];
        const void* buff = NULL;
        size_t size = 0;
        la_int64_t offset = 0;
        BOOL readFailed = NO;
        while ((r = archive_read_data_block(tar, &buff, &size, &offset)) == ARCHIVE_OK) {
            [fileData appendBytes:buff length:size];
            if ((long long)fileData.length > kDebMaxExtractedSize) {
                readFailed = YES;
                break;
            }
        }
        if (readFailed || r < ARCHIVE_WARN) {
            failure = @"插件包内容损坏或过大，解包中断";
            break;
        }
        totalWritten += fileData.length;
        if (totalWritten > kDebMaxExtractedSize) {
            failure = @"插件包解压后过大，已取消";
            break;
        }
        [fm createDirectoryAtPath:destPath.stringByDeletingLastPathComponent
            withIntermediateDirectories:YES attributes:nil error:nil];
        NSError* writeError = nil;
        if (![fileData writeToFile:destPath options:NSDataWritingAtomic error:&writeError]) {
            failure = [NSString stringWithFormat:@"写入插件文件失败：%@",
                       writeError.localizedDescription ?: relative];
            break;
        }
        NSString* topName = [relative componentsSeparatedByString:@"/"].firstObject;
        [names addObject:topName];
        if ([topName.pathExtension.lowercaseString isEqualToString:@"dylib"] ||
            [topName hasSuffix:@".framework"]) {
            foundDylib = YES;
        }
    }
    archive_read_close(tar);
    archive_read_free(tar);

    if (failure != nil) {
        if (errorMessage) {
            *errorMessage = failure;
        }
        return NO;
    }
    if (!foundDylib) {
        if (errorMessage) {
            *errorMessage = @"包内没有找到插件文件（DynamicLibraries 下无 .dylib），可能不是越狱插件包";
        }
        return NO;
    }
    [extractedNames addObjectsFromArray:[names.allObjects sortedArrayUsingSelector:@selector(compare:)]];
    return YES;
}
