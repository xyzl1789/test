#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^IshRuntimeGuestPTYExitHandler)(int pid, int status);

/// Native iSH guest terminal. The input and output descriptors are separate:
/// write user bytes to inputDescriptor and read guest stdout/stderr from
/// outputDescriptor. Both guest stdout and stderr are attached to the guest
/// pseudo-terminal, matching an interactive shell.
@interface IshRuntimeGuestPTY : NSObject

@property(nonatomic, readonly) int inputDescriptor;
@property(nonatomic, readonly) int outputDescriptor;
@property(nonatomic, readonly) int guestPID;
@property(nonatomic, readonly) int exitStatus;
@property(nonatomic, readonly, getter=isRunning) BOOL running;

- (BOOL)startCommand:(NSArray<NSString *> *)command
         environment:(nullable NSDictionary<NSString *, NSString *> *)environment
            columns:(NSUInteger)columns
               rows:(NSUInteger)rows
             onExit:(nullable IshRuntimeGuestPTYExitHandler)onExit
              error:(NSError **)error;
- (void)writeInput:(NSData *)data;
- (void)resizeColumns:(NSUInteger)columns rows:(NSUInteger)rows;
- (void)stop;

@end

NS_ASSUME_NONNULL_END
