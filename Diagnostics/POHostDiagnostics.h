//
//  POHostDiagnostics.h
//  PullOverX
//
//  只读诊断：把启动 / 托管 / 释放链路的关键状态写进 POLog。不改变任何行为。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#import "ContextHostManager.h"

@interface POHostDiagnostics : NSObject

+ (void)start;
+ (NSString *)describeSettings:(id)settings;
+ (NSString *)describeScene:(FBScene *)scene;
+ (NSString *)describeViewChain:(UIView *)view;

// 约 25 秒内每秒采样该 App 的进程 / 场景状态（变化即记，另每 5 秒一条心跳）。
+ (void)watchBundleId:(NSString *)bundleId reason:(NSString *)reason;

+ (void)noteSceneSettingsUpdate:(FBScene *)scene
                       settings:(id)settings
               transitionContext:(id)context;
+ (void)noteSceneInventoryForBundleId:(NSString *)bundleId;
+ (void)noteNativeTransition:(id)transitionRequest;
+ (void)noteTrustedOpenApplication:(id)application options:(id)options origin:(id)origin;
+ (void)noteApplicationExit:(id)application context:(id)context;
+ (void)noteClosedPanelHitTest:(UIView *)view interactionMode:(NSInteger)mode;

@end
