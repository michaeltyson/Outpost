#include "../login.h"

// Test-only launcher linked in place of login.c. No account startup files.
TerminalSession *terminal_login(const char *cwd, uint16_t columns, uint16_t rows) {
    char *args[] = {"sh", "-c", "stty -echo; printf ready; IFS= read -r line; saved=$line; "
        "sleep 0.2; printf '\\033[2J\\033[H%s:%s' \"$saved\" \"$$\"; IFS= read -r line; "
        "test \"$line\" = 0123456789012345678901234567890123456789finish && exit 42; exit 2", NULL};
    char *env[] = {"PATH=/bin:/usr/bin", "TERM=xterm-256color", NULL};
    return session_spawn(cwd, "/bin/sh", args, env, columns, rows);
}
