// Supply a synthetic account so no user startup files are sourced.
#include "../login.c"
#include <assert.h>
#include <sys/wait.h>

int main(void) {
    alarm(10);
    struct passwd account = {.pw_dir = "/var/empty", .pw_shell = "/bin/sh", .pw_name = "fixture"};
    setenv("OUTPOST_PRIVATE_FIXTURE", "must-not-leak", 1);
    assert(!launch(&account, "relative", 80, 24));
    TerminalSession *s = launch(&account, "/private/tmp", 80, 24);
    assert(s);
    uint64_t lease = session_attach(s).lease;
    const char command[] =
        "test -z \"$OUTPOST_PRIVATE_FIXTURE\" && test \"$USER\" = fixture && "
        "test \"$LOGNAME\" = fixture && test \"$HOME\" = /var/empty && "
        "test \"$SHELL\" = /bin/sh && test \"$PWD\" = /private/tmp && "
        "test \"$TERM\" = xterm-256color && test -t 0 && test -t 1 && "
        "case $- in *i*) exit 42;; esac; exit 2\n";
    assert(session_input(s, lease, 1, command, strlen(command)));
    int status;
    while (!session_exited(s, &status)) {
        struct pollfd fd = session_events(s);
        assert(poll(&fd, 1, 20) >= 0);
        session_service(s, fd.revents);
    }
    assert(WIFEXITED(status) && WEXITSTATUS(status) == 42);
    session_destroy(s);
    puts("Interactive login shell, clean environment and working directory passed");
}
