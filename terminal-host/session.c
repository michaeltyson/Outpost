#include "session.h"
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <unistd.h>
#include <time.h>
#include <util.h>

struct TerminalSession {
    GhosttyTerminal vt;
    TerminalHistory history;
    uint64_t indexed_revision;
    int master;
    pid_t pid;
    int status;
    uint64_t drain_deadline;
    bool truncated, ending;
    uint64_t generation, active, revision;
    InputReceipt receipt;
    size_t input_start, input_left;
    bool overflow;
    bool scroll_key;
    uint8_t pending[65536 + 8192];
    size_t length;
    size_t input_size;
    uint8_t *paste;
    size_t paste_offset, paste_size;
    uint64_t paste_deadline;
    bool bracketed, cleaning;
};

static bool valid_size(uint16_t columns, uint16_t rows) {
    return columns && rows && columns <= 512 && rows <= 512 && (size_t)columns * rows <= 65536;
}

static const char begin_paste[] = "\033[200~", end_paste[] = "\033[201~";
enum { marker = sizeof(begin_paste) - 1 };

static void clear_paste(TerminalSession *s) {
    free(s->paste);
    s->paste = NULL;
    s->cleaning = false;
}

void session_cancel_paste(TerminalSession *s, uint64_t lease) {
    if (!lease || lease != s->active || !s->paste || s->cleaning) return;
    size_t sent = s->paste_offset;
    s->receipt.state = sent ? INPUT_PARTIAL : INPUT_CANCELLED;
    if (!sent || !s->bracketed) {
        clear_paste(s);
        return;
    }
    // Finish a partially written opener or closer exactly once. Never send
    // the remainder of the user's text after the attachment has gone away.
    size_t closing = s->paste_size - marker;
    if (sent < marker) {
        memcpy(s->paste + marker, end_paste, marker);
        s->paste_size = 2 * marker;
    } else if (sent < closing) {
        s->paste_offset = closing;
    }
    s->cleaning = true;
}

bool session_paste(TerminalSession *s, uint64_t lease, uint64_t sequence,
                   const void *data, size_t size) {
    if (!lease || lease != s->active || s->pid <= 0 || s->master < 0 ||
        s->overflow || s->length || s->paste || !size || size > 1024 * 1024 ||
        !sequence || sequence != s->receipt.sequence + 1) return false;
    GhosttyTerminalModeConfig mode = {.mode = GHOSTTY_MODE_BRACKETED_PASTE};
    if (ghostty_terminal_get(s->vt, GHOSTTY_TERMINAL_DATA_MODE, &mode) != GHOSTTY_SUCCESS) return false;
    s->paste_size = size + (mode.value ? 2 * marker : 0);
    s->paste = malloc(s->paste_size);
    if (!s->paste) return false;
    s->bracketed = mode.value;
    s->paste_offset = 0;
    if (mode.value) {
        memcpy(s->paste, begin_paste, marker);
        memcpy(s->paste + marker + size, end_paste, marker);
    }
    memcpy(s->paste + (mode.value ? marker : 0), data, size);
    s->paste_deadline = clock_gettime_nsec_np(CLOCK_MONOTONIC) + 30000000000ULL;
    s->receipt = (InputReceipt){sequence, INPUT_PENDING};
    return true;
}

static void cancel_input(TerminalSession *s) {
    if (!s->input_left) return;
    // Remove only the old viewer’s unwritten bytes. Keep terminal replies
    // queued on either side of them in their original order.
    size_t end = s->input_start + s->input_left;
    memmove(s->pending + s->input_start, s->pending + end, s->length - end);
    s->length -= s->input_left;
    s->receipt.state = s->input_left == s->input_size ? INPUT_CANCELLED : INPUT_PARTIAL;
    s->input_left = 0;
}

void session_detach(TerminalSession *s, uint64_t lease) {
    if (!lease || lease != s->active) return;
    session_cancel_paste(s, lease);
    s->active = 0;
    cancel_input(s);
}

SessionAttachment session_attach(TerminalSession *s) {
    session_detach(s, s->active);
    SessionAttachment result = {.prior = s->receipt, .reply_overflow = s->overflow};
    if (s->ending || s->generation == UINT64_MAX || (s->overflow && s->length)) return result;
    s->overflow = false;
    result.lease = s->active = ++s->generation;
    return result;
}

InputReceipt session_receipt(const TerminalSession *s) { return s->receipt; }
bool session_reply_overflow(const TerminalSession *s) { return s->overflow; }

static void hangup(TerminalSession *s) {
    session_detach(s, s->active);
    if (s->master >= 0) close(s->master);
    s->master = -1;
    clear_paste(s);
    s->length = 0;
}

bool session_input(TerminalSession *s, uint64_t lease, uint64_t sequence,
                   const void *data, size_t size) {
    if (!lease || lease != s->active || s->pid <= 0 || s->master < 0 ||
        s->paste || s->overflow || !size || s->length >= 65536 || size > 65536 - s->length ||
        s->input_left || !sequence || sequence != s->receipt.sequence + 1) return false;
    s->receipt = (InputReceipt){sequence, INPUT_PENDING};
    s->scroll_key = false;
    s->input_start = s->length;
    s->input_left = s->input_size = size;
    memcpy(s->pending + s->length, data, size);
    s->length += size;
    return true;
}

bool session_mouse(TerminalSession *s, uint64_t lease, uint64_t sequence,
                   GhosttyMouseButton button, uint16_t x, uint16_t y, uint16_t columns, uint16_t rows) {
    uint16_t width, height;
    if (x >= columns || y >= rows || !lease || s->active != lease ||
        ghostty_terminal_get(s->vt, GHOSTTY_TERMINAL_DATA_COLS, &width) != GHOSTTY_SUCCESS ||
        ghostty_terminal_get(s->vt, GHOSTTY_TERMINAL_DATA_ROWS, &height) != GHOSTTY_SUCCESS ||
        width != columns || height != rows ||
        !terminal_cell_mouse(s->vt)) return false;
    GhosttyMouseEncoder encoder;
    if (ghostty_mouse_encoder_new(NULL, &encoder) != GHOSTTY_SUCCESS) return false;
    GhosttyMouseEncoderSize size = {.size = sizeof(size), .screen_width = columns, .screen_height = rows,
                                   .cell_width = 1, .cell_height = 1};
    ghostty_mouse_encoder_setopt_from_terminal(encoder, s->vt);
    ghostty_mouse_encoder_setopt(encoder, GHOSTTY_MOUSE_ENCODER_OPT_SIZE, &size);
    GhosttyMouseEvent event;
    bool submitted = false;
    if (ghostty_mouse_event_new(NULL, &event) == GHOSTTY_SUCCESS) {
        ghostty_mouse_event_set_position(event, (GhosttyMousePosition){.x = x, .y = y});
        ghostty_mouse_event_set_button(event, button);
        char bytes[128];
        size_t used = 0;
        // A tap is a single ordered input. Wheel reports have no release.
        for (int i = 0; i < (button == GHOSTTY_MOUSE_BUTTON_LEFT ? 2 : 1); i++) {
            ghostty_mouse_event_set_action(event, i ? GHOSTTY_MOUSE_ACTION_RELEASE : GHOSTTY_MOUSE_ACTION_PRESS);
            size_t length;
            if (ghostty_mouse_encoder_encode(encoder, event, bytes + used, sizeof(bytes) - used, &length)
                != GHOSTTY_SUCCESS) { used = 0; break; }
            used += length;
        }
        if (used) submitted = session_input(s, lease, sequence, bytes, used);
        ghostty_mouse_event_free(event);
    }
    ghostty_mouse_encoder_free(encoder);
    return submitted;
}

// Recheck the active screen at dispatch. A queued drag must not recall
// shell history after the pager exits or turn into keys in mouse mode.
bool session_accepts_scroll_keys(TerminalSession *s) {
    GhosttyTerminalScreen screen;
    bool mouse = false;
    return ghostty_terminal_get(s->vt, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &screen) == GHOSTTY_SUCCESS &&
        screen == GHOSTTY_TERMINAL_SCREEN_ALTERNATE &&
        ghostty_terminal_get(s->vt, GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING, &mouse) == GHOSTTY_SUCCESS && !mouse;
}

bool session_scroll_key(TerminalSession *s, uint64_t lease, uint64_t sequence, bool up) {
    if (!session_accepts_scroll_keys(s) ||
        !session_key(s, lease, sequence, up ? GHOSTTY_KEY_ARROW_UP : GHOSTTY_KEY_ARROW_DOWN)) return false;
    s->scroll_key = true;
    return true;
}

bool session_key(TerminalSession *s, uint64_t lease, uint64_t sequence, GhosttyKey key) {
    GhosttyKeyEncoder encoder;
    if (ghostty_key_encoder_new(NULL, &encoder) != GHOSTTY_SUCCESS) return false;
    ghostty_key_encoder_setopt_from_terminal(encoder, s->vt);
    GhosttyKeyEvent event;
    bool submitted = false;
    if (ghostty_key_event_new(NULL, &event) == GHOSTTY_SUCCESS) {
        ghostty_key_event_set_action(event, GHOSTTY_KEY_ACTION_PRESS);
        ghostty_key_event_set_key(event, key);
        char bytes[128];
        size_t length;
        if (ghostty_key_encoder_encode(encoder, event, bytes, sizeof(bytes), &length) == GHOSTTY_SUCCESS)
            submitted = session_input(s, lease, sequence, bytes, length);
        ghostty_key_event_free(event);
    }
    ghostty_key_encoder_free(encoder);
    return submitted;
}

static void reply(GhosttyTerminal vt, void *context, const uint8_t *data, size_t size) {
    (void)vt;
    TerminalSession *s = context;
    if (s->pid <= 0 || s->ending) return;
    if (size > sizeof(s->pending) - s->length) {
        s->overflow = true;
        session_detach(s, s->active);
        return;
    }
    memcpy(s->pending + s->length, data, size);
    s->length += size;
}

static int await_exec(int fd) {
    const uint64_t deadline = clock_gettime_nsec_np(CLOCK_MONOTONIC) + 2000000000;
    struct pollfd event = {.fd = fd, .events = POLLIN};
    for (;;) {
        uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC);
        if (now >= deadline) return ETIMEDOUT;
        int ready = poll(&event, 1, (int)((deadline - now + 999999) / 1000000));
        if (!ready) return ETIMEDOUT;
        if (ready < 0) {
            if (errno == EINTR) continue;
            return errno;
        }
        int reason;
        ssize_t n = read(fd, &reason, sizeof(reason));
        if (n == 0) return 0;
        if (n == sizeof(reason)) return reason;
        if (n < 0 && errno == EINTR) continue;
        return n < 0 ? errno : EIO;
    }
}

TerminalSession *session_spawn(const char *cwd, const char *executable,
                               char *const argv[], char *const env[],
                               uint16_t columns, uint16_t rows) {
    if (!valid_size(columns, rows) || cwd[0] != '/' || executable[0] != '/') return NULL;
    TerminalSession *s = calloc(1, sizeof(*s));
    if (!s) return NULL;
    s->master = -1;
    size_t bytes = 16 * 1024 * 1024, lines = 50000;
    if (ghostty_terminal_new(NULL, &s->vt, columns, rows) != GHOSTTY_SUCCESS ||
        ghostty_terminal_set(s->vt, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &bytes) != GHOSTTY_SUCCESS ||
        ghostty_terminal_set(s->vt, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES, &lines) != GHOSTTY_SUCCESS ||
        ghostty_terminal_set(s->vt, GHOSTTY_TERMINAL_OPT_USERDATA, s) != GHOSTTY_SUCCESS ||
        ghostty_terminal_set(s->vt, GHOSTTY_TERMINAL_OPT_WRITE_PTY, (const void *)reply) != GHOSTTY_SUCCESS)
        goto failed;
    struct winsize geometry = {.ws_row = rows, .ws_col = columns};
    // Successful exec closes the writer. Report child setup errors separately
    // from ordinary exits (a working shell can legitimately exit 126 or 127).
    int channel[2];
    if (pipe(channel)) goto failed;
    if (fcntl(channel[1], F_SETFD, FD_CLOEXEC)) {
        close(channel[0]);
        close(channel[1]);
        goto failed;
    }
    int master;
    s->pid = forkpty(&master, NULL, NULL, &geometry);
    if (s->pid == 0) {
        // Starting in a directory requires traversal, not a directory read.
        // Keep the lookup inside the bounded child setup handshake so a
        // protected or unavailable folder cannot stall the host before fork.
        if (chdir(cwd) == 0) {
            for (int fd = getdtablesize() - 1; fd >= 3; --fd)
                if (fd != channel[1]) close(fd);
            signal(SIGPIPE, SIG_DFL);
            execve(executable, argv, env);
        }
        int reason = errno;
        while (write(channel[1], &reason, sizeof(reason)) < 0 && errno == EINTR) {}
        _exit(127);
    }
    close(channel[1]);
    if (s->pid < 0) {
        close(channel[0]);
        goto failed;
    }
    s->master = master;
    int error = await_exec(channel[0]);
    close(channel[0]);
    if (error) {
        errno = error;
        goto failed;
    }
    if (fcntl(master, F_SETFL, O_NONBLOCK) || fcntl(master, F_SETFD, FD_CLOEXEC)) goto failed;
    return s;
failed:
    error = errno;
    session_destroy(s);
    errno = error;
    return NULL;
}

struct pollfd session_events(const TerminalSession *s) {
    return (struct pollfd){.fd = s->master, .events = POLLIN | ((s->length || s->paste) ? POLLOUT : 0)};
}

void session_service(TerminalSession *s, short events) {
    if (s->master < 0) return;
    if (events & POLLNVAL) { hangup(s); return; }
    // Bound work per tick and keep draining on HUP until the final bytes arrive.
    if (events & (POLLIN | POLLHUP | POLLERR)) {
        uint8_t data[16384];
        ssize_t n = read(s->master, data, sizeof(data));
        if (n > 0) {
            ghostty_terminal_vt_write(s->vt, data, n);
            s->revision++;
        }
        else if (n == 0 || (errno != EINTR && errno != EAGAIN)) hangup(s);
    }
    if ((events & POLLOUT) && !(events & (POLLHUP | POLLERR)) && s->paste) {
        size_t left = s->paste_size - s->paste_offset;
        ssize_t n = write(s->master, s->paste + s->paste_offset, left > 4096 ? 4096 : left);
        if (n > 0) {
            s->paste_offset += n;
            if (s->paste_offset == s->paste_size) {
                if (!s->cleaning) s->receipt.state = INPUT_WRITTEN;
                clear_paste(s);
            }
        } else if (n < 0 && errno != EAGAIN && errno != EINTR) hangup(s);
        return;
    }
    if ((events & POLLOUT) && !(events & (POLLHUP | POLLERR)) && s->length) {
        // A mode change may span reads. Drop a swipe behind unread output
        // rather than delaying input indefinitely. Never cancel a partially written escape sequence.
        if (s->scroll_key && s->input_left && s->input_left == s->input_size) {
            struct pollfd output = {.fd = s->master, .events = POLLIN};
            if (!session_accepts_scroll_keys(s) || poll(&output, 1, 0) != 0) {
                cancel_input(s);
                if (!s->length) return;
            }
        }
        ssize_t n = write(s->master, s->pending, s->length > 4096 ? 4096 : s->length);
        if (n > 0) {
            if (s->input_left) {
                size_t prefix = (size_t)n < s->input_start ? (size_t)n : s->input_start;
                s->input_start -= prefix;
                size_t consumed = (size_t)n - prefix;
                if (consumed >= s->input_left) {
                    s->input_left = 0;
                    s->receipt.state = INPUT_WRITTEN;
                } else {
                    s->input_left -= consumed;
                }
            }
            s->length -= n;
            memmove(s->pending, s->pending + n, s->length);
        } else if (n < 0 && errno != EAGAIN && errno != EINTR) hangup(s);
    }
}

bool session_exited(TerminalSession *s, int *status) {
    if (s->paste && clock_gettime_nsec_np(CLOCK_MONOTONIC) >= s->paste_deadline)
        session_cancel_paste(s, s->active);
    if (s->pid > 0 && waitpid(s->pid, &s->status, WNOHANG) == s->pid) {
        session_detach(s, s->active);
        clear_paste(s);
        s->pid = 0;
        s->length = 0;
        // A surviving job can keep the slave open. Drain buffered output but
        // never let it masquerade as a live, writable login shell.
        s->drain_deadline = clock_gettime_nsec_np(CLOCK_MONOTONIC) + 500000000;
    }
    if (!s->pid && s->master >= 0 && clock_gettime_nsec_np(CLOCK_MONOTONIC) >= s->drain_deadline) {
        s->truncated = true;
        hangup(s);
    }
    if (s->master >= 0 || s->pid > 0) return false;
    *status = s->status;
    return true;
}

uint64_t session_revision(const TerminalSession *s) { return s->revision; }

// Implemented by primary.zig. Callbacks must not feed, resize or yield the VT.
extern bool outpost_read_primary(GhosttyTerminal, void *, bool (*)(void *));

static bool index_primary(void *context) {
    TerminalSession *s = context;
    return terminal_history_index(s->vt, &s->history);
}

const TerminalHistory *session_history(TerminalSession *s) {
    if (!s->history.columns || s->indexed_revision != s->revision) {
        GhosttyTerminalScreen screen;
        if (ghostty_terminal_get(s->vt, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &screen) != GHOSTTY_SUCCESS) return NULL;
        s->history.include_viewport = screen == GHOSTTY_TERMINAL_SCREEN_ALTERNATE;
        if (!outpost_read_primary(s->vt, s, index_primary)) return NULL;
        s->indexed_revision = s->revision;
    }
    return &s->history;
}

const TerminalHistory *session_archive_history(TerminalSession *s) {
    if (s->pid || s->master >= 0) return NULL;
    return session_history(s);
}

size_t session_archive_size(TerminalSession *s) {
    GhosttyTerminalMemoryUsage usage = GHOSTTY_INIT_SIZED(GhosttyTerminalMemoryUsage);
    if (ghostty_terminal_get(s->vt, GHOSTTY_TERMINAL_DATA_MEMORY_USAGE, &usage) != GHOSTTY_SUCCESS) return 0;
    return sizeof(*s) + s->history.capacity * (sizeof(uint64_t) + sizeof(uint32_t)) +
        sizeof(uint32_t) + usage.primary_virtual_bytes +
        usage.alternate_virtual_bytes + usage.primary_image_bytes + usage.alternate_image_bytes;
}

typedef struct {
    TerminalSession *session;
    uint32_t first;
    uint16_t rows;
    TerminalGrid *grid;
} HistoryPage;

static bool capture_primary(void *context) {
    HistoryPage *page = context;
    return terminal_primary_capture(page->session->vt, page->first, page->rows, page->grid);
}

bool session_history_page(TerminalSession *s, uint32_t first, uint16_t rows, TerminalGrid *grid) {
    if (s->history.include_viewport) {
        HistoryPage page = {s, first, rows, grid};
        return outpost_read_primary(s->vt, &page, capture_primary);
    }
    return terminal_history_capture(s->vt, first, rows, grid);
}

bool session_snapshot(TerminalSession *s, TerminalGrid *grid) {
    return terminal_grid_capture(s->vt, grid);
}

bool session_resize(TerminalSession *s, uint64_t lease, uint16_t columns, uint16_t rows) {
    if (!lease || lease != s->active || s->pid <= 0 || s->master < 0 || !valid_size(columns, rows)) return false;
    struct winsize size = {.ws_col = columns, .ws_row = rows};
    if (ioctl(s->master, TIOCSWINSZ, &size)) return false;
    if (ghostty_terminal_resize(s->vt, columns, rows, 0, 0) == GHOSTTY_SUCCESS) {
        s->revision++;
        return true;
    }
    hangup(s);
    return false;
}

bool session_output_truncated(const TerminalSession *s) { return s->truncated; }

void session_end(TerminalSession *s) {
    // Fence writes immediately but keep servicing the master until EOF or
    // the normal post-exit drain deadline. Closing it hangs up foreground jobs.
    s->ending = true;
    session_detach(s, s->active);
    clear_paste(s);
    s->length = 0;
    if (s->pid > 0) kill(s->pid, SIGKILL);
}

void session_destroy(TerminalSession *s) {
    session_end(s);
    hangup(s);
    if (s->pid > 0) {
        while (waitpid(s->pid, NULL, 0) < 0 && errno == EINTR) {}
    }
    terminal_history_clear(&s->history);
    if (s->vt) ghostty_terminal_free(s->vt);
    free(s);
}
