#pragma once

#include <ghostty/vt.h>

// Detached copy. No Ghostty grid references survive the next PTY read.
typedef struct {
    GhosttyStyle style;
    GhosttyCellWide width;
    uint32_t offset, count;
} TerminalCell;

typedef struct {
    uint16_t columns, rows, cursor_x, cursor_y;
    bool cursor_visible, mouse_tracking;
    GhosttyRenderStateCursorVisualStyle cursor_style;
    GhosttyStyleColor foreground, background, cursor_color;
    GhosttyColorRgb palette[256];
    GhosttyTerminalScreen screen;
    bool *wrapped;
    TerminalCell *cells;
    uint32_t *scalars;
    size_t used;
} TerminalGrid;

// Zero-initialize before first use. Call on the terminal owner queue. On failure the previous grid stays intact.
bool terminal_cell_mouse(GhosttyTerminal terminal);
bool terminal_grid_capture(GhosttyTerminal terminal, TerminalGrid *grid);
bool terminal_primary_capture(GhosttyTerminal terminal, uint32_t first, uint16_t rows, TerminalGrid *grid);
bool terminal_history_capture(GhosttyTerminal terminal, uint32_t first, uint16_t rows, TerminalGrid *grid);
void terminal_grid_clear(TerminalGrid *grid);

// Track the history tail and, only when clipped, the surviving first cell.
typedef struct {
    GhosttyTrackedGridRef tail, head;
    uint64_t head_generation;
    uint64_t *lines;
    uint32_t *graphemes; // Includes the first live row at index rows.
    uint64_t live, high;
    uint32_t rows, scrollback, capacity;
    bool truncated_head, include_viewport;
    uint16_t columns;
} TerminalHistory;

bool terminal_history_index(GhosttyTerminal terminal, TerminalHistory *history);
void terminal_history_clear(TerminalHistory *history);
