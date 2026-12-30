#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

// Safari 下载清除 1.4
// 修复5(1.3仍没删掉文件夹): Safari安全作用域书签只授权下载文件夹内部,
//   删文件夹本身需要父目录(CloudDocs根/FileProvider存储)写权限,Safari沙盒没有,
//   所以文件能删、空文件夹删不掉。1.4同dylib注入SpringBoard,Safari点清除发
//   Darwin通知,SpringBoard侧(可访问mobile目录)删整个下载文件夹并多轮重试。
// 修复4(1.2清除没删掉文件夹): 原生清除与删文件夹竞态,原生清完会把下载文件夹重建回来,
//   1.2只在1秒后重试一次且文件夹里有残留文件就不删, plain路径删失败还静默吞错。
//   1.3: 先抓列表/文件夹 -> 先执行原生清除 -> 延迟删文件和整个文件夹 ->
//   2/5/10秒多轮重试(空或只剩垃圾文件都删),安全作用域全程持有,删失败打日志。
// 修复3: 清除删整个下载文件夹且不重建;解析书签/真实路径,文件协调器整删
// 修复1: tableView:commitEditingStyle:forRowAtIndexPath: 参数顺序(tableView在前,style在后),1.0写反闪退
// 修复2: 清除按钮不依赖猜测的私有方法名,viewWillAppear时接管右上角按钮;删文件放后台不卡界面

static id SDCCall(id obj, SEL sel) {
    if (!obj || ![obj respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(obj, sel);
}

static void SDCDeleteURL(NSURL *url) {
    if (!url || !url.isFileURL) return;
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSError *err = nil;
    [[NSFileManager defaultManager] removeItemAtURL:url error:&err];
    if (err) NSLog(@"[SDC] delete file %@ failed: %@", url.path, err);
    if (scoped) [url stopAccessingSecurityScopedResource];
}

static BOOL SDCIsSafeFolder(NSURL *folder) {
    if (!folder || !folder.isFileURL) return NO;
    NSString *path = folder.path.stringByStandardizingPath;
    NSString *last = path.lastPathComponent.lowercaseString;
    BOOL namedDownloads = [last isEqualToString:@"downloads"] || [last isEqualToString:@"下载"];
    if (path.pathComponents.count < (namedDownloads ? 4 : 5)) return NO;
    for (NSString *root in @[@"/", @"/var/mobile", @"/var/mobile/Documents",
                             @"/var/mobile/Library/Mobile Documents/com~apple~CloudDocs",
                             NSHomeDirectory(),
                             [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"]])
        if ([path isEqualToString:root.stringByStandardizingPath]) return NO;
    return YES;
}

static BOOL SDCCoordinatedDelete(NSURL *url) {
    if (!url) return NO;
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:url.path]) return YES;
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSError *err = nil;
    NSFileCoordinator *coord = [[NSFileCoordinator alloc] initWithFilePresenter:nil];
    [coord coordinateWritingItemAtURL:url options:NSFileCoordinatorWritingForDeleting
                                error:&err byAccessor:^(NSURL *newURL) {
        NSError *rmErr = nil;
        [fm removeItemAtURL:newURL error:&rmErr];
        if (rmErr) NSLog(@"[SDC] coordinated remove %@ failed: %@", newURL.path, rmErr);
    }];
    if (err) NSLog(@"[SDC] coordinate delete %@ failed: %@", url.path, err);
    if ([fm fileExistsAtPath:url.path]) {
        NSError *rmErr = nil;
        [fm removeItemAtURL:url error:&rmErr];
        if (rmErr) NSLog(@"[SDC] direct remove %@ failed: %@", url.path, rmErr);
    }
    if ([fm fileExistsAtPath:url.path]) {
        // iCloud/FileProvider文件夹有时只能移入废纸篓才从文件App消失
        NSError *trashErr = nil;
        [fm trashItemAtURL:url resultingItemURL:nil error:&trashErr];
        if (trashErr) NSLog(@"[SDC] trash %@ failed: %@", url.path, trashErr);
    }
    BOOL gone = ![fm fileExistsAtPath:url.path];
    NSLog(@"[SDC] delete %@ -> %@", url.path, gone ? @"gone" : @"STILL EXISTS");
    if (scoped) [url stopAccessingSecurityScopedResource];
    return gone;
}

static BOOL SDCIsJunkName(NSString *name) {
    NSString *lower = name.lowercaseString;
    return [lower isEqualToString:@".ds_store"] || [lower isEqualToString:@".localized"] ||
           [lower isEqualToString:@"downloads.plist"] || [lower hasSuffix:@".icloud"];
}

// 删整个文件夹,不重建。安全作用域全程持有到文件夹本身删完。
static BOOL SDCDeleteFolder(NSURL *folder) {
    if (!SDCIsSafeFolder(folder)) {
        NSLog(@"[SDC] skip unsafe folder %@", folder.path);
        return NO;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:folder.path isDirectory:&isDir]) return YES;
    if (!isDir) return SDCCoordinatedDelete(folder);
    BOOL scoped = [folder startAccessingSecurityScopedResource];
    for (NSString *name in [fm contentsOfDirectoryAtPath:folder.path error:nil] ?: @[])
        SDCCoordinatedDelete([folder URLByAppendingPathComponent:name]);
    BOOL gone = SDCCoordinatedDelete(folder);
    if (scoped) [folder stopAccessingSecurityScopedResource];
    return gone;
}

// 原生清除/FileProvider会把空下载文件夹重建回来,多轮重试:空或只剩垃圾文件都整删
static void SDCScheduleFolderRetries(NSSet<NSURL *> *folders) {
    for (NSNumber *delay in @[@2.0, @5.0, @10.0]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSFileManager *fm = [NSFileManager defaultManager];
            for (NSURL *folder in folders) {
                BOOL isDir = NO;
                if (![fm fileExistsAtPath:folder.path isDirectory:&isDir] || !isDir) continue;
                NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:folder.path error:nil];
                BOOL onlyJunk = YES;
                for (NSString *name in names ?: @[])
                    if (!SDCIsJunkName(name)) { onlyJunk = NO; break; }
                if (onlyJunk) {
                    NSLog(@"[SDC] retry delete recreated folder %@", folder.path);
                    SDCDeleteFolder(folder);
                }
            }
        });
    }
}

static NSURL *SDCResolveBookmark(NSData *data) {
    if (![data isKindOfClass:[NSData class]] || !data.length) return nil;
    BOOL stale = NO; NSError *err = nil;
    NSURL *url = [NSURL URLByResolvingBookmarkData:data
                                           options:NSURLBookmarkResolutionWithoutUI
                                     relativeToURL:nil bookmarkDataIsStale:&stale error:&err];
    return (url && url.isFileURL) ? url : nil;
}

// 递归收集书签/路径指向的文件夹(偏好设置与Downloads.plist里存着真实下载位置)
static void SDCCollectFolders(id obj, NSMutableSet<NSURL *> *out, int depth) {
    if (!obj || depth > 6) return;
    if ([obj isKindOfClass:[NSData class]]) {
        NSURL *url = SDCResolveBookmark(obj);
        if (url) {
            BOOL isDir = NO;
            if ([[NSFileManager defaultManager] fileExistsAtPath:url.path isDirectory:&isDir] && isDir)
                [out addObject:url];
            else if (url.pathExtension.length)
                [out addObject:url.URLByDeletingLastPathComponent];
        }
    } else if ([obj isKindOfClass:[NSDictionary class]]) {
        for (id v in [(NSDictionary *)obj allValues]) SDCCollectFolders(v, out, depth + 1);
    } else if ([obj isKindOfClass:[NSArray class]]) {
        for (id v in (NSArray *)obj) SDCCollectFolders(v, out, depth + 1);
    } else if ([obj isKindOfClass:[NSString class]]) {
        NSString *str = obj;
        if ([str hasPrefix:@"/"] && [str.lowercaseString containsString:@"download"]) {
            BOOL isDir = NO;
            if ([[NSFileManager defaultManager] fileExistsAtPath:str isDirectory:&isDir])
                [out addObject:[NSURL fileURLWithPath:isDir ? str : str.stringByDeletingLastPathComponent]];
        }
    }
}

static NSSet<NSURL *> *SDCRealDownloadFolders(void) {
    NSMutableSet<NSURL *> *out = [NSMutableSet set];
    @try {
        // Safari偏好里的下载位置书签(自定义位置也在这);书签解析出的URL带安全作用域
        NSDictionary *prefs = [[NSUserDefaults standardUserDefaults] dictionaryRepresentation];
        for (NSString *key in prefs) {
            if ([key.lowercaseString containsString:@"download"])
                SDCCollectFolders(prefs[key], out, 0);
            else if ([prefs[key] isKindOfClass:[NSData class]]) {
                NSURL *url = SDCResolveBookmark(prefs[key]);
                NSString *last = url.path.lastPathComponent.lowercaseString;
                if ([last isEqualToString:@"downloads"] || [last isEqualToString:@"下载"])
                    [out addObject:url];
            }
        }
        // Downloads.plist里的BookmarkData/Path
        for (NSString *rel in @[@"Library/Safari/Downloads/Downloads.plist",
                                @"Library/Safari/Downloads.plist"]) {
            NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:rel];
            id plist = [NSDictionary dictionaryWithContentsOfFile:path]
                    ?: [NSArray arrayWithContentsOfFile:path];
            if (plist) SDCCollectFolders(plist, out, 0);
        }
        // 默认位置:iCloud下载文件夹( ubiquity容器URL + 写死路径都试 )
        NSURL *ubiquity = [[NSFileManager defaultManager] URLForUbiquityContainerIdentifier:nil];
        if (ubiquity) [out addObject:[ubiquity URLByAppendingPathComponent:@"Downloads"]];
        [out addObject:[NSURL fileURLWithPath:
            @"/var/mobile/Library/Mobile Documents/com~apple~CloudDocs/Downloads"]];
        // 本机下载文件夹在FileProvider本地存储的AppGroup容器里
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *groups = @"/var/mobile/Containers/Shared/AppGroup";
        for (NSString *uuid in [fm contentsOfDirectoryAtPath:groups error:nil] ?: @[]) {
            for (NSString *rel in @[@"File Provider Storage/Downloads", @"Downloads"]) {
                NSString *path = [[groups stringByAppendingPathComponent:uuid]
                                  stringByAppendingPathComponent:rel];
                BOOL isDir = NO;
                if ([fm fileExistsAtPath:path isDirectory:&isDir] && isDir)
                    [out addObject:[NSURL fileURLWithPath:path]];
            }
        }
    } @catch (__unused NSException *e) {}
    return out;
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

// 原生清除会清列表并可能重建文件夹:先抓快照,原生执行完再延迟删,避免竞态被重建覆盖
static NSDictionary *SDCCaptureClear(id vc) {
    NSArray *downloads = SDCDownloads(vc);
    NSMutableSet<NSURL *> *folders = [NSMutableSet setWithSet:SDCRealDownloadFolders()];
    for (id download in downloads) {
        NSURL *url = SDCDownloadFileURL(download);
        if (url) [folders addObject:url.URLByDeletingLastPathComponent];
        for (NSString *name in @[@"bookmarkData", @"destinationBookmarkData", @"fileBookmarkData"]) {
            NSURL *resolved = SDCResolveBookmark(SDCCall(download, NSSelectorFromString(name)));
            if (resolved) [folders addObject:resolved.URLByDeletingLastPathComponent];
        }
    }
    NSLog(@"[SDC] capture %lu downloads, folders: %@",
          (unsigned long)downloads.count, folders);
    return @{@"downloads": downloads, @"folders": [folders copy]};
}

static void SDCPerformClear(NSDictionary *capture) {
    NSArray *downloads = capture[@"downloads"];
    NSSet<NSURL *> *folders = capture[@"folders"];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @try {
            for (id download in downloads) SDCDeleteDownloadFile(download);
            for (NSURL *folder in folders) SDCDeleteFolder(folder);
            SDCScheduleFolderRetries(folders);
            // 删文件夹本身需父目录权限,Safari沙盒没有,通知SpringBoard侧删
            CFNotificationCenterPostNotification(
                CFNotificationCenterGetDarwinNotifyCenter(),
                CFSTR("com.safaridownloadclear.clearFolders"), NULL, NULL, YES);
        } @catch (NSException *e) {
            NSLog(@"[SDC] perform clear exception: %@", e);
        }
    });
}

// 清除按钮接管:保存原target/action,先抓快照并执行原清除,再删文件和整个文件夹
static const void *kOrigTarget = &kOrigTarget;
static const void *kOrigAction = &kOrigAction;
static void SDCClearTapped(id self, SEL _cmd, id sender) {
    NSDictionary *capture = SDCCaptureClear(self);
    id target = objc_getAssociatedObject(self, kOrigTarget);
    NSString *actionName = objc_getAssociatedObject(self, kOrigAction);
    if (target && actionName) {
        SEL action = NSSelectorFromString(actionName);
        if ([target respondsToSelector:action])
            ((void (*)(id, SEL, id))objc_msgSend)(target, action, sender);
    }
    SDCPerformClear(capture);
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
    NSDictionary *capture = SDCCaptureClear(self);
    if (orig_clearAll) orig_clearAll(self, _cmd);
    SDCPerformClear(capture);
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

// SpringBoard侧:收到通知后删整个下载文件夹(此处有mobile目录访问权)
static void SDCSpringBoardClearFolders(void) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @try {
            NSSet<NSURL *> *folders = SDCRealDownloadFolders();
            NSLog(@"[SDC] springboard delete folders: %@", folders);
            for (NSURL *folder in folders) SDCDeleteFolder(folder);
            SDCScheduleFolderRetries(folders);
            // 文件夹被FileProvider重建时再补删两轮
            for (NSNumber *delay in @[@15.0, @30.0]) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                               dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    NSFileManager *fm = [NSFileManager defaultManager];
                    for (NSURL *folder in folders) {
                        BOOL isDir = NO;
                        if (![fm fileExistsAtPath:folder.path isDirectory:&isDir] || !isDir) continue;
                        NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:folder.path error:nil];
                        BOOL onlyJunk = YES;
                        for (NSString *name in names ?: @[])
                            if (!SDCIsJunkName(name)) { onlyJunk = NO; break; }
                        if (onlyJunk) SDCDeleteFolder(folder);
                    }
                });
            }
        } @catch (NSException *e) {
            NSLog(@"[SDC] springboard clear exception: %@", e);
        }
    });
}

static void SDCDarwinCallback(CFNotificationCenterRef center, void *observer,
                              CFNotificationName name, const void *object,
                              CFDictionaryRef userInfo) {
    SDCSpringBoardClearFolders();
}

__attribute__((constructor)) static void SDCInit(void) {
    @autoreleasepool {
        NSString *bundleID = [NSBundle mainBundle].bundleIdentifier;
        if ([bundleID isEqualToString:@"com.apple.springboard"]) {
            CFNotificationCenterAddObserver(
                CFNotificationCenterGetDarwinNotifyCenter(), NULL, SDCDarwinCallback,
                CFSTR("com.safaridownloadclear.clearFolders"), NULL,
                CFNotificationSuspensionBehaviorDeliverImmediately);
            return;
        }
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
