#import "IshRuntimeAvailability.h"

BOOL IshRuntimeNativeArtifactLinked(void) {
#if defined(ISH_NATIVE_RUNTIME_LINKED) && ISH_NATIVE_RUNTIME_LINKED
    return YES;
#else
    return NO;
#endif
}

const char *IshRuntimeNativeArtifactRevision(void) {
#if defined(ISH_NATIVE_RUNTIME_LINKED) && ISH_NATIVE_RUNTIME_LINKED
    return "OpenMinis-91901db77349579890c2449d607a19e93caf5274/ish-arm64-8a61cd5d3a6e226d6a56cfd556123b8658225f69";
#else
    return "unlinked";
#endif
}
