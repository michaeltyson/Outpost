#import "registry.h"
#import "login.h"
#include <fcntl.h>
#include <signal.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

static volatile sig_atomic_t stopping;
static void stop(int sig) { (void)sig; stopping = 1; }

static NSDictionary *object(NSData *data) {
    id value = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

static NSDictionary *readPrivate(int directory, const char *name) {
    int fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) return nil;
    struct stat info;
    NSDictionary *result = nil;
    if (!fstat(fd, &info) && S_ISREG(info.st_mode) && info.st_uid == getuid() &&
        !(info.st_mode & 077) && info.st_size > 0 && info.st_size <= 65536) {
        NSMutableData *data = [NSMutableData dataWithLength:info.st_size];
        if (read(fd, data.mutableBytes, data.length) == info.st_size) result = object(data);
    }
    close(fd);
    return result;
}

static BOOL sameDirectory(int parent, const char *path, int opened, mode_t forbidden) {
    struct stat current, original;
    return !fstat(opened, &original) && !fstatat(parent, path, &current, AT_SYMLINK_NOFOLLOW)
        && S_ISDIR(current.st_mode) && current.st_uid == getuid() && !(current.st_mode & forbidden)
        && current.st_dev == original.st_dev && current.st_ino == original.st_ino;
}

static NSDictionary *permission(const char *path, int root, int folder) {
    if (!sameDirectory(AT_FDCWD, path, root, 022) || !sameDirectory(root, "terminal", folder, 077))
        return nil;
    NSDictionary *grant = readPrivate(folder, "grant.json");
    if (!grant) return nil;
    for (NSString *key in @[@"generation", @"credential", @"macDeviceId",
                            @"macIdentityPublicKey", @"phoneDeviceId", @"phoneIdentityPublicKey"]) {
        if (![grant[key] isKindOfClass:NSString.class] || ![grant[key] length]) return nil;
    }
    if ([grant[@"credential"] length] != 64 || ![grant[@"version"] isEqual:@1]) return nil;
    NSDictionary *state = readPrivate(root, "device-state.json");
    NSDictionary *expected = @{grant[@"phoneDeviceId"]:grant[@"phoneIdentityPublicKey"]};
    if (![expected isEqual:state[@"trustedPhones"]] ||
        ![grant[@"macDeviceId"] isEqual:state[@"macDeviceId"]] ||
        ![grant[@"macIdentityPublicKey"] isEqual:state[@"macIdentityPublicKey"]]) return nil;
    return grant;
}

static int listenPrivate(int folder) {
    if (fchdir(folder) || flock(folder, LOCK_EX | LOCK_NB)) return -1;
    struct sockaddr_un address = {.sun_family = AF_UNIX, .sun_path = "host.sock"};
    struct stat info;
    if (!lstat(address.sun_path, &info)) {
        if (!S_ISSOCK(info.st_mode) || info.st_uid != getuid() || unlink(address.sun_path)) return -1;
    } else if (errno != ENOENT) return -1;
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    if (bind(fd, (struct sockaddr *)&address, sizeof(address)) || chmod(address.sun_path, 0600)
        || listen(fd, 4) || fcntl(fd, F_SETFL, O_NONBLOCK)) {
        close(fd);
        return -1;
    }
    return fd;
}

static int acceptPrivate(int listener) {
    int fd = accept(listener, NULL, NULL);
    if (fd < 0) return -1;
    uid_t uid;
    gid_t gid;
    if (getpeereid(fd, &uid, &gid) || uid != getuid() || fcntl(fd, F_SETFL, O_NONBLOCK)) {
        close(fd);
        return -1;
    }
    return fd;
}

// One ordered request at a time. Slow clients never block PTY servicing.
static void serve(const char *path, int root, int folder, int listener, NSDictionary *grant) {
    TerminalRegistry *host = [[TerminalRegistry alloc] initWithLauncher:terminal_login];
    int peer = -1;
    BOOL authenticated = NO;
    NSMutableData *input = [NSMutableData data];
    NSData *output = nil;
    size_t sent = 0;
    uint64_t deadline = 0, check = 0;
    while (!stopping) @autoreleasepool {
        struct pollfd fd = {.fd = peer < 0 ? listener : peer, .events = output ? POLLOUT : POLLIN};
        int ready = poll(&fd, 1, 5);
        if (ready < 0 && errno != EINTR) break;
        uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC);
        if (now >= check || ready > 0) {
            if (![grant isEqual:permission(path, root, folder)]) break;
            check = now + 50000000;
        }
        if (peer < 0) {
            if (fd.revents & POLLIN) {
                peer = acceptPrivate(listener);
                deadline = now + 2000000000;
            }
        } else if ((fd.revents & (POLLERR | POLLHUP | POLLNVAL)) ||
                   now >= deadline) {
            goto disconnect;
        } else if (output && (fd.revents & POLLOUT)) {
            ssize_t n = write(peer, (const uint8_t *)output.bytes + sent, output.length - sent);
            if (n > 0) sent += n;
            else if (errno != EAGAIN && errno != EINTR) goto disconnect;
            if (sent == output.length) {
                output = nil;
                sent = 0;
                // Bridge heartbeat keeps an idle attachment alive.
                deadline = now + 10000000000ULL;
            }
        } else if (!output && (fd.revents & POLLIN)) {
            uint8_t buffer[8192];
            ssize_t n = read(peer, buffer, sizeof(buffer));
            if (n <= 0) goto disconnect;
            if (!input.length && authenticated) deadline = now + 2000000000;
            if (input.length + n > 32768) goto disconnect;
            [input appendBytes:buffer length:n];
            if (memchr(buffer, '\n', n)) {
                NSDictionary *request = object(input);
                if (!request) goto disconnect;
                NSDictionary *response;
                if (!authenticated) {
                    if (![grant[@"credential"] isEqual:request[@"credential"]] ||
                        ![grant[@"generation"] isEqual:request[@"generation"]]) goto disconnect;
                    authenticated = YES;
                    response = @{@"version":@1};
                } else {
                    response = [request[@"op"] isEqual:@"ping"] ? @{@"version":@1} : [host request:request];
                }
                [input setLength:0];
                NSMutableData *body = [[NSJSONSerialization dataWithJSONObject:response options:0 error:nil] mutableCopy];
                if (!body || body.length >= 32768) goto disconnect;
                [body appendBytes:"\n" length:1];
                output = body;
                deadline = now + 2000000000;
            }
        }
        [host pump];
        continue;
disconnect:
        [host detachAll];
        close(peer);
        peer = -1;
        authenticated = NO;
        output = nil;
        sent = 0;
        [input setLength:0];
        [host pump];
    }
    if (peer >= 0) close(peer);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 2 || argv[1][0] != '/' || !getuid() || getuid() != geteuid()) return 1;
        mode_t shellMask = umask(077);
        int flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC;
        int root = open(argv[1], flags);
        int folder = openat(root, "terminal", flags);
        struct stat info;
        if (root < 0 || folder < 0 || fstat(root, &info) || info.st_uid != getuid() ||
            (info.st_mode & 022) || fstat(folder, &info) || info.st_uid != getuid() ||
            (info.st_mode & 077)) return 1;
        NSDictionary *grant = permission(argv[1], root, folder);
        if (!grant) return 1;
        signal(SIGPIPE, SIG_IGN);
        signal(SIGTERM, stop);
        signal(SIGINT, stop);
        int listener = listenPrivate(folder);
        if (listener < 0) return 1;
        umask(shellMask);
        serve(argv[1], root, folder, listener, grant);
        unlink("host.sock");
        close(listener);
        close(folder);
        close(root);
    }
    return 0;
}
