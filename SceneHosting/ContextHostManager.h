#import <Foundation/Foundation.h>
#import "ContextInterfaces.h"
#import "POWindowGeometry.h"
#import "SpringBoardInterfaces.h"

@class ContextHostManager;

@protocol ContextHostManagerExternalSceneDelegate <NSObject>
- (POWindowGeometry)windowGeometryForBundleId:(NSString *)bundleId;
@optional
-(void)contextManager:(id)manager
                scene:(FBScene *)scene
  sceneStackDidChange:(UIView *)sceneStack
       hostGeneration:(NSUInteger)generation;
-(void)contextManager:(id)manager
                scene:(FBScene *)scene
externalSceneStackDidChange:(UIView *)sceneStack
   containsKeyboardLayer:(BOOL)containsKeyboardLayer
       hostGeneration:(NSUInteger)generation;
-(CGSize)contextManagerPreferredSystemSceneStackSize:(id)manager;
-(UIInterfaceOrientation)contextManagerPreferredHostedInterfaceOrientation:(id)manager;
-(void)contextManager:(id)manager
 sceneDidBecomeInvalid:(FBScene *)scene
       hostGeneration:(NSUInteger)generation;
-(void)contextManager:(id)manager
                scene:(FBScene *)scene
hostedPresentationContentDidBecomeUnavailableForBundleId:(NSString *)bundleId
       hostGeneration:(NSUInteger)generation;
@end

@interface ContextHostManager : NSObject
@property (nonatomic, weak) id <ContextHostManagerExternalSceneDelegate> sceneDelegate;
@property (nonatomic, copy, readonly) NSString *activeHostedBundleId;
@property (nonatomic, readonly) NSUInteger activeLeaseGeneration;
@property (nonatomic, readonly, getter=isForegroundLeaseActive) BOOL foregroundLeaseActive;
@property (nonatomic, readonly) UIInterfaceOrientation hostedInterfaceOrientation;
@property (nonatomic, assign) UIInterfaceOrientation presentationInterfaceOrientation;
-(void)setWindowGeometry:(POWindowGeometry)geometry forBundleId:(NSString *)bundleId;
@property (nonatomic, readonly) UIEdgeInsets portraitViewportInsets;
-(void)updateViewportForKeyboardLayer:(BOOL)present;
+ (instancetype)sharedInstance;

+ (NSString *)sceneIdentityStringFromSettings:(id)settings;
+ (NSString *)privateSceneIdentityStringFromSettings:(id)settings;
+ (BOOL)shouldKeepForegroundForIdentifier:(NSString *)identifier;
+ (BOOL)shouldKeepForegroundForScene:(FBScene *)scene;
+ (NSString *)activeHostedBundleId;
+ (void)reconcileHostedInterfaceOrientationInSettings:(id)settings forScene:(FBScene *)scene;
+ (id)prepareNativeSceneSettingsIfNeeded:(id)settings forScene:(FBScene *)scene;
+ (id)primePendingSceneRemnantSettings:(id)settings remnant:(id)remnant;
+ (void)completePendingSceneRemnantReconnect:(FBScene *)scene;
-(FBScene *)probeSceneForBundleId:(NSString *)bundleId;
// 只读诊断快照（pid / 场景对象），供 POHostDiagnostics 采样；不产生任何副作用。
-(NSDictionary *)diagnosticSnapshotForBundleId:(NSString *)bundleId;
-(BOOL)isProcessRunningForBundleId:(NSString *)bundleId;
-(int)processIdentifierForBundleId:(NSString *)bundleId;
-(UIInterfaceOrientation)preferredHostedInterfaceOrientationForBundleId:(NSString *)bundleId;
-(BOOL)requiresCrossOrientationHostingForBundleId:(NSString *)bundleId;
-(BOOL)requiresOwnedHostedSceneForBundleId:(NSString *)bundleId;
-(void)requestPreparationForBundleId:(NSString *)bundleId;
-(void)resumeSuspendedLaunchForBundleId:(NSString *)bundleId;
-(void)forceResumeSuspendedLaunchForBundleId:(NSString *)bundleId;
-(void)requestSystemDefaultScenePreparationForBundleId:(NSString *)bundleId;
-(void)requestCrossOrientationSystemDefaultScenePreparationForBundleId:(NSString *)bundleId;
-(void)prepareHostingIntentForBundleId:(NSString *)bundleId;
-(void)prepareSystemDefaultSceneForHosting:(FBScene *)scene bundleId:(NSString *)bundleId;
-(FBScene *)createHostedSceneForBundleId:(NSString *)bundleId;
-(BOOL)isOwnedHostedScene:(FBScene *)scene bundleId:(NSString *)bundleId;
-(BOOL)sceneHasRenderableMainLayer:(FBScene *)scene;
-(BOOL)isHostedPresentationContentStableForBundleId:(NSString *)bundleId
                                    minimumDuration:(NSTimeInterval)minimumDuration;
-(UIImage *)captureSnapshotImageForActiveBundleId:(NSString *)bundleId
                                 sourceOrientation:(UIInterfaceOrientation *)capturedOrientation;
-(BOOL)isOwnedHostedSceneCapabilityProven:(FBScene *)scene bundleId:(NSString *)bundleId;
-(UIInterfaceOrientation)publishedSourceOrientationForScene:(FBScene *)scene;
-(CGSize)publishedSourceCanvasSizeForScene:(FBScene *)scene;
-(UIInterfaceOrientation)currentSystemInterfaceOrientation;
-(void)abandonOwnedHostedSceneForBundleId:(NSString *)bundleId;

-(void)activateScene:(FBScene *)scene
         forBundleId:(NSString *)bundleId
          generation:(NSUInteger)generation;
-(void)releaseForegroundLease;
-(void)releaseForegroundLeaseDiscardingOwnedScene;
-(void)releaseForegroundLeaseForTargetSwitch;
-(void)releaseForegroundLeaseForExternalTakeover;
// 场景是否已到可发布态（contentState==2；选择器缺失时视为就绪）。
-(BOOL)isHostedSceneContentReadyForPublication:(FBScene *)scene;
// 杀死 App（SIGKILL）并从保活池摘除——面板长按关闭按钮、冷启动卡死看门狗用。
-(BOOL)terminateAppForBundleId:(NSString *)bundleId;
-(void)invalidateIOS26PresentationContainersInSceneStack:(UIView *)sceneStack;
-(void)refreshPresentationForCurrentOrientation;
-(void)recoverIOS26HostedContentAfterOrientationChange;
-(BOOL)isForegroundLeaseActiveForScene:(FBScene *)scene
                              bundleId:(NSString *)bundleId
                            generation:(NSUInteger)generation;

#pragma mark - 收起后保活（fix.1）

// 设置面板开关 keepAliveAfterCollapse（默认开）：收起浮窗后 App 继续「真后台」运行。
+ (BOOL)keepAliveAfterCollapseEnabled;
// 把 App 从保活池里摘掉并作废其断言（显式关闭 / 进程退出 / 独占场景丢弃时调用）。
-(void)dropKeepAliveForBundleId:(NSString *)bundleId;
// 当前保活池内容（诊断用）。
@property (nonatomic, copy, readonly) NSArray<NSString *> *keepAliveBundleIdentifiers;
@end
