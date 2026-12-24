#import "screen.h"

static NSNumber *rgb(GhosttyColorRgb value) {
    return @((value.r << 16) | (value.g << 8) | value.b);
}

// Negative values encode palette indices. Null inherits the default.
static id color(GhosttyStyleColor value) {
    switch (value.tag) {
        case GHOSTTY_STYLE_COLOR_RGB: return rgb(value.value.rgb);
        case GHOSTTY_STYLE_COLOR_PALETTE: return @(-1 - value.value.palette);
        default: return NSNull.null;
    }
}

static unsigned flags(GhosttyStyle s) {
    return s.bold | s.italic << 1 | s.faint << 2 | s.blink << 3 | s.inverse << 4 |
        s.invisible << 5 | s.strikethrough << 6 | s.overline << 7;
}

static bool sameStyle(GhosttyStyle a, GhosttyStyle b) {
    return flags(a) == flags(b) && a.underline == b.underline &&
        [color(a.fg_color) isEqual:color(b.fg_color)] &&
        [color(a.bg_color) isEqual:color(b.bg_color)] &&
        [color(a.underline_color) isEqual:color(b.underline_color)];
}

static NSDictionary *encodeCells(const TerminalGrid *grid, NSUInteger offset, NSUInteger count, BOOL metadata) {
    if (offset >= count) return @{@"error":@"invalidOffset"};
    NSMutableDictionary *page = [@{@"offset":@(offset)} mutableCopy];
    if (metadata) {
        NSMutableArray *palette = [NSMutableArray arrayWithCapacity:256];
        for (int i = 0; i < 256; i++) [palette addObject:rgb(grid->palette[i])];
        NSMutableArray *wrap = [NSMutableArray array];
        for (int i = 0; i < grid->rows; i++) if (grid->wrapped[i]) [wrap addObject:@(i)];
        page[@"geometry"] = @[@(grid->columns), @(grid->rows)];
        page[@"alternate"] = grid->screen == GHOSTTY_TERMINAL_SCREEN_ALTERNATE ? @YES : @NO;
        page[@"mouse"] = @(grid->mouse_tracking);
        page[@"cursor"] = @[@(grid->cursor_x), @(grid->cursor_y), @(grid->cursor_visible),
                             @(grid->cursor_style), color(grid->cursor_color)];
        page[@"wrapped"] = wrap;
        page[@"palette"] = palette;
        page[@"foreground"] = color(grid->foreground);
        page[@"background"] = color(grid->background);
    }
    NSMutableArray *cells = [NSMutableArray array];
    NSUInteger scalars = 0;
    // Only printable ASCII and padding can be combined without asking the
    // client to rediscover grapheme or width boundaries. Cap run count,
    // scalar bytes and expanded cells independently.
    NSUInteger limit = MIN(count, offset + 4096);
    while (offset < limit && cells.count < 128) {
        TerminalCell c = grid->cells[offset];
        if (c.count > 1024) return @{@"error":@"oversizedCluster"};
        if (scalars + c.count > 1024) break;
        NSUInteger span = 1;
        if (c.width == GHOSTTY_CELL_WIDE_NARROW && (c.count == 0 ||
            (c.count == 1 && grid->scalars[c.offset] >= 32 && grid->scalars[c.offset] <= 126))) {
            while (offset + span < limit && (!c.count || scalars + span < 1024)) {
                const TerminalCell *next = grid->cells + offset + span;
                if (next->width != c.width || next->count != c.count ||
                    !sameStyle(next->style, c.style)) break;
                if (c.count && (next->offset != c.offset + span || grid->scalars[next->offset] < 32 ||
                                grid->scalars[next->offset] > 126)) break;
                span++;
            }
        }
        scalars += c.count * span;
        NSString *cluster = c.count ? [[NSString alloc] initWithBytes:grid->scalars + c.offset
            length:c.count * span * sizeof(uint32_t) encoding:NSUTF32LittleEndianStringEncoding] : @"";
        if (!cluster) return @{@"error":@"invalidCluster"};
        GhosttyStyle s = c.style;
        [cells addObject:@[@(c.width), cluster, @(flags(s)), @(s.underline),
                           color(s.fg_color), color(s.bg_color), color(s.underline_color), @(span)]];
        offset += span;
    }
    page[@"cells"] = cells;
    if (offset < count) page[@"next"] = @(offset);
    return page;
}

NSDictionary *screenPage(const TerminalGrid *grid, NSUInteger offset) {
    return encodeCells(grid, offset, (NSUInteger)grid->columns * grid->rows, offset == 0);
}

static BOOL sameCell(const TerminalGrid *a, const TerminalGrid *b, NSUInteger i) {
    const TerminalCell *lhs = a->cells + i, *rhs = b->cells + i;
    return lhs->width == rhs->width && lhs->count == rhs->count &&
        (!lhs->count || !memcmp(a->scalars + lhs->offset, b->scalars + rhs->offset, lhs->count * sizeof(uint32_t))) &&
        sameStyle(lhs->style, rhs->style);
}

NSDictionary *screenPatch(const TerminalGrid *base, const TerminalGrid *grid) {
    if (!base->cells || !grid->cells || grid->screen != base->screen ||
        grid->columns != base->columns || grid->rows != base->rows) return nil;
    NSUInteger first = 0, count = (NSUInteger)grid->columns * grid->rows;
    NSUInteger end = count;
    while (first < end && sameCell(base, grid, first)) first++;
    // Metadata-only changes still carry one cell so the decoder has one path.
    if (first == end) first--;
    while (end > first + 1 && sameCell(base, grid, end - 1)) end--;
    if (end - first > 4096 || end - first == count) return nil;
    NSDictionary *result = encodeCells(grid, first, end, YES);
    if (result[@"error"] || result[@"next"]) return nil;
    NSMutableDictionary *page = [result mutableCopy];
    page[@"end"] = @(end);
    return page;
}
