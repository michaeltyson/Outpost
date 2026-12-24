// Exercise a real full-screen editor without loading user plugins or writing files.
#include "../grid.h"
#include <assert.h>
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <unistd.h>
#include <util.h>

static void reply(GhosttyTerminal vt, void *context, const uint8_t *bytes, size_t n) {
    (void)vt;
    assert(write(*(int *)context, bytes, n) == (ssize_t)n);
}

static bool first_line(const TerminalGrid *grid, const char *expected) {
    if (strlen(expected) > grid->columns) return false;
    for (size_t i = 0; expected[i]; ++i) {
        TerminalCell cell = grid->cells[i];
        if (cell.count != 1 || grid->scalars[cell.offset] != (uint32_t)expected[i]) return false;
    }
    return true;
}

int main(void) {
    int master;
    struct winsize size = {.ws_row = 24, .ws_col = 80};
    pid_t child = forkpty(&master, NULL, NULL, &size);
    assert(child >= 0);
    if (child == 0) {
        char *env[] = {"PATH=/usr/bin:/bin", "TERM=xterm-256color", "HOME=/var/empty", NULL};
        execle("/usr/bin/vim", "vim", "-Nu", "NONE", "-n", "-i", "NONE", "-X",
               "-c", "autocmd VimResized * call setline(1, 'width=' . &columns)",
               "-c", "call setline(1, 'ready')", (char *)NULL, env);
        _exit(127);
    }

    alarm(15);
    GhosttyTerminal vt;
    assert(ghostty_terminal_new(NULL, &vt, 80, 24) == GHOSTTY_SUCCESS);
    assert(ghostty_terminal_set(vt, GHOSTTY_TERMINAL_OPT_USERDATA, &master) == GHOSTTY_SUCCESS);
    assert(ghostty_terminal_set(vt, GHOSTTY_TERMINAL_OPT_WRITE_PTY, (const void *)reply) == GHOSTTY_SUCCESS);
    TerminalGrid before = {0}, after = {0};
    bool resized = false, exiting = false;
    uint8_t buffer[4096];
    ssize_t n;
    while ((n = read(master, buffer, sizeof(buffer))) > 0) {
        ghostty_terminal_vt_write(vt, buffer, n);
        if (exiting) continue;
        if (!resized) {
            assert(terminal_grid_capture(vt, &before));
            if (!first_line(&before, "ready")) continue;
            assert(before.screen == GHOSTTY_TERMINAL_SCREEN_ALTERNATE);
            size.ws_col = 60;
            assert(ghostty_terminal_resize(vt, 60, 24, 8, 16) == GHOSTTY_SUCCESS);
            assert(ioctl(master, TIOCSWINSZ, &size) == 0);
            resized = true;
        } else {
            assert(terminal_grid_capture(vt, &after));
            if (!first_line(&after, "width=60")) continue;
            assert(write(master, ":qa!\r", 5) == 5);
            exiting = true;
        }
    }
    assert(n == 0 || errno == EIO);
    close(master);
    int status;
    assert(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    assert(exiting && first_line(&before, "ready"));
    assert(terminal_grid_capture(vt, &after));
    assert(after.screen == GHOSTTY_TERMINAL_SCREEN_PRIMARY);
    terminal_grid_clear(&before);
    terminal_grid_clear(&after);
    ghostty_terminal_free(vt);
    puts("Live Vim resize, preserved frozen grid and primary screen restoration passed");
}
