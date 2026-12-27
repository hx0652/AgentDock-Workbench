//
//  AgentDockWQ.h
//  AgentDock Workbench for iPhone
//
//  Thin Objective-C facade over the vendored WQ Files sandbox-escape core
//  (GPL-3.0-or-later, see Vendor/WQFiles). Swift only sees Foundation types.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// A snapshot of the two access routes. Building it may talk to siriactionsd
// over XPC once, so call it off the main thread.
@interface ADWQStatus : NSObject
// worse_query (needs iOS 26+ and an App Group entitlement).
@property (nonatomic) BOOL worseQuerySupportedOS;
@property (nonatomic) BOOL worseQueryAvailable;
// hotd0g (works on iOS 15+, patched worse_query builds fall back to it).
@property (nonatomic) BOOL hotdogConnected;
@property (nonatomic, copy) NSString *hotdogStatus;
// 0 missing, 1 unchecked, 2 ready (see WQHotdogCarrierState).
@property (nonatomic) NSInteger carrierState;
// nil when the signature carries no App Group entitlement.
@property (nonatomic, copy, nullable) NSString *appGroup;
@property (nonatomic, copy) NSString *routeDescription;
@end

@interface AgentDockWQ : NSObject

+ (ADWQStatus *)status;

// Holds a sandbox extension for path (via the automatic route). YES when the
// path can now be opened by this process.
+ (BOOL)grantPath:(NSString *)path;

// Asks for access and lists the directory. Keys: ok (NSNumber), count
// (NSNumber), error (NSString, only on failure).
+ (NSDictionary<NSString *, id> *)probeDirectory:(NSString *)path;

// LaunchServices container list. Keys: apps (array of dictionaries with
// bundle_id, name, kind, path) and error (NSString, only on failure).
+ (NSDictionary<NSString *, id> *)installedContainers;

// hotd0g carrier on iOS 18+: remember a folder the system picker returned
// (any folder under On My iPhone works).
+ (BOOL)setCarrierURL:(NSURL *)url;
+ (void)resetHotdog;

// "worse_query" or "hotd0g" (cheap; no XPC).
+ (NSString *)routeDescription;

// What the signature actually carries (for diagnostics): application_identifier
// (NSString), bundle_identifier (NSString), get_task_allow / has_siri (NSNumber).
// hotd0g's Shortcuts XPC connection needs the application-identifier's bundle
// part to match the installed bundle id; a mismatch shows up as XPC 4097.
+ (NSDictionary<NSString *, id> *)signatureInfo;

// Recent WQ log lines for display / diagnostics.
+ (NSString *)logText;

@end

NS_ASSUME_NONNULL_END
