#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, IshRuntimeBootStatus) {
    IshRuntimeBootStatusUnavailable = 0,
    IshRuntimeBootStatusStopped,
    IshRuntimeBootStatusPrepared,
    IshRuntimeBootStatusBooted,
    IshRuntimeBootStatusFailed,
};

FOUNDATION_EXPORT IshRuntimeBootStatus IshRuntimeBootStatusCurrent(void);
FOUNDATION_EXPORT BOOL IshRuntimeBoot(NSString *rootfsPath, NSString *appDataPath, NSError **error);
/// Stops the host data bind mount. The iSH kernel has no public teardown API;
/// the mounted guest remains in this process until the process exits.
FOUNDATION_EXPORT void IshRuntimeStop(void);
FOUNDATION_EXPORT NSString *IshRuntimeBootStatusMessage(void);

NS_ASSUME_NONNULL_END
