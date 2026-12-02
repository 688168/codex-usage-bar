#import "AntigravityUsage.h"
#import <errno.h>
#import <math.h>
#import <poll.h>
#import <unistd.h>

static NSDictionary *CUBDictionary(id value) {
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

static NSArray *CUBArray(id value) {
    return [value isKindOfClass:NSArray.class] ? value : nil;
}

NSArray<NSDictionary *> *CUBParseAntigravityUsage(NSData *data) {
    NSDictionary *result = CUBDictionary([NSJSONSerialization JSONObjectWithData:data options:0 error:NULL]);
    NSDictionary *command = CUBDictionary(result[@"command"]);
    if (![@"SUCCESS" isEqual:result[@"status"]] || ![@"usage" isEqual:command[@"name"]]) return nil;

    NSISO8601DateFormatter *iso = [[NSISO8601DateFormatter alloc] init];
    NSISO8601DateFormatter *fractionalISO = [[NSISO8601DateFormatter alloc] init];
    fractionalISO.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
    NSMutableArray<NSDictionary *> *groups = [NSMutableArray array];
    for (id entry in CUBArray(CUBDictionary(command[@"data"])[@"groups"])) {
        NSDictionary *group = CUBDictionary(entry);
        NSString *name = [group[@"name"] isKindOfClass:NSString.class] ? group[@"name"] : nil;
        if (name.length == 0) continue;
        NSMutableDictionary *windows = [NSMutableDictionary dictionary];
        for (id bucketEntry in CUBArray(group[@"buckets"])) {
            NSDictionary *bucket = CUBDictionary(bucketEntry);
            NSString *window = bucket[@"window"];
            if (![@"5h" isEqual:window] && ![@"weekly" isEqual:window]) continue;
            if ([@YES isEqual:bucket[@"disabled"]]) {
                windows[window] = @{@"disabled": @YES};
                continue;
            }
            NSNumber *fraction = bucket[@"remaining_fraction"];
            if (![fraction isKindOfClass:NSNumber.class] ||
                CFGetTypeID((__bridge CFTypeRef)fraction) == CFBooleanGetTypeID()) continue;
            double remaining = fraction.doubleValue;
            if (!isfinite(remaining) || remaining < 0 || remaining > 1) continue;

            NSMutableDictionary *value = [@{@"remainingPercent": @(lround(remaining * 100))} mutableCopy];
            NSString *resetTime = bucket[@"reset_time"];
            if ([resetTime isKindOfClass:NSString.class]) {
                NSDate *reset = [iso dateFromString:resetTime] ?: [fractionalISO dateFromString:resetTime];
                if (reset) value[@"resetsAt"] = reset;
            }
            windows[window] = value;
        }
        if (windows.count) [groups addObject:@{@"name": name, @"windows": windows}];
    }
    return groups.count ? groups : nil;
}

static NSString *CUBAntigravityExecutable(void) {
    NSArray<NSString *> *paths = @[
        [NSHomeDirectory() stringByAppendingPathComponent:@".gemini/bin/agy"],
        [NSHomeDirectory() stringByAppendingPathComponent:@".local/bin/agy"],
        @"/opt/homebrew/bin/agy",
        @"/usr/local/bin/agy",
    ];
    for (NSString *path in paths) {
        if ([NSFileManager.defaultManager isExecutableFileAtPath:path]) return path;
    }
    return nil;
}

NSArray<NSDictionary *> *CUBFetchAntigravityUsage(NSString **message) {
    NSString *executable = CUBAntigravityExecutable();
    if (!executable) {
        if (message) *message = @"请安装并登录 Antigravity CLI";
        return nil;
    }

    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:executable];
    task.currentDirectoryURL = [NSURL fileURLWithPath:@"/" isDirectory:YES];
    // The built-in usage command reads quota without issuing a model request.
    task.arguments = @[@"--print", @"/usage", @"--output-format", @"json", @"--print-timeout", @"12s"];
    NSMutableDictionary *environment = [NSProcessInfo.processInfo.environment mutableCopy];
    environment[@"AGY_CLI_DISABLE_AUTO_UPDATE"] = @"true";
    environment[@"NO_COLOR"] = @"1";
    environment[@"TERM"] = @"dumb";
    task.environment = environment;
    NSPipe *pipe = [NSPipe pipe];
    task.standardInput = NSFileHandle.fileHandleWithNullDevice;
    task.standardOutput = pipe;
    task.standardError = NSFileHandle.fileHandleWithNullDevice;
    dispatch_semaphore_t exited = dispatch_semaphore_create(0);
    task.terminationHandler = ^(NSTask *finished) {
        (void)finished;
        dispatch_semaphore_signal(exited);
    };
    if (![task launchAndReturnError:NULL]) {
        if (message) *message = @"无法启动 Antigravity CLI";
        return nil;
    }

    // Bound both the process lifetime and the amount of output kept in memory.
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 15;
    NSMutableData *output = [NSMutableData data];
    struct pollfd descriptor = {.fd = pipe.fileHandleForReading.fileDescriptor, .events = POLLIN};
    BOOL reachedEOF = NO;
    for (;;) {
        NSTimeInterval remaining = deadline - NSProcessInfo.processInfo.systemUptime;
        if (remaining <= 0 || output.length > 256 * 1024) break;
        int ready = poll(&descriptor, 1, (int)ceil(remaining * 1000));
        if (ready < 0 && errno == EINTR) continue;
        if (ready <= 0) break;
        uint8_t bytes[4096];
        ssize_t count = read(descriptor.fd, bytes, sizeof(bytes));
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) {
            reachedEOF = count == 0;
            break;
        }
        [output appendBytes:bytes length:(NSUInteger)count];
    }
    NSTimeInterval remaining = MAX(0, deadline - NSProcessInfo.processInfo.systemUptime);
    if (!reachedEOF || dispatch_semaphore_wait(exited, dispatch_time(DISPATCH_TIME_NOW, remaining * NSEC_PER_SEC))) {
        if (task.running) [task terminate];
        if (message) *message = remaining == 0 ? @"读取超时 · 请刷新重试" : @"暂时无法读取额度";
        return nil;
    }
    if (task.terminationStatus != 0) {
        if (message) *message = @"读取失败 · 请检查 CLI 登录";
        return nil;
    }
    NSArray *groups = CUBParseAntigravityUsage(output);
    if (!groups && message) *message = @"没有可用额度 · 请检查 CLI 版本与账号";
    return groups;
}
