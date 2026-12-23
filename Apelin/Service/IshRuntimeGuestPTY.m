#import "IshRuntimeGuestPTY.h"
#import "IshRuntimeAvailability.h"

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <sys/socket.h>
#include <unistd.h>

#if __has_include("kernel/calls.h") && __has_include("kernel/init.h") && __has_include("fs/tty.h")
#define ISH_GUEST_PTY_HEADERS_AVAILABLE 1
#define ISH_INTERNAL 1
#include "kernel/calls.h"
#include "kernel/init.h"
#include "kernel/task.h"
#include "fs/devices.h"
#include "fs/tty.h"
#undef ISH_INTERNAL
#else
#define ISH_GUEST_PTY_HEADERS_AVAILABLE 0
#endif

static NSString *const IshRuntimePTYErrorDomain = @"com.xyzl.apelin.test.ish-pty";

@interface IshRuntimeGuestPTY () {
    int _inputGuest;
    int _outputGuest;
#if ISH_GUEST_PTY_HEADERS_AVAILABLE
    struct tty *_tty;
    struct task *_task;
#endif
    dispatch_source_t _inputSource;
}
@property(nonatomic, readwrite) int inputDescriptor;
@property(nonatomic, readwrite) int outputDescriptor;
@property(nonatomic, readwrite) int guestPID;
@property(nonatomic, readwrite) int exitStatus;
@property(nonatomic, readwrite, getter=isRunning) BOOL running;
@property(nonatomic, copy, nullable) IshRuntimeGuestPTYExitHandler onExit;
@end

#if ISH_GUEST_PTY_HEADERS_AVAILABLE
static __weak IshRuntimeGuestPTY *ish_active_pty;
static void ish_guest_exit_hook(struct task *task, int code) {
    IshRuntimeGuestPTY *bridge = ish_active_pty;
    if (bridge == nil || task == NULL || task->pid != bridge.guestPID) return;
    bridge.exitStatus = code;
    bridge.running = NO;
    IshRuntimeGuestPTYExitHandler handler = bridge.onExit;
    if (handler != nil) {
        int pid = task->pid;
        dispatch_async(dispatch_get_main_queue(), ^{ handler(pid, code); });
    }
}
#endif

#if ISH_GUEST_PTY_HEADERS_AVAILABLE
static int ish_pty_write(struct tty *tty, const void *bytes, size_t length, bool blocking) {
    (void)blocking;
    IshRuntimeGuestPTY *bridge = (__bridge IshRuntimeGuestPTY *)tty->data;
    if (bridge == nil || bridge->_outputGuest < 0) return (int)length;
    const char *cursor = bytes;
    size_t sent = 0;
    while (sent < length) {
        ssize_t count = write(bridge->_outputGuest, cursor + sent, length - sent);
        if (count > 0) { sent += (size_t)count; continue; }
        if (count < 0 && errno == EINTR) continue;
        if (count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) continue;
        break;
    }
    return (int)sent;
}

static int ish_pty_init(struct tty *tty) { (void)tty; return 0; }
static void ish_pty_cleanup(struct tty *tty) { (void)tty; }
static struct tty_driver_ops ish_pty_ops = {
    .init = ish_pty_init,
    .write = ish_pty_write,
    .cleanup = ish_pty_cleanup,
};
static struct tty_driver ish_pty_driver = { .ops = &ish_pty_ops };
#endif

@implementation IshRuntimeGuestPTY

- (instancetype)init {
    if ((self = [super init])) {
        _inputGuest = -1;
        _outputGuest = -1;
        _inputDescriptor = -1;
        _outputDescriptor = -1;
        _guestPID = -1;
        _exitStatus = -1;
    }
    return self;
}

- (BOOL)fail:(NSError **)error code:(NSInteger)code message:(NSString *)message {
    if (error != NULL) {
        *error = [NSError errorWithDomain:IshRuntimePTYErrorDomain
                                      code:code
                                  userInfo:@{NSLocalizedDescriptionKey: message}];
    }
    return NO;
}

- (BOOL)startCommand:(NSArray<NSString *> *)command
         environment:(NSDictionary<NSString *,NSString *> *)environment
            columns:(NSUInteger)columns
               rows:(NSUInteger)rows
              onExit:(IshRuntimeGuestPTYExitHandler)onExit
              error:(NSError **)error {
    if (!IshRuntimeNativeArtifactLinked()) return [self fail:error code:1 message:@"iSH native artifact 尚未链接"];
#if !ISH_GUEST_PTY_HEADERS_AVAILABLE
    return [self fail:error code:2 message:@"iSH native PTY headers 未进入当前编译目标"];
#else
    if (self.running) return [self fail:error code:3 message:@"iSH guest PTY 已在运行"];
    if (command.count == 0) return [self fail:error code:4 message:@"iSH guest 启动命令为空"];
    self.onExit = onExit;
    self.exitStatus = -1;

    int inputPair[2] = {-1, -1};
    int outputPair[2] = {-1, -1};
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, inputPair) != 0 ||
        socketpair(AF_UNIX, SOCK_STREAM, 0, outputPair) != 0) {
        if (inputPair[0] >= 0) { close(inputPair[0]); close(inputPair[1]); }
        if (outputPair[0] >= 0) { close(outputPair[0]); close(outputPair[1]); }
        return [self fail:error code:5 message:@"无法创建 iSH guest stdio socket"];
    }
    _inputDescriptor = inputPair[0];
    _inputGuest = inputPair[1];
    _outputGuest = outputPair[0];
    _outputDescriptor = outputPair[1];
    int noSigPipe = 1;
    setsockopt(_inputDescriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, sizeof(noSigPipe));
    setsockopt(_outputDescriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, sizeof(noSigPipe));

    _tty = pty_open_fake(&ish_pty_driver);
    if (IS_ERR(_tty)) {
        [self stop];
        return [self fail:error code:6 message:@"无法创建 iSH guest pseudo-terminal"];
    }
    _tty->data = (__bridge void *)self;
    tty_set_winsize(_tty, (struct winsize_){.col = (word_t)columns, .row = (word_t)rows});

    _inputSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)_inputGuest, 0,
                                          dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0));
    dispatch_source_set_event_handler(_inputSource, ^{
        char buffer[4096];
        ssize_t count = read(self->_inputGuest, buffer, sizeof(buffer));
        if (count > 0) {
            tty_input(self->_tty, buffer, (size_t)count, false);
        } else if (count == 0 || (count < 0 && errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK)) {
            dispatch_source_cancel(self->_inputSource);
        }
    });
    dispatch_source_set_cancel_handler(_inputSource, ^{ close(self->_inputGuest); self->_inputGuest = -1; });
    dispatch_resume(_inputSource);

    struct task *saved = current;
    int childError = become_new_init_child();
    if (childError < 0) {
        current = saved;
        [self stop];
        return [self fail:error code:childError message:@"become_new_init_child 失败"];
    }
    _task = current;
    char stdioPath[64];
    snprintf(stdioPath, sizeof(stdioPath), "/dev/pts/%d", _tty->num);
    childError = create_stdio(stdioPath, TTY_PSEUDO_SLAVE_MAJOR, _tty->num);
    if (childError < 0) {
        current = saved;
        [self stop];
        return [self fail:error code:childError message:@"无法绑定 iSH guest stdin/stdout/stderr"];
    }

    NSUInteger count = command.count;
    const char *argv[count + 1];
    for (NSUInteger index = 0; index < count; index++) argv[index] = command[index].UTF8String;
    argv[count] = NULL;
    NSMutableString *envString = [NSMutableString stringWithString:@"TERM=xterm-256color\0HOME=/root\0PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\0"];
    [environment enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSString *value, BOOL *stop) {
        (void)stop;
        [envString appendFormat:@"%@=%@\0", key, value];
    }];
    [envString appendString:@"\0"];
    childError = do_execve(argv[0], count, argv, envString.UTF8String);
    if (childError < 0) {
        current = saved;
        [self stop];
        return [self fail:error code:childError message:@"iSH guest do_execve 失败"];
    }
    self.guestPID = _task->pid;
    ish_active_pty = self;
    exit_hook = ish_guest_exit_hook;
    int startError = task_start(_task);
    current = saved;
    if (startError < 0) {
        [self stop];
        return [self fail:error code:startError message:@"iSH guest task_start 失败"];
    }
    self.running = YES;
    return YES;
#endif
}

- (void)writeInput:(NSData *)data {
    if (data.length == 0 || _inputDescriptor < 0) return;
    const uint8_t *bytes = data.bytes;
    size_t sent = 0;
    while (sent < data.length) {
        ssize_t count = write(_inputDescriptor, bytes + sent, data.length - sent);
        if (count > 0) { sent += (size_t)count; continue; }
        if (count < 0 && errno == EINTR) continue;
        break;
    }
}

- (void)resizeColumns:(NSUInteger)columns rows:(NSUInteger)rows {
#if ISH_GUEST_PTY_HEADERS_AVAILABLE
    if (_tty != NULL) {
        tty_set_winsize(_tty, (struct winsize_){.col = (word_t)columns, .row = (word_t)rows});
    }
#else
    (void)columns; (void)rows;
#endif
}

- (void)stop {
#if ISH_GUEST_PTY_HEADERS_AVAILABLE
    if (ish_active_pty == self) ish_active_pty = nil;
    if (_tty != NULL) {
        tty_hangup(_tty);
        _tty = NULL;
    }
#endif
    if (_inputSource != nil) {
        dispatch_source_cancel(_inputSource);
        _inputSource = nil;
    }
    if (_outputGuest >= 0) { close(_outputGuest); _outputGuest = -1; }
    if (_inputDescriptor >= 0) { close(_inputDescriptor); _inputDescriptor = -1; }
    if (_outputDescriptor >= 0) { close(_outputDescriptor); _outputDescriptor = -1; }
    self.running = NO;
}

- (void)dealloc { [self stop]; }

@end
