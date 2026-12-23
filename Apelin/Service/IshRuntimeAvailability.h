#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Native iSH runtime link probe. The current app returns NO until the fixed
/// OpenMinis/iSH archives are linked by the Xcode build.
FOUNDATION_EXPORT BOOL IshRuntimeNativeArtifactLinked(void);
FOUNDATION_EXPORT const char *IshRuntimeNativeArtifactRevision(void);

NS_ASSUME_NONNULL_END
