#include "../session.h"
#include <assert.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>
#include <time.h>

static void tick(TerminalSession *s) {
    struct pollfd fd = session_events(s);
    assert(poll(&fd, 1, 10) >= 0);
    session_service(s, fd.revents);
}

static bool starts_with(TerminalGrid *grid, const char *text) {
    for (size_t i = 0; text[i]; ++i) {
        TerminalCell cell = grid->cells[i];
        if (!cell.count || grid->scalars[cell.offset] != (uint32_t)text[i]) return false;
    }
    return true;
}

int main(void) {
    alarm(15);
    char *env[] = {"PATH=/usr/bin:/bin", "TERM=xterm-256color", NULL};
    char *args[] = {"sh", "-c",
        "stty -echo; saved=$$; printf ready; read command; "
        "test \"$command\" = run && test \"$PWD\" = /private/tmp || exit 2; "
        "test \"$(stty size)\" = '10 60' || exit 3; "
        "dd if=/dev/zero bs=4096 count=80 2>/dev/null | tr '\\000' x; "
        "printf '\\033[2J\\033[Hback'; read command; "
        "test \"$command\" = done && test \"$saved\" = \"$$\" || exit 4; "
        "printf '\\033[2J\\033[Hfinished'; exit 7", NULL};
    // A shell may enter a searchable folder even without directory listing rights.
    char folder[] = "/private/tmp/outpost-traverse.XXXXXX";
    assert(mkdtemp(folder));
    assert(chmod(folder, 0100) == 0);
    char *probe[] = {"sh", "-c", "test \"$PWD\" = \"$1\"", "sh", folder, NULL};
    TerminalSession *entered = session_spawn(folder, "/bin/sh", probe, env, 40, 8);
    assert(entered);
    int probe_status;
    while (!session_exited(entered, &probe_status)) tick(entered);
    assert(WIFEXITED(probe_status) && WEXITSTATUS(probe_status) == 0);
    session_destroy(entered);
    assert(rmdir(folder) == 0);

    assert(!session_spawn("/dev/null", "/bin/sh", args, env, 40, 8));
    assert(!session_spawn("/private/tmp", "/dev/null", args, env, 40, 8));
    assert(errno == EACCES);
    TerminalSession *s = session_spawn("/private/tmp", "/bin/sh", args, env, 40, 8);
    assert(s);
    TerminalGrid grid = {0};
    do {
        tick(s);
        assert(session_snapshot(s, &grid));
    } while (!starts_with(&grid, "ready"));
    uint64_t first = session_attach(s).lease;
    assert(session_input(s, first, 1, "wrong\n", 6));
    uint64_t lease = session_attach(s).lease;
    assert(session_receipt(s).state == INPUT_CANCELLED);
    session_detach(s, first);
    assert(!session_resize(s, first, 70, 10));
    assert(!session_input(s, first, 2, "stale\n", 6));
    assert(!session_input(s, lease, 1, "duplicate\n", 10));
    assert(!session_input(s, lease, 3, "gap\n", 4));
    assert(session_resize(s, lease, 60, 10));
    assert(session_input(s, lease, 2, "run\n", 4));
    terminal_grid_clear(&grid);
    // The host loop services the PTY even when no viewer consumes the output.
    while (session_receipt(s).state == INPUT_PENDING) tick(s);
    assert(session_receipt(s).state == INPUT_WRITTEN);
    session_detach(s, lease);
    for (int i = 0; i < 50; i++) tick(s);
    lease = session_attach(s).lease;
    assert(session_receipt(s).sequence == 2 && session_receipt(s).state == INPUT_WRITTEN);
    do {
        tick(s);
        assert(session_snapshot(s, &grid));
    } while (!starts_with(&grid, "back"));
    assert(grid.columns == 60 && grid.rows == 10);
    assert(session_input(s, lease, 3, "done\n", 5));
    int status;
    while (!session_exited(s, &status)) tick(s);
    assert(session_receipt(s).state == INPUT_WRITTEN && WIFEXITED(status) && WEXITSTATUS(status) == 7);
    assert(session_snapshot(s, &grid) && starts_with(&grid, "finished"));
    assert(!session_input(s, lease, 4, "x", 1));
    terminal_grid_clear(&grid);
    session_destroy(s);
    args[2] = "printf 'line1\nline2\nline3\nline4'";
    s = session_spawn("/private/tmp", "/bin/sh", args, env, 16, 2);
    assert(s);
    while (!session_exited(s, &status)) tick(s);
    const TerminalHistory *history = session_history(s);
    assert(history && history->rows == 2 && history->live == 3 && session_archive_size(s) > 0);
    assert(session_history_page(s, 0, 2, &grid));
    assert(starts_with(&grid, "line1"));
    terminal_grid_clear(&grid);
    session_destroy(s);
    args[2] = "stty -echo; printf 'first\\r\\nsecond\\r\\nthird\\033[?1049h\\033[Happ\\033['; read command; printf '2;1Hintact'";
    s = session_spawn("/private/tmp", "/bin/sh", args, env, 16, 2);
    assert(s && !session_archive_history(s));
    do {
        tick(s);
        assert(session_snapshot(s, &grid));
    } while (grid.screen != GHOSTTY_TERMINAL_SCREEN_ALTERNATE || !starts_with(&grid, "app"));
    history = session_history(s);
    assert(history && history->rows == 3);
    assert(session_history_page(s, 1, 1, &grid) && starts_with(&grid, "second"));
    assert(!session_history_page(s, 3, 1, &grid));
    assert(session_snapshot(s, &grid) && grid.screen == GHOSTTY_TERMINAL_SCREEN_ALTERNATE);
    assert(starts_with(&grid, "app"));
    assert(session_input(s, session_attach(s).lease, 1, "\n", 1));
    while (!session_exited(s, &status)) tick(s);
    assert(session_snapshot(s, &grid) && grid.screen == GHOSTTY_TERMINAL_SCREEN_ALTERNATE);
    assert(starts_with(&grid, "app") && grid.cells[16].count && grid.scalars[grid.cells[16].offset] == 'i');
    history = session_archive_history(s);
    assert(history && history->rows == 3 && grid.screen == GHOSTTY_TERMINAL_SCREEN_ALTERNATE);
    assert(session_history_page(s, 0, 1, &grid) && starts_with(&grid, "first"));
    assert(session_history_page(s, 1, 1, &grid) && starts_with(&grid, "second"));
    assert(session_history_page(s, 2, 1, &grid) && starts_with(&grid, "third"));
    terminal_grid_clear(&grid);
    session_destroy(s);
    args[2] = "stty raw -echo; printf '\\033[?1hready'; "
              "exec /usr/bin/perl -e 'read(STDIN,$s,3); exit($s eq \"\\eOA\" ? 0 : 1)'";
    s = session_spawn("/private/tmp", "/bin/sh", args, env, 16, 2);
    assert(s);
    lease = session_attach(s).lease;
    do {
        tick(s);
        assert(session_snapshot(s, &grid));
    } while (!starts_with(&grid, "ready"));
    assert(!session_accepts_scroll_keys(s));
    assert(session_key(s, lease, 1, GHOSTTY_KEY_ARROW_UP));
    while (!session_exited(s, &status)) tick(s);
    assert(WIFEXITED(status) && WEXITSTATUS(status) == 0);
    terminal_grid_clear(&grid);
    session_destroy(s);
    // Force the pager exit and queued swipe into the same service tick.
    args[2] = "stty -echo; printf '\\033[?1049hready'; read trigger; "
              "printf '\\033[?1049l'; read command; test \"$command\" = ok";
    s = session_spawn("/private/tmp", "/bin/sh", args, env, 32, 8);
    assert(s);
    lease = session_attach(s).lease;
    while (!session_accepts_scroll_keys(s)) tick(s);
    assert(session_scroll_key(s, lease, 1, true));
    struct pollfd transition = session_events(s);
    assert(write(transition.fd, "\n", 1) == 1);
    transition.events = POLLIN;
    assert(poll(&transition, 1, 2000) == 1);
    // Simulate output becoming readable just after poll reported only POLLOUT.
    session_service(s, POLLOUT);
    assert(session_receipt(s).state == INPUT_CANCELLED);
    assert(session_scroll_key(s, lease, 2, true));
    session_service(s, POLLIN | POLLOUT);
    assert(session_receipt(s).state == INPUT_CANCELLED);
    assert(session_input(s, lease, 3, "ok\n", 3));
    while (!session_exited(s, &status)) tick(s);
    assert(WIFEXITED(status) && WEXITSTATUS(status) == 0);
    session_destroy(s);
    // Exercise the actual pager with more lines than fit on the alternate screen.
    args[2] = "/usr/bin/awk 'BEGIN { for(i=1;i<=100;i++) print i }' | /usr/bin/less";
    s = session_spawn("/private/tmp", "/bin/sh", args, env, 32, 8);
    assert(s);
    lease = session_attach(s).lease;
    do {
        tick(s);
        assert(session_snapshot(s, &grid));
    } while (!starts_with(&grid, "1"));
    assert(session_accepts_scroll_keys(s));
    assert(session_scroll_key(s, lease, 1, false));
    do {
        tick(s);
        assert(session_snapshot(s, &grid));
    } while (!starts_with(&grid, "2"));
    assert(session_scroll_key(s, lease, 2, true));
    do {
        tick(s);
        assert(session_snapshot(s, &grid));
    } while (!starts_with(&grid, "1"));
    assert(session_input(s, lease, 3, "q", 1));
    while (!session_exited(s, &status)) tick(s);
    assert(!session_accepts_scroll_keys(s));
    terminal_grid_clear(&grid);
    session_destroy(s);
    args[2] = "stty raw -echo; printf '\\033[?1000h\\033[?1006hready'; "
              "exec /usr/bin/perl -e 'read(STDIN,$s,28); exit($s eq \"\\e[<0;3;2M\\e[<0;3;2m\\e[<64;3;2M\" ? 0 : 1)'";
    s = session_spawn("/private/tmp", "/bin/sh", args, env, 16, 2);
    assert(s);
    lease = session_attach(s).lease;
    assert(!session_mouse(s, lease, 1, GHOSTTY_MOUSE_BUTTON_LEFT, 2, 1, 16, 2));
    do {
        tick(s);
        assert(session_snapshot(s, &grid));
    } while (!starts_with(&grid, "ready"));
    assert(grid.mouse_tracking);
    assert(!session_mouse(s, lease, 1, GHOSTTY_MOUSE_BUTTON_LEFT, 2, 1, 17, 2));
    assert(session_mouse(s, lease, 1, GHOSTTY_MOUSE_BUTTON_LEFT, 2, 1, 16, 2));
    while (session_receipt(s).state == INPUT_PENDING) tick(s);
    assert(session_mouse(s, lease, 2, GHOSTTY_MOUSE_BUTTON_FOUR, 2, 1, 16, 2));
    while (!session_exited(s, &status)) tick(s);
    assert(WIFEXITED(status) && WEXITSTATUS(status) == 0);
    terminal_grid_clear(&grid);
    session_destroy(s);
    // End with unread output. No more input is permitted during the drain.
    args[2] = "printf retained; exec sleep 10";
    s = session_spawn("/private/tmp", "/bin/sh", args, env, 40, 8);
    assert(s);
    lease = session_attach(s).lease;
    struct pollfd readable = session_events(s);
    assert(poll(&readable, 1, 2000) == 1);
    session_end(s);
    assert(!session_attach(s).lease && !session_input(s, lease, 1, "x", 1));
    while (!session_exited(s, &status)) tick(s);
    assert(WIFSIGNALED(status) && session_snapshot(s, &grid) && starts_with(&grid, "retained"));
    assert(!session_output_truncated(s));
    terminal_grid_clear(&grid);
    session_destroy(s);

    // Withhold EOF readiness to exercise the drain deadline. Leave the slave
    // output empty so Darwin can finish closing it before waitpid returns.
    args[2] = "exit 0";
    s = session_spawn("/private/tmp", "/bin/sh", args, env, 40, 8);
    assert(s);
    lease = session_attach(s).lease;
    while (!session_exited(s, &status)) {
        if (!session_resize(s, lease, 40, 8)) {
            assert(!session_input(s, lease, 1, "x", 1));
            break;
        }
        usleep(1000);
    }
    while (!session_exited(s, &status)) usleep(1000);
    assert(session_output_truncated(s));
    session_destroy(s);

    args[2] = "stty raw -echo; printf '\\033[6n'; "
              "test \"$(dd bs=1 count=6 2>/dev/null)\" = \"$(printf '\\033[1;1R')\"";
    s = session_spawn("/private/tmp", "/bin/sh", args, env, 40, 8);
    assert(s);
    lease = session_attach(s).lease;
    char full[65536] = {0};
    assert(session_input(s, lease, 1, full, sizeof(full)));
    struct pollfd fd = session_events(s);
    fd.events = POLLIN;
    assert(poll(&fd, 1, 2000) == 1);
    session_service(s, POLLIN);
    assert(!session_reply_overflow(s));
    session_detach(s, lease);
    while (!session_exited(s, &status)) tick(s);
    assert(WIFEXITED(status) && WEXITSTATUS(status) == 0);
    session_destroy(s);

    args[2] = "stty raw -echo; printf ready; sleep 2";
    s = session_spawn("/private/tmp", "/bin/sh", args, env, 40, 8);
    assert(s);
    lease = session_attach(s).lease;
    fd = session_events(s);
    assert(poll(&fd, 1, 2000) == 1);
    session_service(s, POLLIN);
    assert(session_input(s, lease, 1, full, sizeof(full)));
    session_service(s, POLLOUT);
    assert(session_receipt(s).state == INPUT_PENDING);
    SessionAttachment resumed = session_attach(s);
    lease = resumed.lease;
    assert(resumed.prior.state == INPUT_PARTIAL && resumed.prior.sequence == 1);
    assert(!session_input(s, lease, 1, full, sizeof(full)));
    session_destroy(s);

    args[2] = "stty raw -echo; printf '\\033[?2004hready'; "
              "exec /usr/bin/perl -e 'while (sysread(STDIN,$chunk,4096)) { $data .= $chunk; "
              "last if $data =~ /END\\z/ } "
              "exit($data =~ /\\A\\e\\[200~x{0,4090}\\e\\[201~\\e\\[200~ok\\e\\[201~END\\z/ ? 0 : 1)'";
    s = session_spawn("/private/tmp", "/bin/sh", args, env, 40, 8);
    assert(s);
    lease = session_attach(s).lease;
    do {
        tick(s);
        assert(session_snapshot(s, &grid));
    } while (!starts_with(&grid, "ready"));
    terminal_grid_clear(&grid);
    memset(full, 'x', sizeof(full));
    assert(session_paste(s, lease, 1, full, sizeof(full)));
    session_service(s, POLLOUT);
    resumed = session_attach(s);
    assert(resumed.prior.state == INPUT_PARTIAL);
    assert(!session_input(s, resumed.lease, 2, "x", 1));
    while (session_events(s).events & POLLOUT) tick(s);
    assert(session_receipt(s).state == INPUT_PARTIAL);
    assert(session_paste(s, resumed.lease, 2, "ok", 2));
    while (session_events(s).events & POLLOUT) tick(s);
    assert(session_receipt(s).state == INPUT_WRITTEN);
    assert(session_input(s, resumed.lease, 3, "END", 3));
    while (!session_exited(s, &status)) tick(s);
    assert(WIFEXITED(status) && WEXITSTATUS(status) == 0);
    session_destroy(s);

    // Deliberately withhold writable events until replies exhaust the queue.
    args[2] = "stty raw -echo; printf ready; read go; "
              "i=0; while [ $i -lt 2000 ]; do printf '\\033[6n'; i=$((i+1)); done; "
              "printf '\\033[2J\\033[Hburst-end'; "
              "dd of=/dev/null bs=1 count=1 2>/dev/null; sleep 0.1; "
              "printf '\\033[6n'; exec cat >/dev/null";
    s = session_spawn("/private/tmp", "/bin/sh", args, env, 40, 8);
    assert(s);
    lease = session_attach(s).lease;
    fd = session_events(s);
    assert(poll(&fd, 1, 2000) == 1);
    session_service(s, POLLIN);
    assert(session_input(s, lease, 1, "go\n", 3));
    session_service(s, POLLOUT);
    assert(session_input(s, lease, 2, full, sizeof(full)));
    while (!session_reply_overflow(s)) {
        fd = session_events(s);
        fd.events = POLLIN;
        assert(poll(&fd, 1, 2000) == 1);
        session_service(s, POLLIN);
    }
    do {
        assert(session_snapshot(s, &grid));
        if (starts_with(&grid, "burst-end")) break;
        fd.events = POLLIN;
        assert(poll(&fd, 1, 2000) == 1);
        session_service(s, POLLIN);
    } while (true);
    terminal_grid_clear(&grid);
    resumed = session_attach(s);
    assert(!resumed.lease && resumed.reply_overflow && resumed.prior.state == INPUT_CANCELLED);
    while (session_events(s).events & POLLOUT) {
        fd.events = POLLOUT;
        assert(poll(&fd, 1, 2000) == 1);
        session_service(s, POLLOUT);
    }
    // A fresh query must get a reply even while the viewer is still absent.
    fd = session_events(s);
    assert(poll(&fd, 1, 2000) == 1);
    session_service(s, POLLIN);
    assert(session_events(s).events & POLLOUT);
    while (session_events(s).events & POLLOUT) tick(s);
    resumed = session_attach(s);
    assert(resumed.lease && resumed.reply_overflow && !session_reply_overflow(s));
    assert(session_input(s, resumed.lease, 3, "x", 1));
    session_destroy(s);

    uint64_t started = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    args[2] = "trap '' HUP; sleep 2 & exit 9";
    s = session_spawn("/private/tmp", "/bin/sh", args, env, 40, 8);
    assert(s);
    lease = session_attach(s).lease;
    while (!session_exited(s, &status)) tick(s);
    assert(WIFEXITED(status) && WEXITSTATUS(status) == 9);
    assert(clock_gettime_nsec_np(CLOCK_MONOTONIC) - started < 1500000000);
    assert(!session_input(s, lease, 1, "x", 1));
    session_destroy(s);
    puts("Detached PTY drain, working directory, resize, resume and final output passed");
}
