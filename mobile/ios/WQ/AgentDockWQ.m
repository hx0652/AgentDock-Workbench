//
//  AgentDockWQ.m
//  AgentDock Workbench for iPhone
//

#import "AgentDockWQ.h"
#import "WQAccess.h"
#import "WQHotdog.h"
#import "WQLaunchServices.h"
#include <sys/stat.h>
#include <string.h>

typedef struct __SecTask *ADSecTaskRef;
extern ADSecTaskRef SecTaskCreateFromSelf(CFAllocatorRef allocator);
extern CFTypeRef SecTaskCopyValueForEntitlement(ADSecTaskRef task, CFStringRef entitlement, CFErrorRef *error);

@implementation ADWQStatus
@end

@implementation AgentDockWQ

+ (ADWQStatus *)status
{
    ADWQStatus *status = [ADWQStatus new];
    status.worseQuerySupportedOS = wq_worse_query_supported_os();
    status.worseQueryAvailable = wq_worse_query_available();
    status.hotdogConnected = wq_hotdog_available();
    status.hotdogStatus = wq_hotdog_status() ?: @"";
    status.carrierState = (NSInteger)wq_hotdog_carrier_state();
    status.appGroup = wq_app_group();
    status.routeDescription = [self routeDescription];
    return status;
}

+ (BOOL)grantPath:(NSString *)path
{
    if (![path isKindOfClass:NSString.class] || !path.length) return NO;
    // wq_grant keeps the consumed handle in its own cache for the process
    // lifetime (bounded); releasing happens through wq_set_access_route only.
    return wq_grant(path);
}

+ (NSDictionary<NSString *, id> *)probeDirectory:(NSString *)path
{
    if (![path isKindOfClass:NSString.class] || !path.length) {
        return @{@"ok": @NO, @"count": @0, @"error": @"路径为空"};
    }
    NSString *error = nil;
    NSArray<NSString *> *items = wq_list(path, &error);
    if (!items) {
        return @{@"ok": @NO, @"count": @0, @"error": error ?: @"无法列出目录",
                 @"route": [self routeDescription],
                 @"carrier": @((NSInteger)wq_hotdog_carrier_state()),
                 @"hotdog_status": wq_hotdog_status() ?: @"",
                 @"app_group": wq_app_group() ?: @""};
    }
    NSInteger count = (NSInteger)items.count;
    return @{@"ok": @YES, @"count": @(count)};
}

// WQFiles 在 worse_query 可用时不会自己去列 InternalDaemon 找 LaunchServices 数据库，
// 它假定上层的全盘 inode 扫描（WQApps.m）已经把数据库路径记进 NSUserDefaults。
// 我们的集成没有带那套扫描，所以这里利用已有的 Containers 授权直接列 lsd 的 Caches，
// 找出最新的 com.apple.LaunchServices-*.csstore，交给 wq_ls_container_paths 解析并记住。
static NSString *ADWQLaunchServicesStoreHint(void)
{
    NSArray<NSString *> *daemons = wq_list(@"/private/var/mobile/Containers/Data/InternalDaemon", NULL);
    if (!daemons.count) return nil;
    NSString *best = nil;
    struct stat bestStat;
    memset(&bestStat, 0, sizeof(bestStat));
    for (NSString *daemon in daemons) {
        if (![daemon isKindOfClass:NSString.class] || !daemon.length) continue;
        NSString *caches = [NSString stringWithFormat:
            @"/private/var/mobile/Containers/Data/InternalDaemon/%@/Library/Caches", daemon];
        for (NSString *name in wq_list(caches, NULL)) {
            if (![name isKindOfClass:NSString.class]) continue;
            if (![name hasPrefix:@"com.apple.LaunchServices-"] || ![name hasSuffix:@".csstore"]) continue;
            NSString *path = [caches stringByAppendingPathComponent:name];
            struct stat st;
            if (!wq_stat(path, &st) || !S_ISREG(st.st_mode) || st.st_size < 0x1000) continue;
            if (!best ||
                st.st_mtimespec.tv_sec > bestStat.st_mtimespec.tv_sec ||
                (st.st_mtimespec.tv_sec == bestStat.st_mtimespec.tv_sec &&
                 st.st_mtimespec.tv_nsec > bestStat.st_mtimespec.tv_nsec)) {
                best = path;
                bestStat = st;
            }
        }
    }
    return best;
}

// 容器列表排序：具体 App → 扩展 → App Group → 其他。
static NSInteger ADWQContainerKindRank(NSString *kind)
{
    if ([kind isEqualToString:@"app"]) return 0;
    if ([kind isEqualToString:@"extension"]) return 1;
    if ([kind isEqualToString:@"group"]) return 2;
    return 3;
}

+ (NSDictionary<NSString *, id> *)installedContainers
{
    @try {
        NSString *hint = ADWQLaunchServicesStoreHint();
        if (hint.length) {
            // 清掉「一天内不再查找」的失败缓存，并直接把找到的数据库解析、记住。
            wq_display_names_reset_miss();
            (void)wq_ls_container_paths(hint);
        }
        wq_load_display_names();
        NSArray<NSString *> *paths = wq_ls_container_paths(hint.length ? hint : nil);
        if (!paths) {
            return @{@"apps": @[], @"error": @"无法读取 LaunchServices 应用数据库"};
        }
        NSMutableArray<NSDictionary<NSString *, NSString *> *> *apps = [NSMutableArray array];
        NSMutableSet<NSString *> *seen = [NSMutableSet set];
        for (NSString *path in paths) {
            if (![path isKindOfClass:NSString.class] || !path.length) continue;
            if ([seen containsObject:path]) continue;
            [seen addObject:path];
            NSString *kind = @"other";
            if ([path containsString:@"/Containers/Data/Application/"]) kind = @"app";
            else if ([path containsString:@"/Containers/Data/PluginKitPlugin/"]) kind = @"extension";
            else if ([path containsString:@"/Containers/Shared/AppGroup/"]) kind = @"group";
            NSString *bundleID = @"";
            NSString *name = @"";
            if ([kind isEqualToString:@"group"]) {
                // App Group 没有单一所属 App，用 group id 标识。
                bundleID = wq_group_id_for_container(path) ?: @"";
                name = bundleID;
            } else {
                bundleID = wq_bundle_id_for_container(path) ?: @"";
                if (bundleID.length) name = wq_display_name(bundleID) ?: bundleID;
            }
            [apps addObject:@{@"bundle_id": bundleID,
                              @"name": name,
                              @"kind": kind,
                              @"path": path}];
        }
        [apps sortUsingComparator:^NSComparisonResult(NSDictionary<NSString *, NSString *> *a, NSDictionary<NSString *, NSString *> *b) {
            NSInteger ra = ADWQContainerKindRank(a[@"kind"] ?: @"");
            NSInteger rb = ADWQContainerKindRank(b[@"kind"] ?: @"");
            if (ra != rb) return ra < rb ? NSOrderedAscending : NSOrderedDescending;
            NSString *aName = a[@"name"];
            NSString *bName = b[@"name"];
            NSString *na = aName.length ? aName : a[@"bundle_id"];
            NSString *nb = bName.length ? bName : b[@"bundle_id"];
            NSComparisonResult order = [(na ?: @"") localizedCaseInsensitiveCompare:(nb ?: @"")];
            if (order != NSOrderedSame) return order;
            return [(a[@"path"] ?: @"") compare:(b[@"path"] ?: @"")];
        }];
        return @{@"apps": apps};
    } @catch (NSException *exception) {
        return @{@"apps": @[], @"error": exception.reason ?: @"读取应用列表失败"};
    }
}

+ (BOOL)setCarrierURL:(NSURL *)url
{
    if (!url.isFileURL) return NO;
    return wq_hotdog_set_carrier_url(url);
}

+ (void)resetHotdog
{
    wq_hotdog_reset();
}

+ (NSString *)routeDescription
{
    return wq_worse_query_available() ? @"worse_query" : @"hotd0g";
}

+ (NSDictionary<NSString *, id> *)signatureInfo
{
    NSMutableDictionary<NSString *, id> *info = [NSMutableDictionary dictionary];
    info[@"bundle_identifier"] = NSBundle.mainBundle.bundleIdentifier ?: @"";
    ADSecTaskRef task = SecTaskCreateFromSelf(kCFAllocatorDefault);
    if (!task) return info;
    CFTypeRef appID = SecTaskCopyValueForEntitlement(task, CFSTR("application-identifier"), NULL);
    if (appID) {
        if (CFGetTypeID(appID) == CFStringGetTypeID()) {
            info[@"application_identifier"] = (__bridge_transfer NSString *)appID;
        } else {
            CFRelease(appID);
        }
    }
    CFTypeRef taskAllow = SecTaskCopyValueForEntitlement(task, CFSTR("get-task-allow"), NULL);
    if (taskAllow) {
        if (CFGetTypeID(taskAllow) == CFBooleanGetTypeID()) {
            info[@"get_task_allow"] = @(CFBooleanGetValue((CFBooleanRef)taskAllow));
        }
        CFRelease(taskAllow);
    }
    CFTypeRef siri = SecTaskCopyValueForEntitlement(task, CFSTR("com.apple.developer.siri"), NULL);
    if (siri) {
        info[@"has_siri"] = @YES;
        CFRelease(siri);
    }
    CFRelease(task);
    return info;
}

+ (NSString *)logText
{
    return wq_log_text() ?: @"";
}

@end
