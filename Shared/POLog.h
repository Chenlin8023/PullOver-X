//
//  POLog.h
//  PullOverX
//
//  诊断日志：异步写文件、超限轮转。任何线程可调，不抛异常、不阻塞调用方。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface POLog : NSObject

// 日志目录；两处候选都不可写时返回 nil（此时日志被丢弃，不影响插件运行）。
+ (nullable NSString *)logDirectoryPath;
+ (void)beginSession:(NSDictionary<NSString *, id> *)header;
+ (void)line:(NSString *)format, ... NS_FORMAT_FUNCTION(1, 2);
// 节流：同一 key 在 interval 秒内只放行一次。
+ (BOOL)shouldLog:(NSString *)key interval:(NSTimeInterval)interval;

@end

#define POLOG(...) [POLog line:__VA_ARGS__]

NS_ASSUME_NONNULL_END
