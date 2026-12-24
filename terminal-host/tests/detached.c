// A shell asks for its cursor position while no renderer is attached.
// Feed bytes individually to exercise split UTF-8 and escape sequences.
#include <assert.h>
#include <errno.h>
#include "../grid.h"
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>
#include <util.h>

#define CHECK(call) assert((call) == GHOSTTY_SUCCESS)

static void reply(GhosttyTerminal vt, void *context, const uint8_t *data, size_t count) {
    (void)vt;
    assert(write(*(int *)context, data, count) == (ssize_t)count);
}

static void verify_grid(const TerminalGrid *grid) {
    assert(grid->screen == GHOSTTY_TERMINAL_SCREEN_PRIMARY);
    assert(grid->columns == 12 && grid->rows == 6 && grid->wrapped[0]);
    const TerminalCell *wide = &grid->cells[12];
    assert(wide->width == GHOSTTY_CELL_WIDE_WIDE);
    assert(wide->count == 1 && grid->scalars[wide->offset] == 0x754c);
    assert(wide->style.fg_color.tag == GHOSTTY_STYLE_COLOR_RGB);
    GhosttyColorRgb rgb = wide->style.fg_color.value.rgb;
    assert(rgb.r == 1 && rgb.g == 2 && rgb.b == 3);
    const TerminalCell *accent = &grid->cells[14];
    assert(accent->count == 2 && grid->scalars[accent->offset] == 'e');
    assert(grid->scalars[accent->offset + 1] == 0x301);
}

int main(void) {
    struct winsize size = {.ws_row = 6, .ws_col = 12};
    int master;
    pid_t child = forkpty(&master, NULL, NULL, &size);
    assert(child >= 0);
    if (!child) {
        char *env[] = {"PATH=/usr/bin:/bin", "TERM=xterm-256color", NULL};
        execle("/bin/sh", "sh", "-c",
               "stty raw -echo || exit 1; "
               "printf '123456789012\\033[38;2;1;2;3m界é\\033[0m'; "
               "printf '\\033[?1049h\\033[2J\\033[3;4H\\033[6n'; "
               "answer=$(dd bs=1 count=6 2>/dev/null); "
               "test \"$answer\" = \"$(printf '\\033[3;4R')\" || exit 2; "
               "printf '\\033[?1049l'", (char *)NULL, env);
        _exit(127);
    }
    alarm(10);
    GhosttyTerminal vt;
    CHECK(ghostty_terminal_new(NULL, &vt, size.ws_col, size.ws_row));
    CHECK(ghostty_terminal_set(vt, GHOSTTY_TERMINAL_OPT_USERDATA, &master));
    CHECK(ghostty_terminal_set(vt, GHOSTTY_TERMINAL_OPT_WRITE_PTY, (const void *)reply));
    uint8_t byte;
    ssize_t n;
    while ((n = read(master, &byte, 1)) > 0)
        ghostty_terminal_vt_write(vt, &byte, 1);
    assert(n == 0 || errno == EIO);
    close(master);
    int status;
    assert(waitpid(child, &status, 0) == child);
    assert(WIFEXITED(status) && WEXITSTATUS(status) == 0);
    TerminalGrid frozen = {0}, current = {0};
    assert(terminal_grid_capture(vt, &frozen));
    CHECK(ghostty_terminal_resize(vt, 16, 6, 8, 16));
    assert(terminal_grid_capture(vt, &current));
    const char *erase = "\033]4;2;#113355\007\033]10;#223344\007\033]11;#445566\007\033]12;#778899\007"
                        "\033[3;1H\033[48;2;45;67;89m\033[2K\033[4;1H\033[42m\033[2K\033[6 q";
    ghostty_terminal_vt_write(vt, (const uint8_t *)erase, strlen(erase));
    assert(terminal_grid_capture(vt, &current));
    assert(current.cursor_style == GHOSTTY_RENDER_STATE_CURSOR_VISUAL_STYLE_BAR);
    assert(current.palette[2].b == 0x55);
    assert(current.foreground.tag == GHOSTTY_STYLE_COLOR_RGB && current.foreground.value.rgb.r == 0x22);
    assert(current.background.tag == GHOSTTY_STYLE_COLOR_RGB && current.background.value.rgb.r == 0x44);
    assert(current.cursor_color.tag == GHOSTTY_STYLE_COLOR_RGB && current.cursor_color.value.rgb.r == 0x77);
    GhosttyStyleColor background = current.cells[32].style.bg_color;
    assert(background.tag == GHOSTTY_STYLE_COLOR_RGB && background.value.rgb.g == 67);
    background = current.cells[48].style.bg_color;
    assert(background.tag == GHOSTTY_STYLE_COLOR_PALETTE && background.value.palette == 2);
    ghostty_terminal_free(vt);
    verify_grid(&frozen);
    assert(current.columns == 16 && !current.wrapped[0]);
    assert(current.scalars[current.cells[12].offset] == 0x754c);
    terminal_grid_clear(&current);
    terminal_grid_clear(&frozen);
    CHECK(ghostty_terminal_new(NULL, &vt, 6, 2));
    size_t bytes = 1024 * 1024;
    CHECK(ghostty_terminal_set(vt, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &bytes));
    const uint8_t sample[] = "\033[31mabcdefg  \r\n界\r\nnext\r\nlast";
    ghostty_terminal_vt_write(vt, sample, sizeof(sample) - 1);
    assert(terminal_history_capture(vt, 0, 3, &current));
    assert(current.wrapped[0] && !current.wrapped[1] && current.scalars[0] == 'a');
    assert(current.cells[7].count && current.scalars[current.cells[7].offset] == ' ');
    assert(current.scalars[current.cells[12].offset] == 0x754c);
    assert(!terminal_history_capture(vt, 1, 3, &current));
    assert(!terminal_history_capture(vt, 0, 0, &current));
    TerminalHistory history = {0};
    assert(terminal_history_index(vt, &history));
    assert(history.rows == 3 && history.lines[0] == 1 && history.lines[1] == 1 &&
           history.lines[2] == 2 && history.live == 3);
    const uint8_t more[] = "\r\nnew";
    ghostty_terminal_vt_write(vt, more, sizeof(more) - 1);
    assert(terminal_history_index(vt, &history));
    assert(history.rows == 4 && history.lines[3] == 3 && history.live == 4);
    CHECK(ghostty_terminal_resize(vt, 12, 2, 8, 16));
    assert(terminal_history_index(vt, &history));
    assert(history.rows == 3 && history.lines[0] == 1 && history.lines[2] == 3 && history.live == 4);
    const uint8_t wrap[] = "\033[Habcdefghijklm";
    ghostty_terminal_vt_write(vt, wrap, sizeof(wrap) - 1);
    history.include_viewport = true;
    assert(terminal_history_index(vt, &history) && history.rows == 5);
    const uint8_t redraw[] = "\033[?1049happ\033[?1049l\033[2J\033[H";
    ghostty_terminal_vt_write(vt, redraw, sizeof(redraw) - 1);
    history.include_viewport = false;
    assert(terminal_history_index(vt, &history));
    assert(history.rows == 3 && history.lines[0] == 1 && history.lines[2] == 3 && history.live == 4);
    terminal_history_clear(&history);
    GhosttyTerminal unicode;
    CHECK(ghostty_terminal_new(NULL, &unicode, 6, 2));
    CHECK(ghostty_terminal_set(unicode, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &bytes));
    const uint8_t wide[] = "界ábcd123456x";
    ghostty_terminal_vt_write(unicode, wide, sizeof(wide)-1);
    assert(terminal_history_index(unicode, &history));
    assert(history.rows == 1 && history.graphemes[1] == 5);
    history.include_viewport = true;
    assert(terminal_history_index(unicode, &history));
    assert(history.graphemes[2] == 11 && history.graphemes[3] == 0);
    terminal_history_clear(&history);
    ghostty_terminal_free(unicode);
    GhosttyTerminal empty;
    CHECK(ghostty_terminal_new(NULL, &empty, 10, 3));
    assert(terminal_history_index(empty, &history) && history.live == 1);
    const uint8_t reset[] = "\033c";
    ghostty_terminal_vt_write(empty, reset, sizeof(reset) - 1);
    assert(terminal_history_index(empty, &history) && history.live > 1);
    size_t cap = 20;
    CHECK(ghostty_terminal_set(empty, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES, &cap));
    for (int i = 0; i < 5000; ++i)
        ghostty_terminal_vt_write(empty, (const uint8_t *)"abcdefghij", 10);
    assert(terminal_history_index(empty, &history));
    assert(history.rows < 4997 && history.truncated_head);
    uint64_t head = history.head_generation;
    ghostty_terminal_vt_write(empty, (const uint8_t *)"\033[31m", 5);
    assert(terminal_history_index(empty, &history) && history.head_generation == head);
    for (int i = 0; i < 5000; ++i)
        ghostty_terminal_vt_write(empty, (const uint8_t *)"abcdefghij", 10);
    assert(terminal_history_index(empty, &history) && history.head_generation > head);
    terminal_history_clear(&history);
    const uint8_t mouse[] = "\033[?1000h\033[?1016h";
    ghostty_terminal_vt_write(empty, mouse, sizeof(mouse) - 1);
    assert(!terminal_cell_mouse(empty));
    ghostty_terminal_free(empty);
    ghostty_terminal_free(vt);
    assert(current.rows == 3 && current.cells[0].style.fg_color.value.palette == 1);
    terminal_grid_clear(&current);
    puts("Detached shell query, alternate screen, styles, graphemes and reflow passed");
}
