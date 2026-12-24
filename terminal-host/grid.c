#include "grid.h"
#include <stdlib.h>
#include <string.h>

void terminal_grid_clear(TerminalGrid *grid) {
    free(grid->wrapped);
    free(grid->cells);
    free(grid->scalars);
    *grid = (TerminalGrid){0};
}

#define REQUIRE_OK(call) do { if ((call) != GHOSTTY_SUCCESS) goto failed; } while (0)

static bool capture_color(GhosttyTerminal terminal, GhosttyTerminalData key, GhosttyStyleColor *color) {
    GhosttyResult status = ghostty_terminal_get(terminal, key, &color->value.rgb);
    if (status == GHOSTTY_NO_VALUE) {
        color->tag = GHOSTTY_STYLE_COLOR_NONE;
        return true;
    }
    color->tag = GHOSTTY_STYLE_COLOR_RGB;
    return status == GHOSTTY_SUCCESS;
}

bool terminal_cell_mouse(GhosttyTerminal terminal) {
    GhosttyTerminalModeConfig pixels = {.mode = GHOSTTY_MODE_SGR_PIXELS_MOUSE};
    bool tracking = false;
    return ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING, &tracking) == GHOSTTY_SUCCESS &&
        tracking && ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_MODE, &pixels) == GHOSTTY_SUCCESS &&
        !pixels.value;
}

static bool capture(GhosttyTerminal terminal, TerminalGrid *grid, uint32_t first, uint16_t history_rows, bool viewport) {
    TerminalGrid next = {0};
    REQUIRE_OK(ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_COLS, &next.columns));
    REQUIRE_OK(ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &next.screen));


    REQUIRE_OK(ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_COLOR_PALETTE, &next.palette));
    if (!capture_color(terminal, GHOSTTY_TERMINAL_DATA_COLOR_FOREGROUND, &next.foreground) ||
        !capture_color(terminal, GHOSTTY_TERMINAL_DATA_COLOR_BACKGROUND, &next.background) ||
        !capture_color(terminal, GHOSTTY_TERMINAL_DATA_COLOR_CURSOR, &next.cursor_color)) return false;
    if (history_rows) {
        size_t available;
        REQUIRE_OK(ghostty_terminal_get(terminal, viewport ? GHOSTTY_TERMINAL_DATA_TOTAL_ROWS : GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS, &available));
        if (next.screen != GHOSTTY_TERMINAL_SCREEN_PRIMARY || first >= available ||
            history_rows > available - first || first > UINT32_MAX - history_rows) return false;
        next.rows = history_rows;
    } else {
        REQUIRE_OK(ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_ROWS, &next.rows));
        REQUIRE_OK(ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_CURSOR_X, &next.cursor_x));
        REQUIRE_OK(ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_CURSOR_Y, &next.cursor_y));
        next.mouse_tracking = terminal_cell_mouse(terminal);
        REQUIRE_OK(ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_CURSOR_VISIBLE, &next.cursor_visible));
        // Terminal cursor style describes SGR attributes. The render state owns the shape.
        GhosttyRenderState render;
        REQUIRE_OK(ghostty_render_state_new(NULL, &render));
        GhosttyResult updated = ghostty_render_state_update(render, terminal);
        if (updated == GHOSTTY_SUCCESS)
            updated = ghostty_render_state_get(render, GHOSTTY_RENDER_STATE_DATA_CURSOR_VISUAL_STYLE,
                                               &next.cursor_style);
        ghostty_render_state_free(render);
        REQUIRE_OK(updated);

    }
    size_t count = (size_t)next.columns * next.rows;
    if (!count || count > 65536) return false;
    next.wrapped = calloc(next.rows, sizeof(bool));
    next.cells = calloc(count, sizeof(TerminalCell));
    size_t capacity = count;
    next.scalars = malloc(capacity * sizeof(uint32_t));
    if (!next.wrapped || !next.cells || !next.scalars) goto failed;

    for (size_t i = 0; i < count; ++i) {
        uint16_t x = i % next.columns;
        uint16_t y = i / next.columns;
        GhosttyGridRef ref = GHOSTTY_INIT_SIZED(GhosttyGridRef);
        GhosttyPoint pt = {.tag = history_rows ? GHOSTTY_POINT_TAG_SCREEN : GHOSTTY_POINT_TAG_ACTIVE,
                           .value = {.coordinate = {.x = x, .y = first + y}}};
        REQUIRE_OK(ghostty_terminal_grid_ref(terminal, pt, &ref));
        if (x == 0) {
            GhosttyRow row;
            REQUIRE_OK(ghostty_grid_ref_row(&ref, &row));
            REQUIRE_OK(ghostty_row_get(row, GHOSTTY_ROW_DATA_WRAP, &next.wrapped[y]));
        }
        TerminalCell *out = next.cells + i;
        GhosttyCell cell;
        REQUIRE_OK(ghostty_grid_ref_cell(&ref, &cell));
        REQUIRE_OK(ghostty_cell_get(cell, GHOSTTY_CELL_DATA_WIDE, &out->width));
        out->style = (GhosttyStyle)GHOSTTY_INIT_SIZED(GhosttyStyle);
        REQUIRE_OK(ghostty_grid_ref_style(&ref, &out->style));
        // Erased cells can carry a background directly instead of a style ID.
        GhosttyCellContentTag tag;
        REQUIRE_OK(ghostty_cell_get(cell, GHOSTTY_CELL_DATA_CONTENT_TAG, &tag));
        GhosttyStyleColor *bg = &out->style.bg_color;
        if (tag == GHOSTTY_CELL_CONTENT_BG_COLOR_RGB) {
            bg->tag = GHOSTTY_STYLE_COLOR_RGB;
            REQUIRE_OK(ghostty_cell_get(cell, GHOSTTY_CELL_DATA_COLOR_RGB, &bg->value.rgb));
        } else if (tag == GHOSTTY_CELL_CONTENT_BG_COLOR_PALETTE) {
            bg->tag = GHOSTTY_STYLE_COLOR_PALETTE;
            REQUIRE_OK(ghostty_cell_get(cell, GHOSTTY_CELL_DATA_COLOR_PALETTE, &bg->value.palette));
        }
        size_t length = 0;
        GhosttyResult result = ghostty_grid_ref_graphemes(
            &ref, next.scalars + next.used, capacity - next.used, &length);
        if (result == GHOSTTY_OUT_OF_SPACE) {
            const size_t limit = 262144;
            if (length > limit - next.used) goto failed;
            capacity = capacity * 2 > limit ? limit : capacity * 2;
            if (capacity < next.used + length) capacity = next.used + length;
            void *grown = realloc(next.scalars, capacity * sizeof(uint32_t));
            if (!grown) goto failed;
            next.scalars = grown;
            result = ghostty_grid_ref_graphemes(
                &ref, next.scalars + next.used, capacity - next.used, &length);
        }
        REQUIRE_OK(result);
        out->offset = next.used;
        out->count = length;
        next.used += length;
    }
    terminal_grid_clear(grid);
    *grid = next;
    return true;

failed:
    terminal_grid_clear(&next);
    return false;
}

bool terminal_grid_capture(GhosttyTerminal terminal, TerminalGrid *grid) {
    return capture(terminal, grid, 0, 0, false);
}

bool terminal_history_capture(GhosttyTerminal terminal, uint32_t first, uint16_t rows, TerminalGrid *grid) {
    return rows && capture(terminal, grid, first, rows, false);
}

bool terminal_primary_capture(GhosttyTerminal terminal, uint32_t first, uint16_t rows, TerminalGrid *grid) {
    return rows && capture(terminal, grid, first, rows, true);
}

void terminal_history_clear(TerminalHistory *h) {
    if (h->head) ghostty_tracked_grid_ref_free(h->head);
    h->head = NULL;
    if (h->tail) ghostty_tracked_grid_ref_free(h->tail);
    free(h->lines);
    free(h->graphemes);
    *h = (TerminalHistory){0};
}

static GhosttyPoint screen_point(uint32_t row) {
    return (GhosttyPoint){.tag = GHOSTTY_POINT_TAG_SCREEN, .value.coordinate = {.y = row}};
}

static bool row_flag(GhosttyTerminal vt, uint32_t y, GhosttyRowData flag, bool *wrap) {
    GhosttyGridRef ref = GHOSTTY_INIT_SIZED(GhosttyGridRef);
    GhosttyRow row;
    return ghostty_terminal_grid_ref(vt, screen_point(y), &ref) == GHOSTTY_SUCCESS &&
           ghostty_grid_ref_row(&ref, &row) == GHOSTTY_SUCCESS &&
           ghostty_row_get(row, flag, wrap) == GHOSTTY_SUCCESS;
}

// Soft wraps carry across history pages. Count terminal clusters instead
// of columns, matching the reader's handling of spacers and concealed text.
static bool wrapped_length(GhosttyTerminal vt, uint32_t y, uint16_t columns, uint32_t *length) {
    GhosttyPoint pt = screen_point(y);
    for (uint16_t x = 0; x < columns; ++x) {
        pt.value.coordinate.x = x;
        GhosttyGridRef ref = GHOSTTY_INIT_SIZED(GhosttyGridRef);
        GhosttyCell cell;
        GhosttyCellWide wide;
        if (ghostty_terminal_grid_ref(vt, pt, &ref) != GHOSTTY_SUCCESS ||
            ghostty_grid_ref_cell(&ref, &cell) != GHOSTTY_SUCCESS ||
            ghostty_cell_get(cell, GHOSTTY_CELL_DATA_WIDE, &wide) != GHOSTTY_SUCCESS) return false;
        if (wide == GHOSTTY_CELL_WIDE_NARROW) ++*length;
        if (wide == GHOSTTY_CELL_WIDE_WIDE) {
            GhosttyStyle style = GHOSTTY_INIT_SIZED(GhosttyStyle);
            if (ghostty_grid_ref_style(&ref, &style) != GHOSTTY_SUCCESS) return false;
            *length += style.invisible ? 2 : 1;
        }
    }
    return true;
}

bool terminal_history_index(GhosttyTerminal vt, TerminalHistory *h) {
    GhosttyTerminalScreen screen;
    uint16_t columns, height;
    size_t count;
    if (ghostty_terminal_get(vt, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &screen) != GHOSTTY_SUCCESS ||
        screen != GHOSTTY_TERMINAL_SCREEN_PRIMARY ||
        ghostty_terminal_get(vt, GHOSTTY_TERMINAL_DATA_COLS, &columns) != GHOSTTY_SUCCESS ||
        ghostty_terminal_get(vt, GHOSTTY_TERMINAL_DATA_ROWS, &height) != GHOSTTY_SUCCESS ||
        ghostty_terminal_get(vt, h->include_viewport ? GHOSTTY_TERMINAL_DATA_TOTAL_ROWS : GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS, &count) != GHOSTTY_SUCCESS ||
        count > 131072) return false;
    // The hidden viewport is readable, but the shell can redraw it before
    // the next index. Anchor only in scrollback (or row zero when empty).
    size_t scrollback = count;
    if (h->include_viewport &&
        (ghostty_terminal_get(vt, GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS, &scrollback) != GHOSTTY_SUCCESS ||
         scrollback > count)) return false;
    if (!h->graphemes || count > h->capacity) {
        uint32_t capacity = count + 512;
        void *grown = realloc(h->lines, capacity * sizeof(*h->lines));
        if (!grown) return false;
        h->lines = grown;
        grown = realloc(h->graphemes, (capacity + 1) * sizeof(*h->graphemes));
        if (!grown) return false;
        h->graphemes = grown;
        h->capacity = capacity;
    }

    uint32_t start = 0;
    uint64_t line = h->live ? h->live : 1;
    GhosttyPointCoordinate anchor;
    if (h->tail && ghostty_tracked_grid_ref_point(h->tail, GHOSTTY_POINT_TAG_SCREEN, &anchor) == GHOSTTY_SUCCESS) {
        line = h->rows ? h->lines[h->scrollback ? h->scrollback - 1 : 0] : h->live;
        if (h->columns == columns && anchor.y < h->scrollback && anchor.y < count) {
            // Discard the pruned prefix. Recheck the tail wrap before extending.
            start = anchor.y;
            memmove(h->graphemes, h->graphemes + h->scrollback - 1 - start,
                    (start + 1) * sizeof(*h->graphemes));
            memmove(h->lines, h->lines + h->scrollback - 1 - start, start * sizeof(*h->lines));
        } else {
            // Reflow changes physical row numbers, never the number of hard breaks.
            for (uint32_t y = anchor.y; y > 0; y--) {
                bool wrap;
                if (!row_flag(vt, y - 1, GHOSTTY_ROW_DATA_WRAP, &wrap)) goto invalid;
                if (!wrap && --line == 0) goto invalid;
            }
        }
    } else if (h->tail) {
        // No overlap with the previous index. Do not reuse an evicted identity.
        line = h->high + 1;
    }
    if (!start) h->graphemes[0] = 0;
    for (uint32_t y = start; y < count; ++y) {
        bool wrap;
        if (!row_flag(vt, y, GHOSTTY_ROW_DATA_WRAP, &wrap)) goto invalid;
        h->lines[y] = line;
        uint32_t offset = 0;
        if (wrap) {
            offset = h->graphemes[y];
            if (!wrapped_length(vt, y, columns, &offset)) goto invalid;
        } else ++line;
        h->graphemes[y + 1] = offset;
    }
    if (!row_flag(vt, 0, GHOSTTY_ROW_DATA_WRAP_CONTINUATION, &h->truncated_head)) goto invalid;
    if (!h->truncated_head) {
        if (h->head) ghostty_tracked_grid_ref_free(h->head);
        h->head = NULL;
    } else if (!h->head || h->columns != columns ||
               ghostty_tracked_grid_ref_point(h->head, GHOSTTY_POINT_TAG_SCREEN, &anchor) != GHOSTTY_SUCCESS ||
               anchor.x || anchor.y) {
        GhosttyPoint first = screen_point(0);
        GhosttyResult status = h->head ? ghostty_tracked_grid_ref_set(h->head, vt, first)
                                      : ghostty_terminal_grid_ref_track(vt, first, &h->head);
        if (status != GHOSTTY_SUCCESS) goto invalid;
        ++h->head_generation;
    }
    {
        GhosttyPoint last = screen_point(scrollback ? scrollback - 1 : 0);
        GhosttyResult status = h->tail ? ghostty_tracked_grid_ref_set(h->tail, vt, last)
                                      : ghostty_terminal_grid_ref_track(vt, last, &h->tail);
        if (status != GHOSTTY_SUCCESS) goto invalid;
    }
    h->columns = columns;
    h->rows = count;
    h->scrollback = scrollback;
    h->live = line;
    if (h->high < line + height) h->high = line + height;
    return true;
invalid:
    if (h->head) ghostty_tracked_grid_ref_free(h->head);
    h->head = NULL;
    if (h->tail) ghostty_tracked_grid_ref_free(h->tail);
    h->tail = NULL;
    h->rows = 0;
    h->live = h->high + 1;
    return false;
}
