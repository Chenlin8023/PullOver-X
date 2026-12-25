//
//  POLog.m
//  PullOverX
//

#import "POLog.h"

static const unsigned long long kPOLogMaxBytes = 2 * 1024 * 1024;
static const NSUInteger kPOLogKeptFiles = 3;
static NSString * const kPOLogFileName = @"pulloverx.log";

static dispatch_queue_t POLogQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("com.mlgm.pulloverx.diaglog", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

static NSLock *POLogRateLock(void) {
    static NSLock *lock;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        lock = [NSLock new];
    });
    return lock;
}

// 以下状态只在 POLogQueue 上访问。
static NSFileHandle *sHandle;
static unsigned long long sBytes;
static NSString *sPath;
static NSDateFormatter *sFormatter;

static void POLogOpen(NSString *directory) {
    NSFileManager *manager = NSFileManager.defaultManager;
    sPath = [directory stringByAppendingPathComponent:kPOLogFileName];
    if (![manager fileExistsAtPath:sPath]) {
        [manager createFileAtPath:sPath contents:nil attributes:nil];
    }
    sHandle = [NSFileHandle fileHandleForWritingAtPath:sPath];
    sBytes = sHandle ? [sHandle seekToEndOfFile] : 0;
    if (!sFormatter) {
        sFormatter = [NSDateFormatter new];
        sFormatter.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"];
        sFormatter.dateFormat = @"MM-dd HH:mm:ss.SSS";
    }
}

static void POLogRotate(void) {
    NSFileManager *manager = NSFileManager.defaultManager;
    [sHandle closeFile];
    sHandle = nil;
    NSString *oldest = [sPath stringByAppendingFormat:@".%lu", (unsigned long)(kPOLogKeptFiles - 1)];
    if ([manager fileExistsAtPath:oldest]) {
        [manager removeItemAtPath:oldest error:NULL];
    }
    for (NSInteger index = kPOLogKeptFiles - 2; index >= 1; index--) {
        NSString *from = [sPath stringByAppendingFormat:@".%ld", (long)index];
        if (![manager fileExistsAtPath:from]) {
            continue;
        }
        [manager moveItemAtPath:from
                         toPath:[sPath stringByAppendingFormat:@".%ld", (long)index + 1]
                          error:NULL];
    }
    [manager moveItemAtPath:sPath toPath:[sPath stringByAppendingString:@".1"] error:NULL];
    POLogOpen(sPath.stringByDeletingLastPathComponent);
}

@implementation POLog

+ (NSString *)logDirectoryPath {
    static NSString *directory;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // 路径运行时拼接，不写死 /var/mobile、/var/jb 字面量。
        NSArray<NSString *> *candidates = @[
            [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/PullOverX"],
            [NSTemporaryDirectory() stringByAppendingPathComponent:@"PullOverX"],
        ];
        NSFileManager *manager = NSFileManager.defaultManager;
        for (NSString *candidate in candidates) {
            [manager createDirectoryAtPath:candidate withIntermediateDirectories:YES attributes:nil error:NULL];
            if (![manager isWritableFileAtPath:candidate]) {
                continue;
            }
            directory = candidate;
            break;
        }
    });
    return directory;
}

+ (void)beginSession:(NSDictionary<NSString *, id> *)header {
    NSMutableString *text = [NSMutableString stringWithString:@"\n===== PullOverX 诊断会话 ====="];
    for (NSString *key in [header.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        [text appendFormat:@"\n  %@: %@", key, header[key]];
    }
    [self line:@"%@", text];
}

+ (void)line:(NSString *)format, ... {
    NSString *directory = [self logDirectoryPath];
    if (!directory) {
        return;
    }
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    dispatch_async(POLogQueue(), ^{
        if (!sHandle) {
            POLogOpen(directory);
        }
        if (!sHandle) {
            return;
        }
        if (sBytes >= kPOLogMaxBytes) {
            POLogRotate();
        }
        if (!sHandle) {
            return;
        }
        NSString *line = [NSString stringWithFormat:@"%@ %@\n",
                          [sFormatter stringFromDate:[NSDate date]], message];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        @try {
            [sHandle writeData:data];
            sBytes += data.length;
        } @catch (NSException *exception) {
        }
    });
}

+ (BOOL)shouldLog:(NSString *)key interval:(NSTimeInterval)interval {
    static NSMutableDictionary<NSString *, NSNumber *> *lastLogTimes;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        lastLogTimes = [NSMutableDictionary dictionary];
    });
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    NSLock *lock = POLogRateLock();
    [lock lock];
    NSNumber *last = lastLogTimes[key];
    BOOL allowed = !last || now - last.doubleValue >= interval;
    if (allowed) {
        lastLogTimes[key] = @(now);
    }
    [lock unlock];
    return allowed;
}

@end
