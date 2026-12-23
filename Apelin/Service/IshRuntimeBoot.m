#import "IshRuntimeBoot.h"
#import "IshRuntimeAvailability.h"

#include <errno.h>
#include <sys/stat.h>

#if __has_include("kernel/init.h") && __has_include("fs/fake.h")
#define ISH_RUNTIME_HEADERS_AVAILABLE 1
#define ISH_INTERNAL 1
#include "kernel/init.h"
#include "fs/fake.h"
#undef ISH_INTERNAL
extern const struct fs_ops fakefs;
extern void FsInitialize(void);
extern void FsApplyOverlay(void);
#else
#define ISH_RUNTIME_HEADERS_AVAILABLE 0
#endif

static NSString *const IshRuntimeErrorDomain = @"com.xyzl.apelin.test.ish-runtime";
static NSString *const IshRuntimeBindPath = @"/mnt/apelin";

static NSObject *ish_lock(void) {
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}

static IshRuntimeBootStatus ish_status = IshRuntimeBootStatusStopped;
static NSString *ish_status_message = @"未启动";
static BOOL ish_root_mounted = NO;
static BOOL ish_data_bound = NO;

static BOOL ish_fail(NSError **error, NSInteger code, NSString *message) {
    ish_status = IshRuntimeBootStatusFailed;
    ish_status_message = [message copy];
    if (error != NULL) {
        *error = [NSError errorWithDomain:IshRuntimeErrorDomain
                                      code:code
                                  userInfo:@{NSLocalizedDescriptionKey: message}];
    }
    return NO;
}

IshRuntimeBootStatus IshRuntimeBootStatusCurrent(void) {
    @synchronized (ish_lock()) {
        return ish_status;
    }
}

NSString *IshRuntimeBootStatusMessage(void) {
    @synchronized (ish_lock()) {
        return [ish_status_message copy];
    }
}

BOOL IshRuntimeBoot(NSString *rootfsPath, NSString *appDataPath, NSError **error) {
    @synchronized (ish_lock()) {
        if (!IshRuntimeNativeArtifactLinked()) {
            return ish_fail(error, 1, @"iSH native artifact 尚未链接");
        }
#if !ISH_RUNTIME_HEADERS_AVAILABLE
        return ish_fail(error, 2, @"iSH native headers 未进入当前编译目标");
#else
        if (ish_root_mounted) {
            if (!ish_data_bound) {
                int bindError = fakefs_bind_mount(IshRuntimeBindPath.UTF8String,
                                                  appDataPath.fileSystemRepresentation,
                                                  false);
                if (bindError < 0) {
                    return ish_fail(error, bindError, [NSString stringWithFormat:@"fakefs bind mount 失败：%d", bindError]);
                }
                ish_data_bound = YES;
            }
            ish_status = IshRuntimeBootStatusBooted;
            ish_status_message = @"iSH guest 已启动";
            return YES;
        }

        BOOL directory = NO;
        if (![[NSFileManager defaultManager] fileExistsAtPath:rootfsPath isDirectory:&directory] || !directory) {
            return ish_fail(error, 3, @"iSH rootfs 数据目录不存在");
        }
        directory = NO;
        if (![[NSFileManager defaultManager] fileExistsAtPath:appDataPath isDirectory:&directory] || !directory) {
            return ish_fail(error, 4, @"iSH App 数据目录不存在");
        }
        ish_status = IshRuntimeBootStatusPrepared;
        ish_status_message = @"正在挂载 iSH rootfs";

        int mountError = mount_root(&fakefs, rootfsPath.fileSystemRepresentation);
        if (mountError < 0) {
            return ish_fail(error, mountError, [NSString stringWithFormat:@"mount_root 失败：%d", mountError]);
        }
        ish_root_mounted = YES;
        fakefs_set_rootfs_data_path(rootfsPath.fileSystemRepresentation);

        int processError = become_first_process();
        if (processError < 0) {
            return ish_fail(error, processError, [NSString stringWithFormat:@"become_first_process 失败：%d", processError]);
        }

        FsInitialize();
        FsApplyOverlay();

        int bindError = fakefs_bind_mount(IshRuntimeBindPath.UTF8String,
                                          appDataPath.fileSystemRepresentation,
                                          false);
        if (bindError < 0) {
            return ish_fail(error, bindError, [NSString stringWithFormat:@"fakefs bind mount 失败：%d", bindError]);
        }
        ish_data_bound = YES;
        ish_status = IshRuntimeBootStatusBooted;
        ish_status_message = @"iSH guest rootfs 已挂载，fakefs 数据目录已绑定";
        return YES;
#endif
    }
}

void IshRuntimeStop(void) {
    @synchronized (ish_lock()) {
#if ISH_RUNTIME_HEADERS_AVAILABLE
        if (ish_data_bound) {
            fakefs_bind_unmount(IshRuntimeBindPath.UTF8String);
            ish_data_bound = NO;
        }
#endif
        if (ish_root_mounted) {
            ish_status = IshRuntimeBootStatusStopped;
            ish_status_message = @"iSH 数据 bind mount 已解除；guest 内核将在进程退出时结束";
        }
    }
}
