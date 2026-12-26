#import "bridging_header.h"
#import "bulk_session_lease.h"
#import "demo_target.h"
#import "remotecall/duo_milestone.h"
#import "remotecall/duo_worker_io.h"
#import "krw.h"
#import "rc_compat.h"
#import "remotecall.h"
#import <stdatomic.h>

static NSString *gDemoLastFailure;
static NSLock *gDemoFailureLock;

/* Over-the-air diagnostics: send the tail of Demo.log to a private ntfy topic
 * so failures can be inspected without a cable or local network access. */
static NSString *const kDemoOTALogURL =
    @"https://ntfy.sh/0x1break-log-8c4f2a91d7e35b6f";
static _Atomic int gDemoOTAInFlight;
static _Atomic int gDemoOTAPending;

void DemoUploadLogOTA(void)
{
    if (atomic_exchange(&gDemoOTAInFlight, 1)) {
        atomic_store(&gDemoOTAPending, 1);
        return;
    }
    NSString *path = [NSHomeDirectory()
        stringByAppendingPathComponent:@"Documents/Demo.log"];
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data.length) {
        atomic_store(&gDemoOTAInFlight, 0);
        return;
    }
    const NSUInteger maxBytes = 3800;
    if (data.length > maxBytes) {
        data = [data subdataWithRange:
            NSMakeRange(data.length - maxBytes, maxBytes)];
    }
    NSMutableURLRequest *request = [NSMutableURLRequest
        requestWithURL:[NSURL URLWithString:kDemoOTALogURL]];
    request.HTTPMethod = @"POST";
    request.timeoutInterval = 15;
    [request setValue:@"text/plain; charset=utf-8"
        forHTTPHeaderField:@"Content-Type"];
    [request setValue:@"0x1Break log" forHTTPHeaderField:@"Title"];
    request.HTTPBody = data;
    NSURLSessionDataTask *task = [NSURLSession.sharedSession
        dataTaskWithRequest:request
        completionHandler:^(NSData *body, NSURLResponse *response,
                            NSError *error) {
            if (error) {
                NSLog(@"[Demo] OTA upload error: %@",
                      error.localizedDescription);
            }
            atomic_store(&gDemoOTAInFlight, 0);
            if (atomic_exchange(&gDemoOTAPending, 0)) DemoUploadLogOTA();
        }];
    [task resume];
}

const char *DemoLastFailureText(void)
{
    static char buffer[1024];
    [gDemoFailureLock lock];
    NSString *line = [gDemoLastFailure copy];
    [gDemoFailureLock unlock];
    const char *utf8 = line.UTF8String ?: "";
    strlcpy(buffer, utf8, sizeof(buffer));
    return buffer;
}

static void DemoLog(NSString *line)
{
    NSLog(@"[Demo] %@", line);
    static NSFileHandle *handle;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gDemoFailureLock = [NSLock new];
        NSString *path = [NSHomeDirectory()
            stringByAppendingPathComponent:@"Documents/Demo.log"];
        [NSFileManager.defaultManager createFileAtPath:path
                                              contents:nil
                                            attributes:nil];
        handle = [NSFileHandle fileHandleForWritingAtPath:path];
        [handle seekToEndOfFile];
    });

    if ([line rangeOfString:@"fail" options:NSCaseInsensitiveSearch].location !=
        NSNotFound) {
        [gDemoFailureLock lock];
        gDemoLastFailure = [line copy];
        [gDemoFailureLock unlock];
    }

    NSData *data = [[line stringByAppendingString:@"\n"]
        dataUsingEncoding:NSUTF8StringEncoding];
    @try {
        [handle writeData:data];
    } @catch (__unused NSException *exception) {
    }

    BOOL failed = [line rangeOfString:@"fail"
                              options:NSCaseInsensitiveSearch].location !=
        NSNotFound;
    if (failed || [line containsString:@"RC DUO"] ||
        [line containsString:@"krw ready"] ||
        [line containsString:@"KASLR RESOLVED"] ||
        [line containsString:@"KRW_API INIT"] ||
        [line containsString:@"KRW POINTERS"]) {
        DemoUploadLogOTA();
    }
}

static void ReportRemoteCallStage(void (^report)(DemoPhase), NSInteger stage)
{
    switch (stage) {
        case 0: report(DemoPhaseFind); break;
        case 1: report(DemoPhaseRemoteCall); break;
        case 2: report(DemoPhaseRemoteCall2); break;
        case 3: report(DemoPhaseRemoteCall3); break;
        default: break;
    }
}

static BOOL RunDuo(void (^report)(DemoPhase))
{
    RCDuoWorkerIOPrepareLocalToken();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        RCDuoWorkerIOServer();
    });

    RCDuoWorkerIO io = {.fd = -1};
    NSError *error = nil;
    BOOL connected = RCDuoWorkerIOConnect(&io, NULL, &error);
    BOOL attached = connected && krw_duo_attach_worker_io(&io, &error);
    BOOL passed = attached && krw_duo_remote_call(^(NSInteger stage) {
        ReportRemoteCallStage(report, stage);
    }, ^(NSString *line) {
        DemoLog(line);
    }, &error);

    if (attached) krw_duo_detach_worker_io();
    if (io.fd >= 0 && !krw_duo_worker_io_quarantined()) {
        RCDuoWorkerIOQuiesce(&io, NULL);
        RCDuoWorkerIOClose(&io);
    }
    if (!passed) {
        DemoLog([NSString stringWithFormat:@"Duo RemoteCall failed: %@",
            error.localizedDescription ?: @"unknown error"]);
    }
    return passed;
}

static BOOL RunLegacy(KRWInfo info, void (^report)(DemoPhase))
{
    rc_compat_init(info.kernelSlide);

    NSString *error = nil;
    if (!RCBulkSessionBegin(&error)) {
        DemoLog([NSString stringWithFormat:
            @"bulk session begin failed; reboot before retrying: %@", error]);
        return NO;
    }

    int status = rc_run(^(NSInteger stage) {
        ReportRemoteCallStage(report, stage);
    });

    NSString *endError = nil;
    if (!RCBulkSessionEnd(&endError)) {
        DemoLog([NSString stringWithFormat:
            @"bulk session end failed; reboot before retrying: %@", endError]);
        return NO;
    }
    if (status != 0) {
        DemoLog([NSString stringWithFormat:@"RemoteCall failed: %d", status]);
        return NO;
    }
    return YES;
}

void RemoteCallRun(void (^phase)(DemoPhase))
{
    void (^report)(DemoPhase) = [phase copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *machine = nil;
        NSString *build = nil;
        RCDemoTarget target = RCDemoCurrentTarget(&machine, &build);
        if (target == RCDemoTargetUnsupported) {
            DemoLog([NSString stringWithFormat:@"unsupported target %@/%@",
                machine, build]);
            report(DemoPhaseFailed);
            return;
        }

        if (target == RCDemoTargetLegacy24B156) {
            NSString *error = nil;
            if (!RCBulkSessionAdmit(&error)) {
                DemoLog(error);
                report(DemoPhaseFailed);
                return;
            }
        }

        report(DemoPhaseKASLR);
        int status = krw_init(^(NSString *line) {
            DemoLog(line);
            if ([line containsString:@"KASLR RESOLVED"] ||
                [line containsString:@"KASLR CACHE HIT"]) {
                report(DemoPhaseExploit);
            }
        });
        if (status != KRWStatusOK) {
            DemoLog([NSString stringWithFormat:@"krw_init failed: %@",
                krw_last_error()]);
            report(DemoPhaseFailed);
            return;
        }

        KRWInfo info = krw_info();
        DemoLog([NSString stringWithFormat:@"krw ready slide=%#llx base=%#llx",
            info.kernelSlide, info.kernelBase]);

        BOOL x1RemoteCall = target == RCDemoTargetDuo24A94425 ||
            target == RCDemoTargetX1Phone24A446;
        BOOL passed = x1RemoteCall ? RunDuo(report) :
            RunLegacy(info, report);
        report(passed ? DemoPhaseDone : DemoPhaseFailed);
    });
}
