//
//  AgentDockWQ.m
//  AgentDock Workbench for iPhone
//

#import "AgentDockWQ.h"
#import "WQAccess.h"
#import "WQHotdog.h"
#import "WQLaunchServices.h"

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

+ (NSDictionary<NSString *, id> *)installedContainers
{
    @try {
        wq_load_display_names();
        NSArray<NSString *> *paths = wq_ls_container_paths(nil);
        if (!paths) {
            return @{@"apps": @[], @"error": @"无法读取 LaunchServices 应用数据库"};
        }
        NSMutableArray<NSDictionary<NSString *, NSString *> *> *apps = [NSMutableArray array];
        NSMutableSet<NSString *> *seen = [NSMutableSet set];
        for (NSString *path in paths) {
            if (![path isKindOfClass:NSString.class] || !path.length) continue;
            if ([seen containsObject:path]) continue;
            [seen addObject:path];
            NSString *bundleID = wq_bundle_id_for_container(path) ?: @"";
            NSString *name = bundleID.length ? (wq_display_name(bundleID) ?: bundleID) : @"";
            NSString *kind = @"other";
            if ([path containsString:@"/Containers/Data/Application/"]) kind = @"app";
            else if ([path containsString:@"/Containers/Data/PluginKitPlugin/"]) kind = @"extension";
            else if ([path containsString:@"/Containers/Shared/AppGroup/"]) kind = @"group";
            [apps addObject:@{@"bundle_id": bundleID,
                              @"name": name,
                              @"kind": kind,
                              @"path": path}];
        }
        [apps sortUsingComparator:^NSComparisonResult(NSDictionary<NSString *, NSString *> *a, NSDictionary<NSString *, NSString *> *b) {
            NSString *aName = a[@"name"];
            NSString *bName = b[@"name"];
            NSString *na = aName.length ? aName : a[@"bundle_id"];
            NSString *nb = bName.length ? bName : b[@"bundle_id"];
            NSComparisonResult order = [(na ?: @"") localizedCaseInsensitiveCompare:(nb ?: @"")];
            if (order != NSOrderedSame) return order;
            return [(a[@"bundle_id"] ?: @"") compare:(b[@"bundle_id"] ?: @"")];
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
