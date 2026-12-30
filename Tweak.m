#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

// Safari 下载清除 1.1
// 修复1: tableView:commitEditingStyle:forRowAtIndexPath: 参数顺序(tableView在前,style在后),1.0写反闪退
// 修复2: 清除按钮不依赖猜测的私有方法名,viewWillAppear时接管右上角按钮;删文件放后台不卡界面

static id SDCCall(id obj, SEL sel) {
    if (!obj || ![obj respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(obj, sel);
}

static void SDCDeleteURL(NSURL *url) {
    if (!url || !url.isFileURL) return;
    BOOL scoped = [url startAccessingSecurityScopedResource];
    [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
    if (scoped) [url stopAccessingSecurityScopedResource];
}

static void SDCDeleteFolder(NSURL *folder) {
    if (!folder || !folder.isFileURL) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:folder.path isDirectory:&isDir] || !isDir) return;
    BOOL scoped = [folder startAccessingSecurityScopedResource];
    for (NSString *name in [fm contentsOfDirectoryAtPath:folder.path error:nil] ?: @[])
        SDCDeleteURL([folder URLByAppendingPathComponent:name]);
    [fm removeItemAtURL:folder error:nil];
    [fm createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:nil];
    if (scoped) [folder stopAccessingSecurityScopedResource];
}

static NSURL *SDCDownloadFileURL(id download) {
    for (NSString *name in @[@"completedFileURL", @"fileURL", @"destinationURL", @"url"]) {
        id url = SDCCall(download, NSSelectorFromString(name));
        if ([url isKindOfClass:[NSURL class]] && [(NSURL *)url isFileURL]) return url;
    }
    for (NSString *name in @[@"fileDownloadPath", @"downloadPath", @"path"]) {
        id path = SDCCall(download, NSSelectorFromString(name));
        if ([path isKindOfClass:[NSString class]] && [(NSString *)path length])
            return [NSURL fileURLWithPath:path];
    }
    return nil;
}

static void SDCDeleteDownloadFile(id download) {
    @try {
        NSURL *url = SDCDownloadFileURL(download);
        if (url) SDCDeleteURL(url);
        if ([download respondsToSelector:@selector(removeFromDisk)])
            ((BOOL (*)(id, SEL))objc_msgSend)(download, @selector(removeFromDisk));
        if ([download respondsToSelector:@selector(removeDataAndPlaceholderFromDisk)])
            ((void (*)(id, SEL))objc_msgSend)(download, @selector(removeDataAndPlaceholderFromDisk));
    } @catch (__unused NSException *e) {}
}

// 不猜ivar名:遍历所有NSArray ivar,元素能给出文件URL的那个就是下载列表
static NSArray *SDCDownloads(id vc) {
    @try {
        unsigned int count = 0;
        Ivar *ivars = class_copyIvarList([vc class], &count);
        NSArray *best = nil;
        for (unsigned int i = 0; i < count; i++) {
            const char *type = ivar_getTypeEncoding(ivars[i]);
            if (!type || type[0] != '@') continue;
            id val = object_getIvar(vc, ivars[i]);
            if (![val isKindOfClass:[NSArray class]] || ![val count]) continue;
            if (SDCDownloadFileURL([val firstObject])) { best = [val copy]; break; }
            if (!best) best = [val copy];
        }
        if (ivars) free(ivars);
        if (best) return best;
        for (NSString *name in @[@"downloads", @"downloadItems", @"items"]) {
            id arr = SDCCall(vc, NSSelectorFromString(name));
            if ([arr isKindOfClass:[NSArray class]]) return [arr copy];
        }
    } @catch (__unused NSException *e) {}
    return @[];
}

static void SDCClearAll(id vc) {
    NSArray *downloads = SDCDownloads(vc);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @try {
            NSMutableSet<NSURL *> *folders = [NSMutableSet set];
            for (id download in downloads) {
                NSURL *url = SDCDownloadFileURL(download);
                if (url) [folders addObject:url.URLByDeletingLastPathComponent];
                SDCDeleteDownloadFile(download);
            }
            for (NSURL *folder in folders) SDCDeleteFolder(folder);
            for (NSString *path in @[
                @"/var/mobile/Library/Mobile Documents/com~apple~CloudDocs/Downloads",
                @"/var/mobile/Documents/Downloads",
                [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/Downloads"],
            ]) SDCDeleteFolder([NSURL fileURLWithPath:path]);
        } @catch (__unused NSException *e) {}
    });
}

// 清除按钮接管:保存原target/action,先删文件再执行原清除列表
static const void *kOrigTarget = &kOrigTarget;
static const void *kOrigAction = &kOrigAction;
static void SDCClearTapped(id self, SEL _cmd, id sender) {
    SDCClearAll(self);
    id target = objc_getAssociatedObject(self, kOrigTarget);
    NSString *actionName = objc_getAssociatedObject(self, kOrigAction);
    if (target && actionName) {
        SEL action = NSSelectorFromString(actionName);
        if ([target respondsToSelector:action])
            ((void (*)(id, SEL, id))objc_msgSend)(target, action, sender);
    }
}

static void (*orig_viewWillAppear)(id, SEL, BOOL);
static void hook_viewWillAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_viewWillAppear) orig_viewWillAppear(self, _cmd, animated);
    @try {
        UINavigationItem *item = [(UIViewController *)self navigationItem];
        UIBarButtonItem *btn = item.rightBarButtonItem;
        if (btn && btn.action != @selector(sdc_clearTapped:)) {
            if (btn.target && btn.action) {
                objc_setAssociatedObject(self, kOrigTarget, btn.target, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                objc_setAssociatedObject(self, kOrigAction, NSStringFromSelector(btn.action), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            btn.target = self;
            btn.action = @selector(sdc_clearTapped:);
            btn.enabled = YES;
        }
    } @catch (__unused NSException *e) {}
}

static void (*orig_clearAll)(id, SEL);
static void hook_clearAll(id self, SEL _cmd) {
    SDCClearAll(self);
    if (orig_clearAll) orig_clearAll(self, _cmd);
}

// 正确顺序:tableView, style, indexPath
static void (*orig_commit)(id, SEL, id, long long, id);
static void hook_commit(id self, SEL _cmd, id tableView, long long style, id indexPath) {
    @try {
        if (style == UITableViewCellEditingStyleDelete) {
            NSArray *downloads = SDCDownloads(self);
            NSInteger row = [(NSIndexPath *)indexPath row];
            if (row >= 0 && row < (NSInteger)downloads.count) {
                id download = downloads[row];
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    SDCDeleteDownloadFile(download);
                });
            }
        }
    } @catch (__unused NSException *e) {}
    if (orig_commit) orig_commit(self, _cmd, tableView, style, indexPath);
}

__attribute__((constructor)) static void SDCInit(void) {
    @autoreleasepool {
        Class cls = NSClassFromString(@"DownloadsViewController");
        if (!cls) return;
        class_addMethod(cls, @selector(sdc_clearTapped:), (IMP)SDCClearTapped, "v@:@");
        Method m0 = class_getInstanceMethod(cls, @selector(viewWillAppear:));
        if (m0) {
            orig_viewWillAppear = (void (*)(id, SEL, BOOL))method_getImplementation(m0);
            method_setImplementation(m0, (IMP)hook_viewWillAppear);
        }
        Method m1 = class_getInstanceMethod(cls, @selector(_clearAllDownloads));
        if (m1) {
            orig_clearAll = (void (*)(id, SEL))method_getImplementation(m1);
            method_setImplementation(m1, (IMP)hook_clearAll);
        }
        Method m2 = class_getInstanceMethod(cls, @selector(tableView:commitEditingStyle:forRowAtIndexPath:));
        if (m2) {
            orig_commit = (void (*)(id, SEL, id, long long, id))method_getImplementation(m2);
            method_setImplementation(m2, (IMP)hook_commit);
        }
    }
}
