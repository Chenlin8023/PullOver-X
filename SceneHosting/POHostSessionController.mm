#import "POHostSessionController.h"

#import <QuartzCore/QuartzCore.h>

#import "POApplicationHelper.h"
#import "POCameraGrantState.h"
#import "POHostDiagnostics.h"
#import "POLog.h"


static const CFTimeInterval kPOOwnedSceneCapabilityWindow = 1.0;
static const CFTimeInterval kPOOwnedSceneFallbackProcessDrainDelay = 0.12;

@interface POHostSessionController ()
@property (nonatomic, strong) ContextHostManager *manager;
@property (nonatomic, readwrite) POHostSessionState state;
@property (nonatomic, readwrite) NSUInteger currentGeneration;
@property (nonatomic, copy, readwrite) NSString *requestedBundleId;
@property (nonatomic, strong) FBScene *preparedScene;
@property (nonatomic, assign) BOOL activationRequested;
@property (nonatomic, assign) BOOL preparationRequestedForGeneration;
@property (nonatomic, assign) NSUInteger probeScheduleIndex;
@property (nonatomic) BOOL retriedLaunch;
@property (nonatomic, assign) NSUInteger probeToken;
@property (nonatomic, copy) NSString *prewarmedBundleId;
@property (nonatomic, assign) CFTimeInterval prewarmTimestamp;
@property (nonatomic, weak) FBScene *ownedSceneCandidate;
@property (nonatomic, assign) CFTimeInterval ownedSceneCandidateActivationTime;
@property (nonatomic, assign) BOOL systemDefaultFallbackActive;
// 诊断用：本次激活起点（systemUptime）。
@property (nonatomic, assign) CFTimeInterval diagnosticActivationStartedAt;
- (BOOL)shouldFallbackOwnedSceneCandidateForBundleId:(NSString *)bundleId
                                          generation:(NSUInteger)generation;
- (void)fallbackOwnedSceneCandidateToSystemDefaultForBundleId:(NSString *)bundleId
                                                    generation:(NSUInteger)generation;
@end

@implementation POHostSessionController

- (instancetype)initWithManager:(ContextHostManager *)manager {
    self = [super init];
    if (self) {
        _manager = manager ?: [ContextHostManager sharedInstance];
        _manager.sceneDelegate = self;
        _state = POHostSessionStateIdle;
    }
    return self;
}

- (void)dealloc {
    if (_manager.sceneDelegate == self) {
        [_manager releaseForegroundLeaseDiscardingOwnedScene];
        _manager.sceneDelegate = nil;
    }
}

- (NSString *)activeBundleId {
    return self.manager.activeHostedBundleId;
}

- (NSUInteger)beginGenerationForBundleId:(NSString *)bundleId activationRequested:(BOOL)activationRequested {
    self.probeToken += 1;

    self.currentGeneration += 1;
    if (self.currentGeneration == 0) {
        self.currentGeneration = 1;
    }
    self.requestedBundleId = [bundleId copy];
    self.activationRequested = activationRequested;
    self.preparationRequestedForGeneration = NO;
    self.retriedLaunch = NO;
    self.probeScheduleIndex = 0;
    self.ownedSceneCandidate = nil;
    self.ownedSceneCandidateActivationTime = 0;
    self.systemDefaultFallbackActive = NO;
    return self.currentGeneration;
}

- (BOOL)isCurrentGeneration:(NSUInteger)generation bundleId:(NSString *)bundleId {
    return generation != 0 && generation == self.currentGeneration &&
        bundleId.length > 0 && [self.requestedBundleId isEqualToString:bundleId];
}

- (void)prepareBundleId:(NSString *)bundleId {
    if (bundleId.length == 0 ||
        ![POApplicationHelper isUserFacingApplicationBundleId:bundleId]) {
        return;
    }
    if (!self.activationRequested && [self.requestedBundleId isEqualToString:bundleId] &&
        (self.state == POHostSessionStatePreparing ||
         self.state == POHostSessionStateWaitingForScene ||
         self.state == POHostSessionStatePrepared)) {
        return;
    }

    self.preparedScene = nil;
    NSUInteger generation = [self beginGenerationForBundleId:bundleId activationRequested:NO];
    self.state = POHostSessionStatePreparing;
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([self isCurrentGeneration:generation bundleId:bundleId] && !self.activationRequested) {
            [self probeBundleId:bundleId generation:generation];
        }
    });
}

- (void)prewarmBundleId:(NSString *)bundleId {
    if (bundleId.length == 0 ||
        ![POApplicationHelper isUserFacingApplicationBundleId:bundleId] ||
        [bundleId isEqualToString:self.activeBundleId] ||
        [self isFrontmostBundleId:bundleId]) {
        return;
    }

    if ([self.manager requiresOwnedHostedSceneForBundleId:bundleId]) {
        return;
    }
    CFTimeInterval now = CACurrentMediaTime();
    if ([self.prewarmedBundleId isEqualToString:bundleId] && now - self.prewarmTimestamp < 0.75) {
        return;
    }
    self.prewarmedBundleId = [bundleId copy];
    self.prewarmTimestamp = now;
    [self.manager requestPreparationForBundleId:bundleId];
}

- (void)activateBundleId:(NSString *)bundleId {
    if (bundleId.length == 0 ||
        ![POApplicationHelper isUserFacingApplicationBundleId:bundleId]) {
        return;
    }

    if ([self isFrontmostBundleId:bundleId]) {
        NSUInteger generation = [self beginGenerationForBundleId:bundleId activationRequested:NO];
        [self failToHostBundleId:bundleId frontmost:YES generation:generation];
        return;
    }
    if (self.activationRequested && [self.requestedBundleId isEqualToString:bundleId] &&
        (self.state == POHostSessionStatePreparing ||
         self.state == POHostSessionStateWaitingForScene ||
         self.state == POHostSessionStatePrepared ||
         self.state == POHostSessionStateActivating ||
         self.state == POHostSessionStateLive)) {
        if (self.state != POHostSessionStateLive) {
            return;
        }
        BOOL sceneValid = self.preparedScene != nil &&
            (![self.preparedScene respondsToSelector:@selector(isValid)] || [(id)self.preparedScene isValid]);
        BOOL liveLeaseValid = sceneValid &&
            [self.manager isProcessRunningForBundleId:bundleId] &&
            [self.manager isForegroundLeaseActiveForScene:self.preparedScene
                                                  bundleId:bundleId
                                                generation:self.currentGeneration];
        if (liveLeaseValid) {
            return;
        }
        [self releaseActiveSessionPreservingPresentationDiscardOwnedScene:YES];
    }

    BOOL continuingSamePrepare = !self.activationRequested &&
        [self.requestedBundleId isEqualToString:bundleId] &&
        (self.state == POHostSessionStatePreparing ||
         self.state == POHostSessionStateWaitingForScene ||
         self.state == POHostSessionStatePrepared);
    BOOL prewarmIsFresh = [self.prewarmedBundleId isEqualToString:bundleId] &&
        CACurrentMediaTime() - self.prewarmTimestamp < 1.5;
    BOOL preparationAlreadyRequested = (continuingSamePrepare && self.preparationRequestedForGeneration) || prewarmIsFresh;
    if (prewarmIsFresh) {
        self.prewarmedBundleId = nil;
        self.prewarmTimestamp = 0;
    }

    FBScene *reusablePreparedScene = nil;
    if (continuingSamePrepare && self.preparedScene) {
        BOOL sceneIsValid = YES;
        if ([self.preparedScene respondsToSelector:@selector(isValid)]) {
            sceneIsValid = [(id)self.preparedScene isValid];
        }
        if (sceneIsValid) {
            reusablePreparedScene = self.preparedScene;
        }
    }

    NSUInteger generation = [self beginGenerationForBundleId:bundleId activationRequested:YES];
    self.diagnosticActivationStartedAt = NSProcessInfo.processInfo.systemUptime;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 12 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (![self isCurrentGeneration:generation bundleId:bundleId] || self.state == POHostSessionStateLive) {
            return;
        }
        // fix.2：终局一搏——最后一次强制唤醒，再给 2.5 秒；场景有起色就继续托管，看门狗顺延。
        [self.manager forceResumeSuspendedLaunchForBundleId:bundleId];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (![self isCurrentGeneration:generation bundleId:bundleId] || self.state == POHostSessionStateLive) {
                return;
            }
            FBScene *stuckScene = [self.manager diagnosticSnapshotForBundleId:bundleId][@"scene"];
            BOOL contentNeverRendered = stuckScene != nil &&
                ![self.manager isHostedSceneContentReadyForPublication:stuckScene];
            POLOG(@"[session] 看门狗超时（12s+2.5s 终局一搏）%@ state=%ld 快照：%@", bundleId,
                  (long)self.state, [POHostDiagnostics describeScene:stuckScene]);
            [self failToHostBundleId:bundleId frontmost:NO generation:generation];
            // fix.2：场景从头到尾没渲染过（冻结进程）→ 杀掉释放内存；这种 App 不会出现在
            // 多任务里、用户没法手动关（实测反馈）。渲染过但托管失败的（另因）不杀。
            if (contentNeverRendered) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    [self.manager terminateAppForBundleId:bundleId];
                });
            }
        });
    });
    BOOL requiresOwnedScene = [self.manager requiresOwnedHostedSceneForBundleId:bundleId];
    POLOG(@"[session] activate %@ gen=%lu 独占路径=%d 同一预备延续=%d 预热命中=%d 已请求过启动=%d 可复用场景=%d",
          bundleId, (unsigned long)generation, requiresOwnedScene, continuingSamePrepare, prewarmIsFresh,
          preparationAlreadyRequested, reusablePreparedScene != nil);

    [self.manager prepareHostingIntentForBundleId:bundleId];

    self.preparationRequestedForGeneration = preparationAlreadyRequested;
    if (reusablePreparedScene) {
        self.preparedScene = reusablePreparedScene;
        self.state = POHostSessionStatePrepared;
    } else {
        self.preparedScene = nil;
        self.state = POHostSessionStatePreparing;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        if (![self isCurrentGeneration:generation bundleId:bundleId] || !self.activationRequested) {
            return;
        }
        if ([self isFrontmostBundleId:bundleId]) {
            [self failToHostBundleId:bundleId frontmost:YES generation:generation];
            return;
        }

        if (!self.preparedScene && [self.manager isProcessRunningForBundleId:bundleId]) {
            FBScene *warmScene = [self.manager probeSceneForBundleId:bundleId];
            if (requiresOwnedScene && !self.systemDefaultFallbackActive && warmScene &&
                ![self.manager isOwnedHostedScene:warmScene bundleId:bundleId]) {
                warmScene = nil;
            }
            if (warmScene) {
                self.preparedScene = warmScene;
                self.state = POHostSessionStatePrepared;
                self.preparationRequestedForGeneration = YES;
            }
        }

        if (self.preparedScene) {
            [self commitPreparedSceneForBundleId:bundleId generation:generation];
            return;
        }

        [self probeBundleId:bundleId generation:generation];
    });
}

- (void)beginClosingPreservingActiveLease {
    [self beginGenerationForBundleId:nil activationRequested:NO];
    self.preparedScene = nil;
    self.state = self.manager.isForegroundLeaseActive ? POHostSessionStateReleasing : POHostSessionStateIdle;
}

- (void)releaseActiveSessionPreservingPresentationDiscardOwnedScene:(BOOL)discardOwnedScene {
    POLOG(@"[session] 释放会话 discard=%d state=%ld active=%@", discardOwnedScene, (long)self.state,
          self.manager.activeHostedBundleId);
    self.state = POHostSessionStateReleasing;
    [self beginGenerationForBundleId:nil activationRequested:NO];
    self.preparedScene = nil;
    if (discardOwnedScene) {
        [self.manager releaseForegroundLeaseDiscardingOwnedScene];
    } else {
        [self.manager releaseForegroundLease];
    }
    self.state = POHostSessionStateIdle;
}

- (void)releaseActiveSessionPreservingPresentation {
    [self releaseActiveSessionPreservingPresentationDiscardOwnedScene:NO];
}

- (void)releaseActiveSessionForExternalTakeoverPreservingPresentation {
    // fix.1：原生接管走 keep-alive 路径——App 全屏交给系统，但继续留在保活池（回桌面后不被冻结）。
    POLOG(@"[session] 释放会话 discard=1 state=%ld active=%@（原生接管保活）", (long)self.state,
          self.manager.activeHostedBundleId);
    self.state = POHostSessionStateReleasing;
    [self beginGenerationForBundleId:nil activationRequested:NO];
    self.preparedScene = nil;
    [self.manager releaseForegroundLeaseForExternalTakeover];
    self.state = POHostSessionStateIdle;
}

- (void)invalidate {
    [self releaseActiveSessionPreservingPresentationDiscardOwnedScene:YES];
    self.prewarmedBundleId = nil;
    self.prewarmTimestamp = 0;
    self.probeToken += 1;
}

- (BOOL)shouldFallbackOwnedSceneCandidateForBundleId:(NSString *)bundleId
                                          generation:(NSUInteger)generation {
    if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion == 15) {
        return NO;
    }
    FBScene *candidate = self.ownedSceneCandidate;
    if (!candidate || self.systemDefaultFallbackActive || !self.activationRequested ||
        self.ownedSceneCandidateActivationTime <= 0 ||
        ![self isCurrentGeneration:generation bundleId:bundleId] ||
        ![self.manager isOwnedHostedScene:candidate bundleId:bundleId] ||
        ![self.manager isForegroundLeaseActiveForScene:candidate
                                              bundleId:bundleId
                                            generation:generation]) {
        return NO;
    }

    if ([self.manager isOwnedHostedSceneCapabilityProven:candidate bundleId:bundleId]) {
        return NO;
    }
    return CACurrentMediaTime() - self.ownedSceneCandidateActivationTime >=
        kPOOwnedSceneCapabilityWindow;
}

- (void)fallbackOwnedSceneCandidateToSystemDefaultForBundleId:(NSString *)bundleId
                                                    generation:(NSUInteger)generation {
    if (![self isCurrentGeneration:generation bundleId:bundleId] ||
        self.systemDefaultFallbackActive) {
        return;
    }

    self.systemDefaultFallbackActive = YES;
    self.probeToken += 1;
    self.preparedScene = nil;
    self.ownedSceneCandidate = nil;
    self.ownedSceneCandidateActivationTime = 0;
    self.state = POHostSessionStatePreparing;
    self.preparationRequestedForGeneration = YES;
    self.probeScheduleIndex = 0;
    POLOG(@"[fallback] %@ 独占场景 %@ 秒内未证明可用 → 放弃并回退系统默认场景", bundleId,
          @(kPOOwnedSceneCapabilityWindow));

    [self.manager abandonOwnedHostedSceneForBundleId:bundleId];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(kPOOwnedSceneFallbackProcessDrainDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (![self isCurrentGeneration:generation bundleId:bundleId] ||
            !self.activationRequested || !self.systemDefaultFallbackActive) {
            return;
        }
        [self.manager requestCrossOrientationSystemDefaultScenePreparationForBundleId:bundleId];
        [self scheduleNextProbeForBundleId:bundleId generation:generation];
    });
}

#pragma mark - Probe

- (void)probeBundleId:(NSString *)bundleId generation:(NSUInteger)generation {
    if (![self isCurrentGeneration:generation bundleId:bundleId]) {
        return;
    }

    BOOL targetIsFrontmost = [self isFrontmostBundleId:bundleId];

    BOOL preparedSceneInvalid = self.preparedScene &&
        [self.preparedScene respondsToSelector:@selector(isValid)] &&
        ![(id)self.preparedScene isValid];
    if (preparedSceneInvalid && self.activationRequested && !self.systemDefaultFallbackActive &&
        [self.manager requiresOwnedHostedSceneForBundleId:bundleId]) {
        [self fallbackOwnedSceneCandidateToSystemDefaultForBundleId:bundleId generation:generation];
        return;
    }
    if (self.activationRequested && targetIsFrontmost) {
        [self failToHostBundleId:bundleId frontmost:YES generation:generation];
        return;
    }

    BOOL requiresHostedGeometryLease = [self.manager requiresOwnedHostedSceneForBundleId:bundleId];
    if (!self.activationRequested && requiresHostedGeometryLease) {
        self.preparedScene = nil;
        self.preparationRequestedForGeneration = NO;
        self.state = POHostSessionStatePrepared;
        return;
    }

    if ([self shouldFallbackOwnedSceneCandidateForBundleId:bundleId generation:generation]) {
        [self fallbackOwnedSceneCandidateToSystemDefaultForBundleId:bundleId generation:generation];
        return;
    }

    BOOL requiresOwnedScene = !self.systemDefaultFallbackActive && requiresHostedGeometryLease;
    BOOL requiresProcessFirstOwnedScene = requiresOwnedScene &&
        NSProcessInfo.processInfo.operatingSystemVersion.majorVersion < 26;

    FBScene *scene = [self.manager probeSceneForBundleId:bundleId];
    if (requiresOwnedScene && scene && ![self.manager isOwnedHostedScene:scene bundleId:bundleId]) {
        POLOG(@"[probe] %@ 找到场景但不是独占场景，按独占路径要求弃用：%@", bundleId,
              [POHostDiagnostics describeScene:scene]);
        scene = nil;
    }
    if (!scene && self.activationRequested && requiresOwnedScene && !requiresProcessFirstOwnedScene) {
        scene = [self.manager createHostedSceneForBundleId:bundleId];
    }

    BOOL requestedPreparation = !targetIsFrontmost && !self.preparationRequestedForGeneration;
    if (requestedPreparation) {
        self.preparationRequestedForGeneration = YES;
        [self.manager requestPreparationForBundleId:bundleId];
    } else if (!self.activationRequested && targetIsFrontmost) {
        self.preparedScene = nil;
        self.state = POHostSessionStateWaitingForScene;
        return;
    }

    if (!scene && requestedPreparation) {
        scene = [self.manager probeSceneForBundleId:bundleId];
        if (requiresOwnedScene && scene && ![self.manager isOwnedHostedScene:scene bundleId:bundleId]) {
            scene = nil;
        }
    }
    if (!scene && self.activationRequested && requiresOwnedScene &&
        [self.manager isProcessRunningForBundleId:bundleId]) {
        scene = [self.manager createHostedSceneForBundleId:bundleId];
    }
    // fix.2：场景在但 contentState 迟迟不前进（挂起进程没唤醒成功）→ 周期性再唤醒（1.5s 节流）。
    if (scene && self.activationRequested &&
        ![self.manager isHostedSceneContentReadyForPublication:scene] &&
        NSProcessInfo.processInfo.systemUptime - self.diagnosticActivationStartedAt > 2.0) {
        [self.manager resumeSuspendedLaunchForBundleId:bundleId];
    }
    if (!scene) {
        self.preparedScene = nil;
        self.state = POHostSessionStateWaitingForScene;
        if (self.activationRequested) {
            POLOG(@"[probe] %@ +%0.0fms 等待场景：running=%d 回退到系统默认=%d 探测序号=%lu 已重试启动=%d",
                  bundleId,
                  (NSProcessInfo.processInfo.systemUptime - self.diagnosticActivationStartedAt) * 1000.0,
                  [self.manager isProcessRunningForBundleId:bundleId], self.systemDefaultFallbackActive,
                  (unsigned long)self.probeScheduleIndex, self.retriedLaunch);
            if (!self.retriedLaunch && self.probeScheduleIndex >= 7 && ![self.manager isProcessRunningForBundleId:bundleId]) {
                self.retriedLaunch = YES;
                POLOG(@"[probe] %@ 约 1 秒后进程仍未运行 → 重试启动（回退模式=%d）", bundleId, self.systemDefaultFallbackActive);
                if (self.systemDefaultFallbackActive) {
                    [self.manager requestCrossOrientationSystemDefaultScenePreparationForBundleId:bundleId];
                } else {
                    [self.manager requestPreparationForBundleId:bundleId];
                }
            }
            [self scheduleNextProbeForBundleId:bundleId generation:generation];
        }
        return;
    }

    if (self.preparedScene != scene) {
        POLOG(@"[probe] %@ +%0.0fms 找到场景：%@", bundleId,
              (NSProcessInfo.processInfo.systemUptime - self.diagnosticActivationStartedAt) * 1000.0,
              [POHostDiagnostics describeScene:scene]);
        self.preparedScene = scene;
    }

    if (!self.activationRequested) {
        self.state = POHostSessionStatePrepared;
        return;
    }
    if (self.state != POHostSessionStateActivating) {
        self.state = POHostSessionStatePrepared;
    }
    [self commitPreparedSceneForBundleId:bundleId generation:generation];
}

- (void)scheduleNextProbeForBundleId:(NSString *)bundleId generation:(NSUInteger)generation {
    static const NSTimeInterval intervals[] = { 0.016, 0.017, 0.033, 0.054, 0.130, 0.250, 0.500 };
    const NSUInteger count = sizeof(intervals) / sizeof(intervals[0]);
    NSTimeInterval delay = self.probeScheduleIndex < count ? intervals[self.probeScheduleIndex++] : 1.0;
    NSUInteger token = ++self.probeToken;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (token != self.probeToken || ![self isCurrentGeneration:generation bundleId:bundleId]) {
            return;
        }
        [self probeBundleId:bundleId generation:generation];
    });
}

#pragma mark - Activate / release

- (void)commitPreparedSceneForBundleId:(NSString *)bundleId generation:(NSUInteger)generation {
    if (![self isCurrentGeneration:generation bundleId:bundleId] || !self.activationRequested ||
        !self.preparedScene) {
        return;
    }

    BOOL enteringActivating = self.state != POHostSessionStateActivating;
    self.probeToken += 1;
    if (enteringActivating) {
        self.probeScheduleIndex = 0;
    }
    self.state = POHostSessionStateActivating;

    BOOL alreadyActiveLease =
        [self.manager isForegroundLeaseActiveForScene:self.preparedScene
                                              bundleId:bundleId
                                            generation:generation];
    if (!alreadyActiveLease) {
        if (![self.manager isOwnedHostedScene:self.preparedScene bundleId:bundleId]) {
            [self.manager prepareSystemDefaultSceneForHosting:self.preparedScene bundleId:bundleId];
        }
        [self.manager activateScene:self.preparedScene
                        forBundleId:bundleId
                         generation:generation];
    } else if ([self.manager sceneHasRenderableMainLayer:self.preparedScene]) {
        [self.manager activateScene:self.preparedScene
                        forBundleId:bundleId
                         generation:generation];
    }
    BOOL leaseActive = [self.manager isForegroundLeaseActiveForScene:self.preparedScene
                                                             bundleId:bundleId
                                                           generation:generation];
    POLOG(@"[commit] %@ gen=%lu 已有租约=%d owned=%d 提交后租约生效=%d 回退模式=%d",
          bundleId, (unsigned long)generation, alreadyActiveLease,
          [self.manager isOwnedHostedScene:self.preparedScene bundleId:bundleId], leaseActive,
          self.systemDefaultFallbackActive);
    if (leaseActive && !self.systemDefaultFallbackActive &&
        [self.manager isOwnedHostedScene:self.preparedScene bundleId:bundleId]) {
        if (self.ownedSceneCandidate != self.preparedScene ||
            self.ownedSceneCandidateActivationTime <= 0) {
            self.ownedSceneCandidate = self.preparedScene;
            self.ownedSceneCandidateActivationTime = CACurrentMediaTime();
        }
    } else if (self.ownedSceneCandidate == self.preparedScene) {
        self.ownedSceneCandidate = nil;
        self.ownedSceneCandidateActivationTime = 0;
    }

    if ([self isCurrentGeneration:generation bundleId:bundleId] &&
        self.state != POHostSessionStateLive) {
        [self scheduleNextProbeForBundleId:bundleId generation:generation];
    }
}

- (BOOL)isFrontmostBundleId:(NSString *)bundleId {
    NSString *frontId = [POApplicationHelper frontMostBundleId];
    return bundleId.length > 0 && frontId.length > 0 && [bundleId isEqualToString:frontId];
}

- (void)failToHostBundleId:(NSString *)bundleId frontmost:(BOOL)frontmost generation:(NSUInteger)generation {
    if (![self isCurrentGeneration:generation bundleId:bundleId]) return;
    POLOG(@"[session] 托管失败 %@ frontmost=%d +%0.0fms", bundleId, frontmost,
          (NSProcessInfo.processInfo.systemUptime - self.diagnosticActivationStartedAt) * 1000.0);
    [self releaseActiveSessionPreservingPresentationDiscardOwnedScene:YES];
    [self.delegate hostSessionController:self didFailToHostBundleId:bundleId frontmost:frontmost];
}

#pragma mark - ContextHostManagerExternalSceneDelegate

- (POWindowGeometry)windowGeometryForBundleId:(NSString *)bundleId {
    return [self.delegate windowGeometryForBundleId:bundleId];
}

- (CGSize)contextManagerPreferredSystemSceneStackSize:(id)manager {
    id<POHostSessionControllerDelegate> delegate = self.delegate;
    if ([delegate respondsToSelector:@selector(hostSessionPreferredSystemSceneStackSize:)]) {
        return [delegate hostSessionPreferredSystemSceneStackSize:self];
    }
    return CGSizeZero;
}

- (UIInterfaceOrientation)contextManagerPreferredHostedInterfaceOrientation:(id)manager {
    id<POHostSessionControllerDelegate> delegate = self.delegate;
    if ([delegate respondsToSelector:@selector(hostSessionPreferredHostedInterfaceOrientation:)]) {
        return [delegate hostSessionPreferredHostedInterfaceOrientation:self];
    }
    return UIInterfaceOrientationPortrait;
}

- (void)contextManager:(id)manager
                 scene:(FBScene *)scene
   sceneStackDidChange:(UIView *)sceneStack
        hostGeneration:(NSUInteger)generation {
    NSString *bundleId = self.requestedBundleId;
    if (![self isCurrentGeneration:generation bundleId:bundleId] ||
        ![self.manager isForegroundLeaseActiveForScene:scene bundleId:bundleId generation:generation] ||
        !sceneStack) {
        return;
    }

    if (self.state != POHostSessionStateLive) {
        POSetCameraForegroundGrantBundleIdentifier(bundleId);
        self.state = POHostSessionStateLive;
        POLOG(@"[session] %@ 进入 Live（ +%0.0fms）场景=%@", bundleId,
              (NSProcessInfo.processInfo.systemUptime - self.diagnosticActivationStartedAt) * 1000.0,
              [POHostDiagnostics describeScene:scene]);
    }
    self.probeToken += 1;

    id<POHostSessionControllerDelegate> delegate = self.delegate;
    [delegate hostSessionController:self
                    didPublishScene:scene
                        sceneStack:sceneStack
                          bundleId:bundleId
                        generation:generation];
}

- (void)contextManager:(id)manager
                 scene:(FBScene *)scene
hostedPresentationContentDidBecomeUnavailableForBundleId:(NSString *)bundleId
        hostGeneration:(NSUInteger)generation {
    if (![self isCurrentGeneration:generation bundleId:bundleId] ||
        ![self.manager isForegroundLeaseActiveForScene:scene bundleId:bundleId generation:generation]) {
        return;
    }
    id<POHostSessionControllerDelegate> delegate = self.delegate;
    if ([delegate respondsToSelector:@selector(hostSessionController:hostedPresentationContentDidBecomeUnavailableForBundleId:generation:)]) {
        [delegate hostSessionController:self
         hostedPresentationContentDidBecomeUnavailableForBundleId:bundleId
                              generation:generation];
    }
}

- (void)contextManager:(id)manager
 sceneDidBecomeInvalid:(FBScene *)scene
        hostGeneration:(NSUInteger)generation {
    NSString *bundleId = [self.requestedBundleId copy];
    if (!self.activationRequested || bundleId.length == 0 ||
        ![self isCurrentGeneration:generation bundleId:bundleId] ||
        scene != self.preparedScene) {
        return;
    }

    BOOL wasLive = self.state == POHostSessionStateLive;
    POLOG(@"[session] %@ 场景失效 wasLive=%d 回退模式=%d", bundleId, wasLive, self.systemDefaultFallbackActive);
    if (!wasLive && !self.systemDefaultFallbackActive &&
        [self.manager requiresOwnedHostedSceneForBundleId:bundleId]) {
        [self fallbackOwnedSceneCandidateToSystemDefaultForBundleId:bundleId
                                                            generation:generation];
        return;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.activationRequested ||
            ![self isCurrentGeneration:generation bundleId:bundleId] ||
            scene != self.preparedScene) {
            return;
        }
        if (!wasLive) {
            [self failToHostBundleId:bundleId frontmost:NO generation:generation];
            return;
        }
        [self releaseActiveSessionPreservingPresentationDiscardOwnedScene:YES];
        [self activateBundleId:bundleId];
    });
}

- (void)contextManager:(id)manager
                 scene:(FBScene *)scene
externalSceneStackDidChange:(UIView *)sceneStack
 containsKeyboardLayer:(BOOL)containsKeyboardLayer
        hostGeneration:(NSUInteger)generation {
    NSString *bundleId = self.requestedBundleId;
    if (![self isCurrentGeneration:generation bundleId:bundleId] ||
        ![self.manager isForegroundLeaseActiveForScene:scene bundleId:bundleId generation:generation]) {
        return;
    }
    id<POHostSessionControllerDelegate> delegate = self.delegate;
    [delegate hostSessionController:self
                    didPublishScene:scene
                 externalSceneStack:sceneStack
              containsKeyboardLayer:containsKeyboardLayer
                          bundleId:bundleId
                        generation:generation];
}

@end
