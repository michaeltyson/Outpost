#pragma once
#include "grid.h"
#include <poll.h>
#include <sys/types.h>

// One single-threaded host loop owns all sessions. A viewer owns no PTY fds.
typedef struct TerminalSession TerminalSession;

// The host supplies a trusted executable, argv and sanitized environment.
TerminalSession *session_spawn(const char *cwd, const char *executable,
                               char *const argv[], char *const env[],
                               uint16_t columns, uint16_t rows);
struct pollfd session_events(const TerminalSession *session);
void session_service(TerminalSession *session, short events);
bool session_output_truncated(const TerminalSession *session);
// Call each host tick, including idle timeouts, before dispatching viewer input.
bool session_exited(TerminalSession *session, int *status);
uint64_t session_revision(const TerminalSession *session);
const TerminalHistory *session_history(TerminalSession *session);
// Call only after freezing the final visible grid and draining the PTY.
const TerminalHistory *session_archive_history(TerminalSession *session);
size_t session_archive_size(TerminalSession *session);
bool session_history_page(TerminalSession *session, uint32_t first, uint16_t rows, TerminalGrid *grid);
bool session_snapshot(TerminalSession *session, TerminalGrid *grid);
// Check the authenticated route owner before calling these APIs. Lease IDs
// are local to this session and fence delayed events from replaced viewers.
typedef enum { INPUT_IDLE, INPUT_PENDING, INPUT_WRITTEN, INPUT_CANCELLED, INPUT_PARTIAL } InputState;
typedef struct {
    uint64_t sequence;
    InputState state;
} InputReceipt;

typedef struct {
    uint64_t lease;
    InputReceipt prior;
    bool reply_overflow;
} SessionAttachment;

// Deliver the prior outcome before enabling input. On overflow, wait for
// reserved replies to drain and explicitly reattach to resume input.
SessionAttachment session_attach(TerminalSession *session);
void session_detach(TerminalSession *session, uint64_t lease);
bool session_resize(TerminalSession *session, uint64_t lease, uint16_t columns, uint16_t rows);
bool session_mouse(TerminalSession *session, uint64_t lease, uint64_t sequence,
                   GhosttyMouseButton button, uint16_t x, uint16_t y, uint16_t columns, uint16_t rows);
bool session_accepts_scroll_keys(TerminalSession *session);
bool session_scroll_key(TerminalSession *s, uint64_t lease, uint64_t sequence, bool up);
bool session_key(TerminalSession *session, uint64_t lease, uint64_t sequence, GhosttyKey key);
bool session_input(TerminalSession *session, uint64_t lease, uint64_t sequence,
                   const void *data, size_t size);
// The registry supplies fully validated UTF-8 only after an explicit commit.
bool session_paste(TerminalSession *session, uint64_t lease, uint64_t sequence,
                   const void *data, size_t size);
void session_cancel_paste(TerminalSession *session, uint64_t lease);
InputReceipt session_receipt(const TerminalSession *session);
bool session_reply_overflow(const TerminalSession *session);
void session_end(TerminalSession *session);
void session_destroy(TerminalSession *session);
