#import "registry.h"
#import "screen.h"
#include <sys/wait.h>
#include <malloc/malloc.h>
#include <CommonCrypto/CommonDigest.h>

static NSString *identifier(void) { return NSUUID.UUID.UUIDString.lowercaseString; }
static NSDictionary *error(NSString *code) { return @{@"error":code}; }

static BOOL number(id value, NSUInteger limit) {
    return [value isKindOfClass:NSNumber.class] &&
        CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID() &&
        [value unsignedIntegerValue] <= limit && [value doubleValue] == [value unsignedIntegerValue];
}

static NSDictionary *receipt(InputReceipt input) {
    NSArray *states = @[@"idle", @"pending", @"written", @"cancelled", @"partial"];
    return @{@"sequence":@(input.sequence).stringValue, @"state":states[input.state]};
}

@interface PendingPaste : NSObject
@property NSString *token;
@property NSMutableData *bytes;
@property NSUInteger total;
@property NSTimeInterval deadline;
@end
@implementation PendingPaste
@end

static BOOL safePaste(NSData *bytes) {
    NSString *text = [[NSString alloc] initWithData:bytes encoding:NSUTF8StringEncoding];
    if (!text || ![[text dataUsingEncoding:NSUTF8StringEncoding] isEqual:bytes]) return NO;
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        if (c == 9 || c == 10 || c == 13) continue;
        if (c < 32 || (c >= 127 && c <= 159)) return NO;
    }
    return YES;
}

@interface Shell : NSObject {
@public
    TerminalGrid grid, historyGrid;
}
@property NSString *viewer;
@property PendingPaste *paste;
@property NSString *committedPaste;
@property NSString *snapshotID;
@property NSString *historyID;
@property NSData *primaryDigest;
@property NSString *primaryID;
@property uint64_t primaryRevision;
@property uint64_t historyRevision, finalLine;
- (void)detach;
@property BOOL truncated, ending;
@property size_t retainedBytes;
@property InputReceipt receipt;
@property TerminalSession *session;
@property TerminalSession *archive;
@property NSString *creation;
@property NSString *name;
@property NSString *directory;
@property uint64_t lease, finalRevision, snapshotRevision;
@property NSNumber *exitStatus;
@end
static uint32_t lineStart(const TerminalHistory *h, uint64_t line) {
    uint32_t low = 0, high = h->rows;
    while (low < high) {
        uint32_t mid = low + (high - low) / 2;
        if (h->lines[mid] < line) low = mid + 1;
        else high = mid;
    }
    return low;
}

// Only compare the hidden viewport, including its logical origin. A
// full-screen redraw must not invalidate a selection in unchanged shell text.
// Keep the digest local and expose only a random version to the viewer.
static id primaryVersion(Shell *shell, const TerminalHistory *h) {
    if (!h || !h->include_viewport || h->scrollback >= h->rows) return NSNull.null;
    uint64_t revision = shell.session ? session_revision(shell.session) : shell.finalRevision;
    if (shell.primaryID && shell.primaryRevision == revision) return shell.primaryID;
    TerminalGrid grid = {0};
    if (!session_history_page(shell.session ?: shell.archive, h->scrollback, h->rows - h->scrollback, &grid))
        return NSNull.null;
    uint64_t line = h->lines[h->scrollback];
    uint64_t origin[] = {line, h->scrollback - lineStart(h, line), grid.columns, grid.rows};
    NSMutableData *data = [NSMutableData dataWithBytes:origin length:sizeof(origin)];
    [data appendBytes:grid.wrapped length:grid.rows * sizeof(bool)];
    // Avoid comparing uninitialized padding and renderer-only attributes.
    NSUInteger count = (NSUInteger)grid.columns * grid.rows;
    NSUInteger offset = data.length;
    data.length += count * sizeof(uint32_t);
    uint8_t *output = (uint8_t *)data.mutableBytes + offset;
    for (NSUInteger i = 0; i < count; ++i) {
        TerminalCell *cell = grid.cells + i;
        uint32_t metadata = (cell->count << 3) | (cell->style.invisible << 2) | cell->width;
        memcpy(output + i * sizeof(metadata), &metadata, sizeof(metadata));
    }
    [data appendBytes:grid.scalars length:grid.used * sizeof(uint32_t)];
    terminal_grid_clear(&grid);
    unsigned char bytes[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, bytes);
    NSData *digest = [NSData dataWithBytes:bytes length:sizeof(bytes)];
    if (![shell.primaryDigest isEqual:digest]) {
        shell.primaryID = identifier();
        shell.primaryDigest = digest;
    }
    shell.primaryRevision = revision;
    return shell.primaryID;
}

static NSDictionary *bounds(Shell *shell) {
    TerminalSession *source = shell.session ?: shell.archive;
    const TerminalHistory *h = source ? session_history(source) : NULL;
    uint64_t live = h ? h->live : (shell.finalLine ?: 1);
    uint64_t oldest = h && h->rows ? h->lines[0] : live;
    return @{@"oldest":@(oldest).stringValue, @"live":@(live).stringValue,
             @"grapheme":h && !(h->truncated_head && oldest == live) ? @(h->graphemes[h->rows]) : NSNull.null,
             @"part":@(h ? h->rows - lineStart(h, live) : 0),
             @"head":h && h->truncated_head ? @(h->head_generation).stringValue : NSNull.null,
             @"primaryVersion":primaryVersion(shell, h),
             @"viewport":h && h->include_viewport && h->scrollback < h->rows
                 ? @(h->lines[h->scrollback]).stringValue : NSNull.null,
             @"clipped":(h && h->truncated_head ? @YES : @NO)};
}

static size_t historyBytes(Shell *shell) {
    return malloc_size(shell->historyGrid.cells) + malloc_size(shell->historyGrid.wrapped) +
        malloc_size(shell->historyGrid.scalars);
}

static NSDictionary *historyPage(Shell *shell, NSDictionary *request, NSUInteger available) {
    TerminalSession *source = shell.session ?: shell.archive;
    const TerminalHistory *h = source ? session_history(source) : NULL;
    BOOL forward = request[@"from"] != nil;
    NSString *line = request[forward ? @"from" : @"before"];
    if (forward && request[@"before"]) return error(@"historyUnavailable");
    if (!h || !h->rows || ![line isKindOfClass:NSString.class] ||
        !number(request[@"part"], 131072) || ![@(h->columns) isEqual:request[@"columns"]])
        return error(@"historyUnavailable");
    uint64_t target = line.longLongValue;
    if (![@(target).stringValue isEqual:line] || target < h->lines[0] || target > h->live)
        return error(@"historyUnavailable");
    // Use the surviving cell as origin. Older clients require the exact revision.
    uint64_t revision = shell.session ? session_revision(source) : shell.finalRevision;
    if (h->truncated_head && target == h->lines[0] &&
        ![@(revision).stringValue isEqual:request[@"revision"]] &&
        ![@(h->head_generation).stringValue isEqual:request[@"head"]]) return error(@"historyUnavailable");
    uint32_t boundary = lineStart(h, target) + [request[@"part"] unsignedIntValue];
    if (boundary > h->rows || (boundary == h->rows ? h->live : h->lines[boundary]) != target)
        return error(@"historyUnavailable");
    // Limit a forward read to the start of the viewer’s frozen live grid.
    uint32_t limit = h->rows;
    if (forward) {
        NSString *until = request[@"until"];
        if (![until isKindOfClass:NSString.class] || !number(request[@"untilPart"], 131072))
            return error(@"historyUnavailable");
        uint64_t end = until.longLongValue;
        if (![@(end).stringValue isEqual:until] || end < target || end > h->live)
            return error(@"historyUnavailable");
        limit = lineStart(h, end) + [request[@"untilPart"] unsignedIntValue];
        if (limit <= boundary || limit > h->rows || (limit == h->rows ? h->live : h->lines[limit]) != end)
            return error(@"historyUnavailable");
    }
    uint32_t remaining = forward ? limit - boundary : boundary;
    if (!remaining) return error(@"historyUnavailable");
    uint32_t count = MIN(remaining, MIN(64u, 8192u / h->columns));
    uint32_t first = forward ? boundary : boundary - count;
    if (!session_history_page(source, first, count, &shell->historyGrid)) return error(@"captureFailed");
    if (historyBytes(shell) > available) {
        terminal_grid_clear(&shell->historyGrid);
        shell.historyID = nil;
        return error(@"historyLimit");
    }
    shell.historyID = nil;
    NSDictionary *page = screenPage(&shell->historyGrid, 0);
    if (page[@"error"]) {
        terminal_grid_clear(&shell->historyGrid);
        return page;
    }
    shell.historyID = identifier();
    shell.historyRevision = revision;
    uint64_t initial = h->lines[first];
    return @{@"snapshot":shell.historyID, @"revision":@(shell.historyRevision).stringValue,
             @"head":h && h->truncated_head ? @(h->head_generation).stringValue : NSNull.null,
             @"primaryVersion":primaryVersion(shell, h),
             @"grapheme":h->truncated_head && initial == h->lines[0] ? NSNull.null : @(h->graphemes[first]),
             @"line":@(initial).stringValue, @"part":@(first - lineStart(h, initial)),
             @"more":(first != 0 ? @YES : @NO), @"clipped":(!first && h->truncated_head ? @YES : @NO),
             @"page":page};
}

@implementation Shell
- (void)detach {
    if (_session) {
        session_detach(_session, _lease);
        terminal_grid_clear(&grid);
    }
    _paste = nil;
    _committedPaste = nil;
    terminal_grid_clear(&historyGrid);
    _historyID = nil;
    _lease = 0;
    _viewer = nil;
    _snapshotID = nil;
}
- (void)dealloc {
    if (_session) session_destroy(_session);
    if (_archive) session_destroy(_archive);
    terminal_grid_clear(&historyGrid);
    terminal_grid_clear(&grid);
}
@end

@implementation TerminalRegistry {
    ShellLauncher _launch;
    NSMutableDictionary<NSString *, Shell *> *_sessions;
    NSMutableDictionary<NSString *, NSDictionary *> *_tickets;
    NSMutableArray<NSString *> *_exited;
    uint64_t _version;
    size_t _retainedBytes;
}

- (instancetype)initWithLauncher:(ShellLauncher)launcher {
    if ((self = [super init])) {
        _launch = launcher;
        _hostID = identifier();
        _sessions = [NSMutableDictionary dictionary];
        _tickets = [NSMutableDictionary dictionary];
        _exited = [NSMutableArray array];
    }
    return self;
}

- (void)detachAll {
    for (Shell *shell in _sessions.allValues) {
        [shell detach];
    }
}

- (void)pump {
    struct pollfd descriptors[8];
    Shell *live[8];
    NSUInteger count = 0;
    for (NSString *key in _sessions.allKeys) {
        Shell *shell = _sessions[key];
        if (shell.paste && [self ticketTime] >= shell.paste.deadline) shell.paste = nil;
        if (shell.exitStatus) continue;
        int status;
        if (session_exited(shell.session, &status)) {
            shell.paste = nil;
            shell.committedPaste = nil;
            shell.finalRevision = session_revision(shell.session) + 1;
            shell.ending = NO;
            shell.exitStatus = @(WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status));
            shell.snapshotID = nil;
            shell.truncated = session_output_truncated(shell.session);
            shell.receipt = session_receipt(shell.session);
            if (!session_snapshot(shell.session, &shell->grid)) {
                terminal_grid_clear(&shell->grid);
                shell.truncated = YES;
            }
            shell.retainedBytes = sizeof(TerminalGrid) + malloc_size(shell->grid.cells)
                + malloc_size(shell->grid.wrapped) + malloc_size(shell->grid.scalars);
            const TerminalHistory *history = session_archive_history(shell.session);
            shell.finalLine = history ? history->live : 1;
            size_t archive = history && history->rows ? session_archive_size(shell.session) : 0;
            if (archive && archive + shell.retainedBytes <= 32 * 1024 * 1024) {
                shell.archive = shell.session;
                shell.retainedBytes += archive;
            } else {
                if (!history || history->rows) shell.truncated = YES;
                session_destroy(shell.session);
            }
            shell.session = NULL;
            _retainedBytes += shell.retainedBytes;
            [_exited addObject:key];
            _version++;
            continue;
        }
        live[count] = shell;
        descriptors[count++] = session_events(shell.session);
    }
    while (_exited.count > 16 || _retainedBytes > 32 * 1024 * 1024) {
        _retainedBytes -= _sessions[_exited.firstObject].retainedBytes;
        [_sessions removeObjectForKey:_exited.firstObject];
        [_exited removeObjectAtIndex:0];
    }
    if (count && poll(descriptors, (nfds_t)count, 0) > 0)
        for (NSUInteger i = 0; i < count; i++) {
            session_service(live[i].session, descriptors[i].revents);
            if (live[i].viewer && session_reply_overflow(live[i].session)) [live[i] detach];
        }
}

- (NSDictionary *)create:(NSDictionary *)request {
    NSString *cwd = request[@"cwd"];
    NSNumber *columns = request[@"columns"], *rows = request[@"rows"];
    if (_sessions.count - _exited.count >= 8) return error(@"sessionLimit");
    Shell *shell = [Shell new];
    shell.session = _launch([cwd fileSystemRepresentation], columns.intValue, rows.intValue);
    if (!shell.session) return error(@"launchFailed");
    NSString *key = identifier();
    shell.creation = request[@"ticket"];
    shell.directory = cwd;
    _sessions[key] = shell;
    _version++;
    return @{@"session":key};
}

- (NSDictionary *)mutate:(NSString *)op args:(NSDictionary *)args request:(NSDictionary *)request {
    if ([op isEqual:@"create"]) return [self create:request];
    NSString *key = args[@"session"];
    Shell *shell = _sessions[key];
    if (!shell) return error(@"unknownSession");
    if ([op isEqual:@"rename"]) {
        shell.name = args[@"name"];
    } else if ([op isEqual:@"discard"]) {
        if (!shell.exitStatus) return error(@"running");
        _retainedBytes -= shell.retainedBytes;
        [_exited removeObject:key];
        [_sessions removeObjectForKey:key];
    } else if ([op isEqual:@"end"]) {
        if (!shell.session) return error(@"exited");
        [shell detach];
        // Keep the last visible grid and let the ordinary pump reap the child.
        shell.ending = YES;
        session_end(shell.session);
    } else {
        return error(@"invalid");
    }
    _version++;
    return @{@"session":key};
}

- (NSDictionary *)summary:(NSString *)key {
    Shell *shell = _sessions[key];
    return @{@"session":key, @"creation":shell.creation,
        @"status":shell.exitStatus ?: NSNull.null, @"ending":@(shell.ending),
        @"revision":@(shell.session ? session_revision(shell.session) : shell.finalRevision).stringValue,
        @"name":shell.name ?: NSNull.null, @"truncated":@(shell.truncated)};
}

- (NSTimeInterval)ticketTime {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1e9;
}

- (NSDictionary *)request:(NSDictionary *)m {
    if (![m isKindOfClass:NSDictionary.class]) return error(@"invalid");
    NSString *op = m[@"op"];
    if (![op isKindOfClass:NSString.class]) return error(@"invalid");
    if ([op isEqual:@"list"]) {
        NSMutableArray *items = [NSMutableArray array];
        for (NSString *key in _sessions) [items addObject:[self summary:key]];
        return @{@"host":_hostID, @"version":@(_version).stringValue, @"sessions":items};
    }
    if (![_hostID isEqual:m[@"host"]]) return error(@"staleHost");
    NSTimeInterval now = [self ticketTime];
    NSArray *mutations = @[@"create", @"rename", @"end", @"discard"];
    if ([op isEqual:@"reserveMutation"]) {
        if (![mutations containsObject:m[@"mutation"]]) return error(@"invalid");
        for (NSString *key in _tickets.allKeys)
            if ([_tickets[key][@"expires"] doubleValue] <= now) [_tickets removeObjectForKey:key];
        if (_tickets.count >= 1024) return error(@"busy");
        NSString *ticket = identifier();
        _tickets[ticket] = @{@"expires":@(now + 300), @"mutation":m[@"mutation"]};
        return @{@"ticket":ticket};
    }
    if ([mutations containsObject:op]) {
        NSString *key = m[@"ticket"];
        if (![key isKindOfClass:NSString.class]) return error(@"invalid");
        NSDictionary *ticket = _tickets[key];
        if (!ticket || [ticket[@"expires"] doubleValue] <= now) return error(@"expired");
        if (![ticket[@"mutation"] isEqual:op]) return error(@"conflict");
        NSDictionary *args;
        if ([op isEqual:@"create"]) {
            id cwd = m[@"cwd"];
            if (cwd && (![cwd isKindOfClass:NSString.class] || ![cwd hasPrefix:@"/"] ||
                        [cwd length] > 4096 || ![cwd UTF8String] || ![cwd fileSystemRepresentation] || strlen([cwd UTF8String]) != [cwd lengthOfBytesUsingEncoding:NSUTF8StringEncoding]))
                return error(@"invalidDirectory");
            NSNumber *columns = m[@"columns"], *rows = m[@"rows"];
            if (!number(columns, 512) || !number(rows, 512) || !columns.intValue || !rows.intValue ||
                columns.intValue * rows.intValue > 65536) return error(@"invalidGeometry");
            args = @{@"ticket":key, @"cwd":m[@"cwd"] ?: NSNull.null,
                @"rows":m[@"rows"] ?: NSNull.null, @"columns":m[@"columns"] ?: NSNull.null};
        } else {
            NSString *session = m[@"session"];
            if (![session isKindOfClass:NSString.class] || session.length > 64) return error(@"invalid");
            NSString *name = m[@"name"];
            if ([op isEqual:@"rename"]) {
                if (![name isKindOfClass:NSString.class] || name.length > 64 ||
                    ![name stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length ||
                    [name rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound)
                    return error(@"invalidName");
                args = @{@"session":session, @"name":name};
            } else {
                args = @{@"session":session};
            }
        }
        if (ticket[@"result"])
            return [args isEqual:ticket[@"args"]] ? ticket[@"result"] : error(@"conflict");
        NSDictionary *result = [self mutate:op args:args request:m];
        NSString *session = result[@"session"];
        if (session) {
            result = @{@"host":_hostID, @"session":session, @"version":@(_version).stringValue,
                @"summary":_sessions[session] ? [self summary:session] : NSNull.null};
        }
        _tickets[key] = @{@"mutation":op, @"expires":ticket[@"expires"], @"args":args, @"result":result};
        return result;
    }
    NSString *key = m[@"session"];
    if (![key isKindOfClass:NSString.class] || !_sessions[key]) return error(@"unknownSession");
    Shell *shell = _sessions[key];
    if ([op isEqual:@"attach"]) {
        [shell detach];
        BOOL overflow = NO;
        if (shell.session) {
            SessionAttachment attachment = session_attach(shell.session);
            shell.lease = attachment.lease;
            shell.receipt = attachment.prior;
            overflow = attachment.reply_overflow;
            if (!shell.lease) return error(@"busy");
        }
        shell.viewer = identifier();
        shell.snapshotID = nil;
        return @{@"lease":shell.viewer, @"cwd":shell.directory ?: NSNull.null, @"receipt":receipt(shell.receipt),
                 @"overflow":@(overflow), @"exited":(shell.exitStatus != nil ? @YES : @NO)};
    }
    if (![shell.viewer isEqual:m[@"lease"]]) return error(@"staleLease");
    if ([op isEqual:@"detach"]) {
        [shell detach];
        return @{};
    }
    if ([op isEqual:@"status"]) {
        NSMutableDictionary *status = [receipt(shell.session ? session_receipt(shell.session) : shell.receipt) mutableCopy];
        status[@"revision"] = @(shell.session ? session_revision(shell.session) : shell.finalRevision).stringValue;
        return status;
    }
    if ([op isEqual:@"history"]) {
        // Bound temporary, lease-scoped pages independently of retained archives.
        NSUInteger remaining = 8 * 1024 * 1024;
        for (Shell *other in _sessions.allValues)
            if (other != shell) remaining -= MIN(remaining, historyBytes(other));
        return historyPage(shell, m, remaining);
    }
    if ([op isEqual:@"snapshot"]) {
        const uint64_t revision = shell.session ? session_revision(shell.session) : shell.finalRevision;
        if (shell.snapshotID && shell.snapshotRevision == revision &&
            (!m[@"baseRevision"] || [@(revision).stringValue isEqual:m[@"baseRevision"]]) &&
            [shell.snapshotID isEqual:m[@"ack"]]) return @{@"unchanged":@YES};
        NSString *base = shell.snapshotID;
        uint64_t previous = shell.snapshotRevision;
        shell.snapshotID = nil;
        NSDictionary *patch = nil;
        if (shell.session) {
            TerminalGrid next = {0};
            if (!session_snapshot(shell.session, &next)) return error(@"captureFailed");
            if ([base isEqual:m[@"ack"]] && [@(previous).stringValue isEqual:m[@"baseRevision"]])
                patch = screenPatch(&shell->grid, &next);
            terminal_grid_clear(&shell->grid);
            shell->grid = next;
        }
        if (!shell->grid.cells) return error(@"captureFailed");
        NSDictionary *page = patch ?: screenPage(&shell->grid, 0);
        if (page[@"error"]) return page;
        shell.snapshotID = identifier();
        shell.snapshotRevision = revision;
        if (patch) return @{@"snapshot":shell.snapshotID, @"revision":@(revision).stringValue,
                 @"base":base, @"baseRevision":@(previous).stringValue, @"status":NSNull.null,
                 @"truncated":@(shell.truncated), @"history":bounds(shell), @"page":page};
        return @{@"snapshot":shell.snapshotID, @"revision":@(revision).stringValue,
                 @"status":shell.exitStatus ?: NSNull.null, @"truncated":@(shell.truncated), @"history":bounds(shell), @"page":page};
    }
    if ([op isEqual:@"page"]) {
        BOOL history = [shell.historyID isEqual:m[@"snapshot"]];
        if (!history && ![shell.snapshotID isEqual:m[@"snapshot"]]) return error(@"expired");
        if (!number(m[@"offset"], 65535)) return error(@"invalidOffset");
        NSMutableDictionary *page = [screenPage(history ? &shell->historyGrid : &shell->grid, [m[@"offset"] unsignedIntegerValue]) mutableCopy];
        page[@"revision"] = @(history ? shell.historyRevision : shell.snapshotRevision).stringValue;
        page[@"snapshot"] = history ? shell.historyID : shell.snapshotID;
        return page;
    }
    if (!shell.session) return error(@"exited");
    if ([op isEqual:@"resize"]) {
        if (!number(m[@"columns"], 512) || !number(m[@"rows"], 512) ||
            !session_resize(shell.session, shell.lease, [m[@"columns"] intValue], [m[@"rows"] intValue]))
            return error(@"resizeFailed");
        shell.snapshotID = nil;
        return @{@"columns":m[@"columns"], @"rows":m[@"rows"],
                 @"revision":@(session_revision(shell.session)).stringValue};
    }
    if (shell.paste && now >= shell.paste.deadline) shell.paste = nil;
    if ([op isEqual:@"pasteBegin"]) {
        if (shell.paste || session_receipt(shell.session).state == INPUT_PENDING) return error(@"busy");
        if (!number(m[@"total"], 1024 * 1024) || ![m[@"total"] unsignedIntegerValue]) return error(@"invalidPaste");
        shell.committedPaste = nil;
        PendingPaste *p = [PendingPaste new];
        p.token = identifier();
        p.total = [m[@"total"] unsignedIntegerValue];
        p.deadline = now + 30;
        p.bytes = [NSMutableData data];
        shell.paste = p;
        return @{@"paste":p.token};
    }
    if ([op isEqual:@"pasteChunk"] || [op isEqual:@"pasteCommit"] || [op isEqual:@"pasteCancel"]) {
        if ([op isEqual:@"pasteCancel"] && [shell.committedPaste isEqual:m[@"paste"]]) {
            shell.committedPaste = nil;
            session_cancel_paste(shell.session, shell.lease);
            return receipt(session_receipt(shell.session));
        }
        PendingPaste *p = shell.paste;
        if (![p.token isEqual:m[@"paste"]]) return error(@"expired");
        shell.paste = nil;
        if ([op isEqual:@"pasteCancel"]) return @{};
        if ([op isEqual:@"pasteChunk"]) {
            NSString *encoded = m[@"data"];
            if (![encoded isKindOfClass:NSString.class] || encoded.length > 16384 ||
                !number(m[@"offset"], p.total) || [m[@"offset"] unsignedIntegerValue] != p.bytes.length)
                return error(@"invalidPaste");
            NSData *part = [[NSData alloc] initWithBase64EncodedString:encoded options:0];
            if (!part.length || part.length > p.total - p.bytes.length) return error(@"invalidPaste");
            [p.bytes appendData:part];
            shell.paste = p;
            return @{@"offset":@(p.bytes.length)};
        }
        if (p.total != p.bytes.length || !safePaste(p.bytes)) return error(@"invalidPaste");
        uint64_t next = session_receipt(shell.session).sequence + 1;
        if (!next || ![@(next).stringValue isEqual:m[@"sequence"]]) return error(@"sequenceMismatch");
        if (!session_paste(shell.session, shell.lease, next, p.bytes.bytes, p.total)) return error(@"busy");
        shell.committedPaste = p.token;
        return receipt(session_receipt(shell.session));
    }
    if ([op isEqual:@"input"]) {
        if (shell.paste) return error(@"busy");
        NSString *seq = m[@"sequence"], *text = m[@"text"];
        if (![seq isKindOfClass:NSString.class]) return error(@"invalidInput");
        // A distinct field ensures an older host rejects this instead of typing into a shell.
        if (m[@"alternateScroll"]) {
            id direction = m[@"alternateScroll"];
            if (text || m[@"key"] || m[@"mouse"] ||
                (![direction isEqual:@"up"] && ![direction isEqual:@"down"])) return error(@"invalidInput");
            uint64_t next = session_receipt(shell.session).sequence + 1;
            if (!next || ![seq isEqual:@(next).stringValue]) return error(@"sequenceMismatch");
            if (!session_scroll_key(shell.session, shell.lease, next, [direction isEqual:@"up"]))
                return error(@"mouseUnavailable");
            return receipt(session_receipt(shell.session));
        }
        NSString *keyName = m[@"key"];
        if (m[@"mouse"]) {
            if (text || keyName || ![m[@"mouse"] isKindOfClass:NSString.class] ||
                !number(m[@"x"], 511) || !number(m[@"y"], 511) ||
                !number(m[@"columns"], 512) || !number(m[@"rows"], 512)) return error(@"invalidInput");
            NSNumber *button = (@{@"tap":@(GHOSTTY_MOUSE_BUTTON_LEFT), @"up":@(GHOSTTY_MOUSE_BUTTON_FOUR),
                                  @"down":@(GHOSTTY_MOUSE_BUTTON_FIVE)})[m[@"mouse"]];
            uint64_t next = session_receipt(shell.session).sequence + 1;
            if (!button || !next || ![seq isEqual:@(next).stringValue]) return error(@"invalidInput");
            if (!session_mouse(shell.session, shell.lease, next, (GhosttyMouseButton)button.intValue,
                               [m[@"x"] intValue], [m[@"y"] intValue], [m[@"columns"] intValue],
                               [m[@"rows"] intValue])) return error(@"mouseUnavailable");
            shell.committedPaste = nil;
            return receipt(session_receipt(shell.session));
        }
        if (keyName) {
            if (text || ![keyName isKindOfClass:NSString.class]) return error(@"invalidInput");
        } else if (![text isKindOfClass:NSString.class] || !text.length || text.length > 4096) {
            return error(@"invalidInput");
        }
        uint64_t next = session_receipt(shell.session).sequence + 1;
        if (!next || ![seq isEqual:@(next).stringValue]) return error(@"sequenceMismatch");
        if (keyName) {
            NSNumber *key = (@{@"up":@(GHOSTTY_KEY_ARROW_UP), @"down":@(GHOSTTY_KEY_ARROW_DOWN),
                @"left":@(GHOSTTY_KEY_ARROW_LEFT), @"right":@(GHOSTTY_KEY_ARROW_RIGHT),
                @"home":@(GHOSTTY_KEY_HOME), @"end":@(GHOSTTY_KEY_END),
                @"pageUp":@(GHOSTTY_KEY_PAGE_UP), @"pageDown":@(GHOSTTY_KEY_PAGE_DOWN),
                @"escape":@(GHOSTTY_KEY_ESCAPE), @"tab":@(GHOSTTY_KEY_TAB),
                @"backspace":@(GHOSTTY_KEY_BACKSPACE), @"enter":@(GHOSTTY_KEY_ENTER)})[keyName];
            if (!key) return error(@"invalidInput");
            if (!session_key(shell.session, shell.lease, next, (GhosttyKey)key.intValue)) return error(@"busy");
        } else {
            NSData *bytes = [text dataUsingEncoding:NSUTF8StringEncoding];
            if (!session_input(shell.session, shell.lease, next, bytes.bytes, bytes.length)) return error(@"busy");
        }
        shell.committedPaste = nil;
        return receipt(session_receipt(shell.session));
    }
    return error(@"unsupported");
}
@end
