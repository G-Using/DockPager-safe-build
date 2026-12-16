#import "GUsingDockPagerLog.h"

static NSString *gusing_dockpager_logPath(void) {
    static NSString *path;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        path = @"/var/mobile/Library/Logs/DockPager.log";
    });
    return path;
}

// 启动改到后台队列后会与主线程同时写日志，串行化避免两行交错。
static id gusing_dockpager_logToken(void) {
    static id token;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        token = [[NSObject alloc] init];
    });
    return token;
}

void gusing_dockpager_log(NSString *format, ...) {
    if (format.length == 0) return;
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSLog(@"[DockPager] %@", message);

    // 落盘失败只影响诊断，绝不能把异常带回 SpringBoard。
    @synchronized (gusing_dockpager_logToken()) {
        @try {
        NSString *path = gusing_dockpager_logPath();
        NSString *directory = [path stringByDeletingLastPathComponent];
        NSFileManager *manager = [NSFileManager defaultManager];
        if (![manager fileExistsAtPath:directory]) {
            [manager createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:NULL];
        }
        NSDictionary *attributes = [manager attributesOfItemAtPath:path error:NULL];
        if (attributes && [attributes fileSize] > 96 * 1024) {
            [manager removeItemAtPath:path error:NULL]; // 简单滚动，避免无限增长
        }
        NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
        formatter.dateFormat = @"MM-dd HH:mm:ss.SSS";
        NSString *line = [NSString stringWithFormat:@"%@ %@\n", [formatter stringFromDate:[NSDate date]], message];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        if ([manager fileExistsAtPath:path]) {
            NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
            [handle seekToEndOfFile];
            [handle writeData:data];
            [handle closeFile];
        } else {
            [data writeToFile:path atomically:YES];
        }
        } @catch (__unused NSException *exception) {
        }
    }
}
