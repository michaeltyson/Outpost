#include "login.h"
#include <pwd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static char *entry(const char *key, const char *value) {
    char *result;
    return asprintf(&result, "%s%s", key, value) < 0 ? NULL : result;
}

static TerminalSession *launch(const struct passwd *account, const char *cwd,
                               uint16_t columns, uint16_t rows) {
    if (!account || !account->pw_name || !account->pw_name[0] ||
        !account->pw_dir || account->pw_dir[0] != '/' ||
        !account->pw_shell || account->pw_shell[0] != '/') return NULL;
    const char *name = strrchr(account->pw_shell, '/') + 1;
    if (!*name || access(account->pw_shell, X_OK)) return NULL;

    char *args[] = {entry("-", name), "-i", NULL};
    char *env[] = {entry("HOME=", account->pw_dir), entry("SHELL=", account->pw_shell),
                   entry("USER=", account->pw_name), entry("LOGNAME=", account->pw_name),
                   "TERM=xterm-256color", "LANG=en_US.UTF-8",
                   "PATH=/usr/bin:/bin:/usr/sbin:/sbin", NULL};
    TerminalSession *session = NULL;
    if (args[0] && env[0] && env[1] && env[2] && env[3]) {
        session = session_spawn(cwd ? cwd : account->pw_dir, account->pw_shell,
                                args, env, columns, rows);
    }
    free(args[0]);
    for (int i = 0; i < 4; i++) free(env[i]);
    return session;
}

TerminalSession *terminal_login(const char *cwd, uint16_t columns, uint16_t rows) {
    uid_t uid = getuid();
    if (!uid || uid != geteuid()) return NULL;
    return launch(getpwuid(uid), cwd, columns, rows);
}
