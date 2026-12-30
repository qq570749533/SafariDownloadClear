#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

// Safari 下载清除：点「清除」删整个下载文件夹，左滑「删除」删对应文件。
// 原生行为只清列表不删文件，这里在原生动作前把文件真删掉。

static id SDCGetIvar(id obj, const char *name) {
    if (!obj) return nil;
    Ivar iv = class_getInstanceVariable([obj class], name);
    if (!iv) return nil;
    return object_getIvar(obj, iv);
}

static id SDCCall(id obj, SEL sel) {
    if (!obj || ![obj respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(obj, sel);
}

static void SDCDeleteURL(NSURL *url) {
    if (!url || !url.isFileURL) return;
    NSFileCoordinator *coord = [[NSFileCoordinator alloc] initWithFilePresenter:nil];
    NSError *err = nil;
    [coord coordinateWritingItemAtURL:url
                              options:NSFileCoordinatorWritingForDeleting
                                error:&err
                           byAccessor:^(NSURL *u) {
        [[NSFileManager defaultManager] removeItemAtURL:u error:nil];
    }];
    if (err) [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
}

// 删整个文件夹：先清内容，再删文件夹本身并重建空文件夹（下载位置不能没）
static void SDCDeleteFolder(NSURL *folder) {
    if (!folder || !folder.isFileURL) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:folder.path isDirectory:&isDir] || !isDir) return;
    for (NSString *name in [fm contentsOfDirectoryAtPath:folder.path error:nil] ?: @[]) {
        SDCDeleteURL([folder URLByAppendingPathComponent:name]);
    }
    SDCDeleteURL(folder);
    [fm createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:nil];
}

static NSURL *SDCDownloadFileURL(id download) {
    id url = SDCCall(download, @selector(completedFileURL));
    if ([url isKindOfClass:[NSURL class]]) return url;
    id path = SDCCall(download, @selector(fileDownloadPath));
    if ([path isKindOfClass:[NSString class]] && [(NSString *)path length])
        return [NSURL fileURLWithPath:path];
    return nil;
}

static void SDCDeleteDownloadFile(id download) {
    @try {
        NSURL *url = SDCDownloadFileURL(download);
        if (url) SDCDeleteURL(url);
        // 原生自带删盘方法，兜底清占位/残留
        if ([download respondsToSelector:@selector(removeFromDisk)])
            ((BOOL (*)(id, SEL))objc_msgSend)(download, @selector(removeFromDisk));
        if ([download respondsToSelector:@selector(removeDataAndPlaceholderFromDisk)])
            ((void (*)(id, SEL))objc_msgSend)(download, @selector(removeDataAndPlaceholderFromDisk));
    } @catch (__unused NSException *e) {}
}

static NSArray *SDCDownloads(id vc) {
    id arr = SDCGetIvar(vc, "_downloads");
    if ([arr isKindOfClass:[NSArray class]]) return [arr copy];
    return @[];
}

static void SDCClearAll(id vc) {
    @try {
        NSMutableSet<NSURL *> *folders = [NSMutableSet set];
        for (id download in SDCDownloads(vc)) {
            NSURL *url = SDCDownloadFileURL(download);
            if (url) [folders addObject:url.URLByDeletingLastPathComponent];
            SDCDeleteDownloadFile(download);
        }
        // 下载文件所在文件夹整个删掉
        for (NSURL *folder in folders) SDCDeleteFolder(folder);
        // 兜底：常见下载位置（iCloud / 本机），列表为空时也能清
        NSArray<NSString *> *known = @[
            @"/var/mobile/Library/Mobile Documents/com~apple~CloudDocs/Downloads",
            @"/var/mobile/Documents/Downloads",
            [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/Downloads"],
        ];
        for (NSString *path in known) SDCDeleteFolder([NSURL fileURLWithPath:path]);
    } @catch (__unused NSException *e) {}
}

static void (*orig_clearAll)(id, SEL);
static void hook_clearAll(id self, SEL _cmd) {
    SDCClearAll(self);
    if (orig_clearAll) orig_clearAll(self, _cmd);
}

static void (*orig_commit)(id, SEL, long long, id, id);
static void hook_commit(id self, SEL _cmd, long long style, id tableView, id indexPath) {
    @try {
        if (style == UITableViewCellEditingStyleDelete) {
            NSArray *downloads = SDCDownloads(self);
            NSInteger row = [(NSIndexPath *)indexPath row];
            if (row >= 0 && row < (NSInteger)downloads.count)
                SDCDeleteDownloadFile(downloads[row]);
        }
    } @catch (__unused NSException *e) {}
    if (orig_commit) orig_commit(self, _cmd, style, tableView, indexPath);
}

__attribute__((constructor)) static void SDCInit(void) {
    @autoreleasepool {
        Class cls = NSClassFromString(@"DownloadsViewController");
        if (!cls) return;
        Method m1 = class_getInstanceMethod(cls, @selector(_clearAllDownloads));
        if (m1) {
            orig_clearAll = (void (*)(id, SEL))method_getImplementation(m1);
            method_setImplementation(m1, (IMP)hook_clearAll);
        }
        Method m2 = class_getInstanceMethod(cls, @selector(tableView:commitEditingStyle:forRowAtIndexPath:));
        if (m2) {
            orig_commit = (void (*)(id, SEL, long long, id, id))method_getImplementation(m2);
            method_setImplementation(m2, (IMP)hook_commit);
        }
    }
}
