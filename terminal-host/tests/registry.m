#import "../registry.h"
#import "../screen.h"
#include <assert.h>
#include <unistd.h>

@interface TimedRegistry : TerminalRegistry
@property NSTimeInterval now;
@end
@implementation TimedRegistry
- (NSTimeInterval)ticketTime { return _now; }
@end

static int launches;
static TerminalSession *fixture(const char *cwd, uint16_t columns, uint16_t rows) {
    launches++;
    char *args[] = {"sh", "-c", "printf finished; exit 42", NULL};
    char *env[] = {"PATH=/bin:/usr/bin", NULL};
    return session_spawn(cwd, "/bin/sh", args, env, columns, rows);
}

static TerminalSession *reader(const char *cwd, uint16_t columns, uint16_t rows) {
    char *args[] = {"sh", "-c", "exec cat >/dev/null", NULL};
    char *env[] = {"PATH=/bin:/usr/bin", NULL};
    return session_spawn(cwd, "/bin/sh", args, env, columns, rows);
}

static void testPaste(void) {
    TimedRegistry *host = [[TimedRegistry alloc] initWithLauncher:reader];
    NSMutableDictionary *m = [@{@"op":@"reserveMutation", @"mutation":@"create", @"host":host.hostID,
                                 @"columns":@80, @"rows":@24, @"cwd":@"/private/tmp"} mutableCopy];
    m[@"ticket"] = [host request:m][@"ticket"];
    m[@"op"] = @"create";
    m[@"session"] = [host request:m][@"session"];
    m[@"op"] = @"attach";
    m[@"lease"] = [host request:m][@"lease"];
    assert(m[@"lease"]);
    m[@"op"] = @"pasteBegin";
    m[@"total"] = @1048577;
    assert([[host request:m][@"error"] isEqual:@"invalidPaste"]);
    m[@"total"] = @2;
    m[@"sequence"] = @"1";
    for (int i = 0; i < 6; ++i) {
        m[@"op"] = @"pasteBegin";
        m[@"paste"] = [host request:m][@"paste"];
        assert(m[@"paste"]);
        m[@"op"] = @"pasteChunk";
        m[@"offset"] = @0;
        m[@"data"] = @"wg=="; // First byte of a two-byte UTF-8 character.
        assert([[host request:m][@"offset"] isEqual:@1]);
        if (i == 0) {
            assert([[host request:m][@"error"] isEqual:@"invalidPaste"]);
            continue;
        }
        if (i == 1) {
            host.now += 30;
            assert([[host request:m][@"error"] isEqual:@"expired"]);
            continue;
        }
        if (i == 2) {
            m[@"op"] = @"pasteCancel";
            assert(![host request:m][@"error"]);
            continue;
        }
        m[@"offset"] = @1;
        m[@"data"] = i == 3 ? @"mw==" : i == 4 ? @"QQ==" : @"ow=="; // C1 CSI, malformed, pound sign.
        assert([[host request:m][@"offset"] isEqual:@2]);
        m[@"op"] = @"pasteCommit";
        NSDictionary *result = [host request:m];
        if (i < 5) assert([result[@"error"] isEqual:@"invalidPaste"]);
        else assert([result[@"state"] isEqual:@"pending"]);
        assert([[host request:m][@"error"] isEqual:@"expired"]);
    }
    NSString *prior = m[@"paste"];
    m[@"op"] = @"pasteCancel";
    assert([[[host request:m] objectForKey:@"state"] isEqual:@"cancelled"]);
    m[@"op"] = @"pasteBegin";
    m[@"paste"] = [host request:m][@"paste"];
    m[@"op"] = @"pasteChunk";
    m[@"offset"] = @0;
    m[@"data"] = @"b2s=";
    assert([[host request:m][@"offset"] isEqual:@2]);
    m[@"op"] = @"pasteCommit";
    m[@"sequence"] = @"2";
    assert([[host request:m][@"state"] isEqual:@"pending"]);
    m[@"op"] = @"pasteCancel";
    NSString *second = m[@"paste"];
    m[@"paste"] = prior;
    assert([[host request:m][@"error"] isEqual:@"expired"]);
    m[@"op"] = @"status";
    assert([[host request:m][@"state"] isEqual:@"pending"]);
    while ([[host request:m][@"state"] isEqual:@"pending"]) [host pump];
    m[@"op"] = @"input";
    m[@"text"] = @"x";
    m[@"sequence"] = @"3";
    assert([[host request:m][@"state"] isEqual:@"pending"]);
    m[@"op"] = @"pasteCancel";
    m[@"paste"] = second;
    assert([[host request:m][@"error"] isEqual:@"expired"]);
    [host detachAll];
}

static TerminalSession *writer(const char *cwd, uint16_t columns, uint16_t rows) {
    char *args[] = {"sh", "-c", "i=1; while [ $i -le 90 ]; do echo row$i; i=$((i+1)); done", NULL};
    char *env[] = {"PATH=/bin:/usr/bin", NULL};
    if (columns == 8) args[2] = "exec /usr/bin/perl -e 'print \"x\" x 500000'";
    return session_spawn(cwd, "/bin/sh", args, env, columns, rows);
}

static void testHistory(BOOL clipped) {
    TerminalRegistry *host = [[TerminalRegistry alloc] initWithLauncher:writer];
    NSMutableDictionary *m = [@{@"op":@"reserveMutation", @"mutation":@"create", @"host":host.hostID,
                                 @"columns":clipped ? @8 : @32, @"rows":@4, @"cwd":@"/private/tmp"} mutableCopy];
    m[@"ticket"] = [host request:m][@"ticket"];
    m[@"op"] = @"create";
    m[@"session"] = [host request:m][@"session"];
    assert(m[@"session"]);
    while ([host request:@{@"op":@"list"}][@"sessions"][0][@"status"] == NSNull.null) {
        [host pump];
        usleep(1000);
    }
    m[@"op"] = @"attach";
    m[@"lease"] = [host request:m][@"lease"];
    m[@"op"] = @"snapshot";
    NSDictionary *snapshot = [host request:m];
    m[@"ack"] = snapshot[@"snapshot"];
    m[@"baseRevision"] = @"wrong";
    snapshot = [host request:m];
    assert(snapshot[@"page"] && !snapshot[@"unchanged"]);
    m[@"op"] = @"status";
    assert([[host request:m][@"revision"] isEqual:snapshot[@"revision"]]);
    if (clipped) {
        assert([snapshot[@"history"][@"clipped"] boolValue]);
        assert(snapshot[@"history"][@"grapheme"] == NSNull.null);
        m[@"op"] = @"history";
        m[@"before"] = snapshot[@"history"][@"live"];
        m[@"part"] = snapshot[@"history"][@"part"];
        m[@"revision"] = @"0";
        assert([[host request:m][@"error"] isEqual:@"historyUnavailable"]);
        m[@"head"] = @"wrong";
        assert([[host request:m][@"error"] isEqual:@"historyUnavailable"]);
        m[@"head"] = snapshot[@"history"][@"head"];
        assert([[host request:m][@"head"] isEqual:m[@"head"]]);
        m[@"revision"] = snapshot[@"revision"];
        for (int i = 0; i < 2; i++) {
            NSDictionary *page = [host request:m];
            assert([page[@"more"] boolValue] && [page[@"line"] isEqual:m[@"before"]]);
            assert([page[@"part"] intValue] == [m[@"part"] intValue] - 64);
            m[@"part"] = page[@"part"];
        }
        return;
    }
    assert([snapshot[@"history"][@"live"] isEqual:@"88"]);
    m[@"op"] = @"history";
    m[@"before"] = @"88";
    m[@"part"] = @0;
    m[@"from"] = @"12";
    assert([[host request:m][@"error"] isEqual:@"historyUnavailable"]);
    [m removeObjectForKey:@"before"];
    m[@"until"] = @"14";
    m[@"untilPart"] = @0;
    NSDictionary *direct = [host request:m];
    assert([direct[@"page"][@"geometry"][1] isEqual:@2]);
    assert(CFGetTypeID((__bridge CFTypeRef)direct[@"more"]) == CFBooleanGetTypeID());
    assert(CFGetTypeID((__bridge CFTypeRef)direct[@"clipped"]) == CFBooleanGetTypeID());
    assert([direct[@"line"] isEqual:@"12"] && [direct[@"more"] boolValue]);
    assert([direct[@"page"][@"cells"][0][1] isEqual:@"row12"]);
    m[@"from"] = @"88";
    assert([[host request:m][@"error"] isEqual:@"historyUnavailable"]);
    [m removeObjectForKey:@"from"];
    m[@"before"] = @"88";
    NSDictionary *recent = [host request:m];
    assert([recent[@"line"] isEqual:@"24"] && [recent[@"more"] boolValue]);
    m[@"op"] = @"page";
    m[@"snapshot"] = recent[@"snapshot"];
    m[@"offset"] = @32;
    assert([[host request:m][@"cells"][0][1] isEqual:@"row25"]);
    m[@"op"] = @"history";
    m[@"before"] = recent[@"line"];
    NSDictionary *oldest = [host request:m];
    assert([oldest[@"line"] isEqual:@"1"] && ![oldest[@"more"] boolValue]);
    m[@"op"] = @"page";
    assert([[host request:m][@"error"] isEqual:@"expired"]);
    m[@"snapshot"] = snapshot[@"snapshot"];
    assert([[host request:m][@"cells"][0][1] isEqual:@"row89"]);
}

static TerminalSession *alternateWriter(const char *cwd, uint16_t columns, uint16_t rows) {
    char *args[] = {"sh", "-c", "stty -echo; printf 'shell\\033[?1049happ'; read x; "
        "printf update; read x; printf '\\033[?1049lchanged\\033[?1049happ'", NULL};
    char *env[] = {"PATH=/bin:/usr/bin", NULL};
    return session_spawn(cwd, "/bin/sh", args, env, columns, rows);
}

static void testPrimaryVersion(void) {
    TerminalRegistry *host = [[TerminalRegistry alloc] initWithLauncher:alternateWriter];
    NSMutableDictionary *m = [@{@"op":@"reserveMutation", @"mutation":@"create", @"host":host.hostID,
                                 @"columns":@32, @"rows":@4, @"cwd":@"/private/tmp"} mutableCopy];
    m[@"ticket"] = [host request:m][@"ticket"];
    m[@"op"] = @"create";
    m[@"session"] = [host request:m][@"session"];
    m[@"op"] = @"attach";
    m[@"lease"] = [host request:m][@"lease"];
    NSString *version = nil, *revision = nil;
    for (int i = 0; i < 3; ++i) {
        if (i) {
            m[@"op"] = @"input";
            m[@"text"] = @"\n";
            m[@"sequence"] = @(i).stringValue;
            assert(![host request:m][@"error"]);
        }
        m[@"op"] = @"snapshot";
        NSDictionary *snapshot;
        do {
            [host pump];
            usleep(1000);
            snapshot = [host request:m];
        } while (![snapshot[@"page"][@"alternate"] boolValue] || [snapshot[@"revision"] isEqual:revision]);
        revision = snapshot[@"revision"];
        NSString *next = snapshot[@"history"][@"primaryVersion"];
        assert([next isKindOfClass:NSString.class]);
        if (i == 1) assert([version isEqual:next]);
        if (i == 2) assert(![version isEqual:next]);
        version = next;
    }
}

int main(void) {
    @autoreleasepool {
        alarm(10);
        testPrimaryVersion();
        testPaste();
        testHistory(NO);
        testHistory(YES);
        TerminalRegistry *host = [[TerminalRegistry alloc] initWithLauncher:fixture];
        NSDictionary *stale = [host request:@{@"op":@"reserveMutation", @"mutation":@"create", @"host":@"old"}];
        assert([stale[@"error"] isEqual:@"staleHost"]);
        NSDictionary *reservation = [host request:@{@"op":@"reserveMutation", @"mutation":@"create", @"host":host.hostID}];
        NSMutableDictionary *create = [@{@"op":@"create", @"host":host.hostID,
            @"ticket":reservation[@"ticket"], @"columns":@80, @"rows":@24,
            @"cwd":@"/private/tmp"} mutableCopy];
        NSDictionary *receipt = [host request:create];
        assert(receipt[@"session"]);
        assert([receipt[@"version"] isEqual:@"1"]);
        assert([receipt[@"summary"][@"creation"] isEqual:reservation[@"ticket"]]);
        [host detachAll];
        assert([[host request:create] isEqual:receipt]);
        create[@"columns"] = @90;
        assert([[host request:create][@"error"] isEqual:@"conflict"]);
        assert(launches == 1);
        for (;;) {
            [host pump];
            NSDictionary *list = [host request:@{@"op":@"list"}];
            assert([list[@"sessions"] count] == 1);
            NSDictionary *entry = list[@"sessions"][0];
            assert([entry[@"creation"] isEqual:reservation[@"ticket"]]);
            if ([entry[@"status"] isEqual:@42]) break;
            usleep(1000);
        }
        NSMutableDictionary *view = [@{@"op":@"attach", @"host":host.hostID,
            @"session":receipt[@"session"]} mutableCopy];
        view[@"lease"] = [host request:view][@"lease"];
        view[@"op"] = @"snapshot";
        NSDictionary *snapshot = [host request:view];
        assert([snapshot[@"page"][@"cells"][0][1] isEqual:@"finished"]);
        assert([snapshot[@"page"][@"cells"][0][7] isEqual:@8]);
        assert(!snapshot[@"page"][@"next"]);
        view[@"ack"] = snapshot[@"snapshot"];
        assert([[host request:view][@"unchanged"] boolValue]);
        assert([snapshot[@"status"] isEqual:@42]);
        view[@"op"] = @"page";
        view[@"snapshot"] = snapshot[@"snapshot"];
        view[@"offset"] = @128;
        NSDictionary *part = [host request:view];
        assert([part[@"offset"] isEqual:@128]);
        assert([part[@"revision"] isEqual:snapshot[@"revision"]]);
        assert([part[@"snapshot"] isEqual:snapshot[@"snapshot"]]);
        view[@"op"] = @"attach";
        [host request:view];
        view[@"op"] = @"page";
        assert([[host request:view][@"error"] isEqual:@"staleLease"]);
        for (NSUInteger i = 0; i < 20; i++) {
            @autoreleasepool {
                create[@"ticket"] = [host request:@{@"op":@"reserveMutation", @"mutation":@"create", @"host":host.hostID}][@"ticket"];
                assert([host request:create][@"session"]);
                for (;;) {
                    [host pump];
                    NSArray *entries = [host request:@{@"op":@"list"}][@"sessions"];
                    assert(entries.count <= 17);
                    BOOL live = NO;
                    for (NSDictionary *item in entries)
                        if (item[@"status"] == NSNull.null) live = YES;
                    if (!live) {
                        assert(entries.count == MIN(16, i + 2));
                        break;
                    }
                    usleep(1000);
                }
            }
        }
        [host detachAll];
        create[@"columns"] = @256;
        create[@"rows"] = @256;
        for (int i = 0; i < 12; i++) {
            @autoreleasepool {
                create[@"ticket"] = [host request:@{@"op":@"reserveMutation", @"mutation":@"create", @"host":host.hostID}][@"ticket"];
                assert([host request:create][@"session"]);
                for (;;) {
                    [host pump];
                    NSArray *items = [host request:@{@"op":@"list"}][@"sessions"];
                    BOOL live = NO;
                    for (NSDictionary *item in items)
                        if (item[@"status"] == NSNull.null) live = YES;
                    if (!live) break;
                    usleep(1000);
                }
            }
        }
        NSUInteger count = [[host request:@{@"op":@"list"}][@"sessions"] count];
        assert(count > 0 && count * 65536 * sizeof(TerminalCell) <= 32 * 1024 * 1024);
        TerminalGrid grid = {.columns = 128, .rows = 128};
        grid.cells = calloc(16384, sizeof(TerminalCell));
        grid.wrapped = calloc(128, sizeof(bool));
        for (int i = 0; i < 16384; i++) grid.cells[i].style.bold = i % 2;
        TerminalGrid previous = grid;
        previous.cells = malloc(16384 * sizeof(TerminalCell));
        memcpy(previous.cells, grid.cells, 16384 * sizeof(TerminalCell));
        previous.cells[8192].style.italic = true;
        NSDictionary *delta = screenPatch(&previous, &grid);
        assert([delta[@"offset"] isEqual:@8192] && [delta[@"end"] isEqual:@8193]);
        assert([delta[@"cells"] count] == 1 && delta[@"geometry"]);
        previous.cells[0].style.italic = true;
        assert(!screenPatch(&previous, &grid));
        free(previous.cells);
        NSUInteger offset = 0, bytes = 0;
        do {
            NSDictionary *page = screenPage(&grid, offset);
            NSUInteger length = [NSJSONSerialization dataWithJSONObject:page options:0 error:NULL].length;
            assert(length && length < 32768);
            bytes += length;
            for (NSArray *cell in page[@"cells"]) {
                assert([cell[2] unsignedIntegerValue] == offset % 2);
                offset += [cell[7] unsignedIntegerValue];
            }
            if (!page[@"next"]) break;
            assert([page[@"next"] unsignedIntegerValue] == offset);
        } while (offset < 16384);
        assert(offset == 16384 && bytes > 128 * 1024);
        terminal_grid_clear(&grid);

        TimedRegistry *limited = [[TimedRegistry alloc] initWithLauncher:fixture];
        NSDictionary *reserve = @{@"op":@"reserveMutation", @"mutation":@"create", @"host":limited.hostID};
        NSString *first = [limited request:reserve][@"ticket"];
        for (int i = 1; i < 1024; i++) {
            @autoreleasepool { assert([limited request:reserve][@"ticket"]); }
        }
        assert([[limited request:reserve][@"error"] isEqual:@"busy"]);
        limited.now = 300;
        create[@"host"] = limited.hostID;
        create[@"ticket"] = first;
        assert([[limited request:create][@"error"] isEqual:@"expired"]);
        assert([limited request:reserve][@"ticket"]);
        puts("Host incarnation, recovered create, conflicting retry and exit listing passed");
    }
}
