//
//  POHostDiagnostics.mm
//  PullOverX
//

#import "POHostDiagnostics.h"

#import "POLog.h"
#import "POApplicationHelper.h"

#import <dlfcn.h>
#import <mach-o/dyld.h>
#import <objc/message.h>
#import <objc/runtime.h>

NSString * const kPODiagnosticBuild = @"2.0.1+diag.1";

static const NSTimeInterval kPODiagnosticWatchDuration = 25;
static const NSUInteger kPODiagnosticSettingsLogLimit = 200;

static id PODiagObject(id object, SEL selector) {
    if (!object || ![object respondsToSelector:selector]) {
        return nil;
    }
    @try {
        return ((id (*)(id, SEL))objc_msgSend)(object, selector);
    } @catch (NSException *exception) {
        return nil;
    }
}

static NSInteger PODiagInteger(id object, SEL selector) {
    if (!object || ![object respondsToSelector:selector]) {
        return 0;
    }
    @try {
        return ((NSInteger (*)(id, SEL))objc_msgSend)(object, selector);
    } @catch (NSException *exception) {
        return 0;
    }
}

static unsigned long long PODiagUnsigned(id object, SEL selector) {
    if (!object || ![object respondsToSelector:selector]) {
        return 0;
    }
    @try {
        return ((unsigned long long (*)(id, SEL))objc_msgSend)(object, selector);
    } @catch (NSException *exception) {
        return 0;
    }
}

static CGRect PODiagRect(id object, SEL selector) {
    if (!object || ![object respondsToSelector:selector]) {
        return CGRectZero;
    }
    @try {
        return ((CGRect (*)(id, SEL))objc_msgSend)(object, selector);
    } @catch (NSException *exception) {
        return CGRectZero;
    }
}

static POHostDiagnostics *PODiagnosticShared(void) {
    static POHostDiagnostics *shared;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        shared = [POHostDiagnostics new];
    });
    return shared;
}

static NSString *PODiagnosticBundleIdentifier(id object) {
    if ([object isKindOfClass:[NSString class]]) {
        return object;
    }
    NSString *identifier = PODiagObject(object, NSSelectorFromString(@"bundleIdentifier"));
    return [identifier isKindOfClass:[NSString class]] ? identifier : nil;
}

static NSString *PODiagnosticProbe(const char *className, const char *selectorName) {
    Class cls = NSClassFromString([NSString stringWithUTF8String:className]);
    if (!cls) {
        return @"?";
    }
    SEL selector = NSSelectorFromString([NSString stringWithUTF8String:selectorName]);
    return [cls instancesRespondToSelector:selector] ? @"Y" : @"n";
}

static NSString *PODiagnosticInventory(void) {
    const char *probes[][2] = {
        { "UIApplication", "launchApplicationWithIdentifier:suspended:" },
        { "UIApplication", "launchApplicationWithIdentifier:" },
        { "UIApplication", "_accessibilityFrontMostApplication" },
        { "FBSceneManager", "enumerateScenesWithBlock:" },
        { "FBSceneManager", "sceneWithIdentifier:" },
        { "FBSceneManager", "createSceneWithDefinition:initialParameters:" },
        { "FBSceneManager", "createSceneFromRemnant:withSettings:transitionContext:" },
        { "FBScene", "updateSettings:withTransitionContext:completion:" },
        { "FBScene", "updateSettings:withTransitionContext:" },
        { "FBScene", "contentState" },
        { "FBScene", "isValid" },
        { "FBScene", "hostManager" },
        { "FBProcessManager", "_bootstrapProcessWithExecutionContext:synchronously:error:" },
        { "FBProcessManager", "_bootstrapProcessWithIdentity:executionContext:" },
        { "FBProcessManager", "processWithPid:" },
        { "FBProcess", "state" },
        { "UIMutableApplicationSceneSettings", "setDeactivationReasons:" },
        { "_UISceneHostingActivationStateHostComponent", "setForeground:" },
        { "_UISceneLayerHostContainerView", "initWithScene:debugDescription:" },
        { "_UISceneLayerHostContainerView", "_createHostViewForLayer:" },
        { "_UIContextLayerHostView", "initWithSceneLayer:" },
        { "SBApplication", "_didExitWithContext:" },
        { "SBApplication", "isMedusaCapable" },
        { "SBMainWorkspace", "systemService:handleOpenApplicationRequest:withCompletion:" },
        { "SBMainWorkspace", "_handleTrustedOpenRequestForApplication:options:activationSettings:origin:withResult:" },
        { "SBToAppsWorkspaceTransaction", "initWithTransitionRequest:" },
        { "SBAppToAppWorkspaceTransaction", "initWithTransitionRequest:" },
    };
    const char *classes[] = {
        "RBSTarget", "RBSLegacyAttribute", "RBSAssertion", "RBSProcessIdentity",
        "FBMutableProcessExecutionContext", "FBSSceneClientIdentity", "FBSSceneIdentity",
    };
    NSMutableString *text = [NSMutableString string];
    for (NSUInteger index = 0; index < sizeof(probes) / sizeof(probes[0]); index++) {
        [text appendFormat:@"%s-%s=%@ ", probes[index][0], probes[index][1],
         PODiagnosticProbe(probes[index][0], probes[index][1])];
    }
    [text appendString:@"| 类存在："];
    for (NSUInteger index = 0; index < sizeof(classes) / sizeof(classes[0]); index++) {
        [text appendFormat:@"%s=%@ ", classes[index],
         NSClassFromString([NSString stringWithUTF8String:classes[index]]) ? @"Y" : @"?"];
    }
    SEL launchSelector = NSSelectorFromString(@"launchApplicationWithIdentifier:suspended:");
    NSMethodSignature *signature = [UIApplication instanceMethodSignatureForSelector:launchSelector];
    [text appendFormat:@"| launch:suspended: 返回类型=%s", signature ? signature.methodReturnType : "(无)"];
    return text;
}

static NSString *PODiagnosticSelfPath(void) {
    uint32_t count = _dyld_image_count();
    for (uint32_t index = 0; index < count; index++) {
        const char *name = _dyld_get_image_name(index);
        if (name && strstr(name, "PullOverX.dylib")) {
            return [NSString stringWithUTF8String:name];
        }
    }
    return @"(未知)";
}

@implementation POHostDiagnostics {
    dispatch_source_t _heartbeat;
    NSString *_frontmostBundleId;
    NSString *_watchedBundleId;
    NSString *_watchReason;
    NSTimeInterval _watchStartedAt;
    NSString *_lastWatchSummary;
    NSUInteger _watchTickCount;
    NSUInteger _settingsLogCount;
    NSString *_lastSettingsLine;
    NSTimeInterval _lastSettingsLineTime;
}

+ (void)start {
    POHostDiagnostics *shared = PODiagnosticShared();
    @synchronized (shared) {
        if (shared->_heartbeat) {
            return;
        }
    }
    [shared writeHeader];
    dispatch_source_t heartbeat = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                         dispatch_get_main_queue());
    dispatch_source_set_timer(heartbeat, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
                              NSEC_PER_SEC, 100 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(heartbeat, ^{
        [shared heartbeat];
    });
    dispatch_resume(heartbeat);
    @synchronized (shared) {
        shared->_heartbeat = heartbeat;
    }
}

- (void)writeHeader {
    NSMutableDictionary<NSString *, id> *header = [NSMutableDictionary dictionary];
    header[@"build"] = kPODiagnosticBuild;
    header[@"ios"] = UIDevice.currentDevice.systemVersion;
    header[@"idiom"] = @(UIDevice.currentDevice.userInterfaceIdiom);
    header[@"pid"] = @(NSProcessInfo.processInfo.processIdentifier);
    header[@"log"] = [POLog logDirectoryPath] ?: @"(两处候选目录都不可写，日志被丢弃)";
    header[@"dylib"] = PODiagnosticSelfPath();
    NSDictionary *settings = [POApplicationHelper settings];
    for (NSString *key in @[ @"enabled", @"leftHanded", @"style", @"landscapeBehavior",
                             @"landscapeWindowRatio", @"externalURLRoutingEnabled", @"autoNub",
                             @"handleActivationGuard", @"keyboardAvoiding", @"landscapeKeyboardZoom" ]) {
        if (settings[key]) {
            header[[@"setting." stringByAppendingString:key]] = settings[key];
        }
    }
    [POLog beginSession:header];
    POLOG(@"[hooks] %@", PODiagnosticInventory());
}

+ (NSString *)describeSettings:(id)settings {
    if (!settings) {
        return @"(nil)";
    }
    SEL backgroundedSelector = [settings respondsToSelector:NSSelectorFromString(@"isBackgrounded")]
        ? NSSelectorFromString(@"isBackgrounded")
        : NSSelectorFromString(@"backgrounded");
    return [NSString stringWithFormat:@"fg=%ld bg=%ld deact=0x%llx orient=%ld devOrient=%ld frame=%.0f,%.0f %.0fx%.0f",
            (long)PODiagInteger(settings, NSSelectorFromString(@"isForeground")),
            (long)PODiagInteger(settings, backgroundedSelector),
            PODiagUnsigned(settings, NSSelectorFromString(@"deactivationReasons")),
            (long)PODiagInteger(settings, NSSelectorFromString(@"interfaceOrientation")),
            (long)PODiagInteger(settings, NSSelectorFromString(@"deviceOrientation")),
            PODiagRect(settings, NSSelectorFromString(@"frame")).origin.x,
            PODiagRect(settings, NSSelectorFromString(@"frame")).origin.y,
            PODiagRect(settings, NSSelectorFromString(@"frame")).size.width,
            PODiagRect(settings, NSSelectorFromString(@"frame")).size.height];
}

+ (NSString *)describeScene:(FBScene *)scene {
    if (!scene) {
        return @"(nil)";
    }
    id layerManager = PODiagObject(scene, NSSelectorFromString(@"layerManager"));
    id layers = PODiagObject(layerManager, NSSelectorFromString(@"layers"));
    if ([layers respondsToSelector:NSSelectorFromString(@"array")]) {
        layers = PODiagObject(layers, NSSelectorFromString(@"array"));
    }
    NSInteger layerCount = [layers respondsToSelector:@selector(count)] ? [(NSArray *)layers count] : -1;
    BOOL valid = [scene respondsToSelector:NSSelectorFromString(@"isValid")]
        ? ((BOOL (*)(id, SEL))objc_msgSend)(scene, NSSelectorFromString(@"isValid"))
        : YES;
    return [NSString stringWithFormat:@"id=%@ valid=%d contentState=%ld layers=%ld settings{%@}",
            PODiagObject(scene, NSSelectorFromString(@"identifier")), valid,
            (long)PODiagInteger(scene, NSSelectorFromString(@"contentState")), (long)layerCount,
            [self describeSettings:PODiagObject(scene, NSSelectorFromString(@"settings"))]];
}

+ (NSString *)describeViewChain:(UIView *)view {
    if (!view) {
        return @"(nil)";
    }
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (UIView *current = view; current && parts.count < 12; current = current.superview) {
        [parts addObject:[NSString stringWithFormat:@"%@%@%@", NSStringFromClass(current.class),
                          current.hidden ? @"(hidden)" : @"", current.window ? @"" : @"(noWindow)"]];
        if (current == current.window) {
            break;
        }
    }
    return [parts componentsJoinedByString:@" > "];
}

- (NSString *)describeSnapshot:(NSDictionary *)snapshot {
    NSString *bundleId = snapshot[@"bundle"];
    NSNumber *pid = snapshot[@"pid"];
    id processManager = PODiagObject(NSClassFromString(@"FBProcessManager"), NSSelectorFromString(@"sharedInstance"));
    NSString *processState = @"n/a";
    if (pid.intValue > 0 && [processManager respondsToSelector:NSSelectorFromString(@"processWithPid:")]) {
        id process = ((id (*)(id, SEL, int))objc_msgSend)(processManager, NSSelectorFromString(@"processWithPid:"),
                                                         pid.intValue);
        if (process) {
            processState = [NSString stringWithFormat:@"%ld", (long)PODiagInteger(process, NSSelectorFromString(@"state"))];
        }
    }
    return [NSString stringWithFormat:@"%@ pid=%@ fbProcessState=%@ frontmost=%@ scene{%@} %@",
            bundleId, pid, processState, [POApplicationHelper frontMostBundleId],
            [POHostDiagnostics describeScene:snapshot[@"scene"]], snapshot[@"note"] ?: @""];
}

- (void)heartbeat {
    NSString *front = [POApplicationHelper frontMostBundleId];
    if (![front isEqualToString:_frontmostBundleId]) {
        POLOG(@"[frontmost] %@ -> %@", _frontmostBundleId, front);
        _frontmostBundleId = front;
    }
    if (_watchedBundleId.length == 0) {
        return;
    }
    NSTimeInterval elapsed = NSProcessInfo.processInfo.systemUptime - _watchStartedAt;
    if (elapsed > kPODiagnosticWatchDuration) {
        POLOG(@"[watch] end %@ (%@)", _watchedBundleId, _watchReason);
        _watchedBundleId = nil;
        return;
    }
    NSDictionary *snapshot = [[ContextHostManager sharedInstance] diagnosticSnapshotForBundleId:_watchedBundleId];
    NSString *summary = [self describeSnapshot:snapshot];
    _watchTickCount += 1;
    if (![summary isEqualToString:_lastWatchSummary] || _watchTickCount % 5 == 0) {
        POLOG(@"[watch %@ +%0.1fs] %@", _watchReason, elapsed, summary);
        _lastWatchSummary = summary;
    }
}

+ (void)watchBundleId:(NSString *)bundleId reason:(NSString *)reason {
    if (bundleId.length == 0 || [bundleId isEqualToString:@"com.apple.springboard"]) {
        return;
    }
    POHostDiagnostics *shared = PODiagnosticShared();
    void (^begin)(void) = ^{
        shared->_watchedBundleId = bundleId;
        shared->_watchReason = reason;
        shared->_watchStartedAt = NSProcessInfo.processInfo.systemUptime;
        shared->_lastWatchSummary = nil;
        shared->_watchTickCount = 0;
        shared->_settingsLogCount = 0;
        shared->_lastSettingsLine = nil;
        POLOG(@"[watch] begin %@ (%@)", bundleId, reason);
    };
    if (NSThread.isMainThread) {
        begin();
    } else {
        dispatch_async(dispatch_get_main_queue(), begin);
    }
}

+ (void)noteSceneSettingsUpdate:(FBScene *)scene
                       settings:(id)settings
               transitionContext:(id)context {
    POHostDiagnostics *shared = PODiagnosticShared();
    NSString *watched = nil;
    @synchronized (shared) {
        watched = shared->_watchedBundleId;
    }
    if (watched.length == 0) {
        return;
    }
    NSString *identifier = PODiagObject(scene, NSSelectorFromString(@"identifier"));
    if (![identifier containsString:watched]) {
        return;
    }
    NSString *line = [NSString stringWithFormat:@"ctx=%@ -> %@", context ? NSStringFromClass(object_getClass(context)) : @"-",
                      [self describeSettings:settings]];
    @synchronized (shared) {
        NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
        if ([line isEqualToString:shared->_lastSettingsLine] && now - shared->_lastSettingsLineTime < 1.0) {
            return;
        }
        if (shared->_settingsLogCount >= kPODiagnosticSettingsLogLimit) {
            return;
        }
        shared->_settingsLogCount += 1;
        shared->_lastSettingsLine = line;
        shared->_lastSettingsLineTime = now;
        POLOG(@"[scene-settings #%lu] %@ %@", (unsigned long)shared->_settingsLogCount, identifier, line);
    }
}

+ (void)noteSceneInventoryForBundleId:(NSString *)bundleId {
    if (![POLog shouldLog:[@"inventory." stringByAppendingString:bundleId] interval:1.0]) {
        return;
    }
    NSMutableArray<NSString *> *identifiers = [NSMutableArray array];
    id sceneManager = PODiagObject(NSClassFromString(@"FBSceneManager"), NSSelectorFromString(@"sharedInstance"));
    SEL enumerateSelector = NSSelectorFromString(@"enumerateScenesWithBlock:");
    if ([sceneManager respondsToSelector:enumerateSelector]) {
        ((void (*)(id, SEL, id))objc_msgSend)(sceneManager, enumerateSelector, ^(id scene, BOOL *stop) {
            NSString *identifier = PODiagObject(scene, NSSelectorFromString(@"identifier"));
            if (identifier) {
                [identifiers addObject:identifier];
            }
        });
    }
    POLOG(@"[inventory] %@ 找不到场景；FBSceneManager 现有 %lu 个：%@",
          bundleId, (unsigned long)identifiers.count, identifiers);
}

+ (void)noteNativeTransition:(id)transitionRequest {
    if (!transitionRequest) {
        return;
    }
    NSMutableArray<NSString *> *targets = [NSMutableArray array];
    id entities = PODiagObject(transitionRequest, NSSelectorFromString(@"toApplicationSceneEntities"));
    if ([entities respondsToSelector:@selector(objectEnumerator)]) {
        for (id entity in [entities objectEnumerator]) {
            NSString *bundleId = PODiagnosticBundleIdentifier(PODiagObject(entity, NSSelectorFromString(@"application")));
            if (bundleId.length > 0 && ![targets containsObject:bundleId]) {
                [targets addObject:bundleId];
            }
        }
    }
    NSString *source = PODiagnosticBundleIdentifier(
        PODiagObject(transitionRequest, NSSelectorFromString(@"originatingProcess")));
    POHostDiagnostics *shared = PODiagnosticShared();
    NSString *watched = nil;
    @synchronized (shared) {
        watched = shared->_watchedBundleId;
    }
    POLOG(@"[native] %@ 目标=%@ 来源=%@ 前台=%@ 监视中=%@",
          NSStringFromClass(object_getClass(transitionRequest)), targets, source,
          [POApplicationHelper frontMostBundleId], watched);
    [self watchBundleId:targets.firstObject reason:@"native"];
}

+ (void)noteTrustedOpenApplication:(id)application options:(id)options origin:(id)origin {
    NSString *target = PODiagnosticBundleIdentifier(application) ?: PODiagnosticBundleIdentifier(
        PODiagObject(application, NSSelectorFromString(@"displayIdentifier")));
    id dictionary = [options isKindOfClass:[NSDictionary class]]
        ? options
        : PODiagObject(options, NSSelectorFromString(@"dictionary"));
    POLOG(@"[open] %@ 来源=%@ 前台=%@ 选项键=%@", target, PODiagnosticBundleIdentifier(origin),
          [POApplicationHelper frontMostBundleId],
          [dictionary respondsToSelector:@selector(allKeys)] ? [(NSDictionary *)dictionary allKeys] : @[]);
    [self watchBundleId:target reason:@"open"];
}

+ (void)noteApplicationExit:(id)application context:(id)context {
    NSString *bundleId = PODiagnosticBundleIdentifier(application);
    POLOG(@"[exit] %@ context=%@", bundleId, context ? NSStringFromClass(object_getClass(context)) : @"(nil)");
    POHostDiagnostics *shared = PODiagnosticShared();
    @synchronized (shared) {
        if ([shared->_watchedBundleId isEqualToString:bundleId]) {
            shared->_watchedBundleId = nil;
        }
    }
}

+ (void)noteClosedPanelHitTest:(UIView *)view interactionMode:(NSInteger)mode {
    if (![POLog shouldLog:@"hit.closed" interval:0.5]) {
        return;
    }
    POLOG(@"[hit] 面板已收起仍拦截触摸 → %@ mode=%ld 前台=%@",
          view ? NSStringFromClass(view.class) : @"(nil)", (long)mode, [POApplicationHelper frontMostBundleId]);
}

@end
