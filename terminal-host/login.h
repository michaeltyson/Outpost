#pragma once
#include "session.h"

// For the local host after grant validation. NULL cwd explicitly requests home.
// The remote caller never chooses an executable, startup command or environment.
TerminalSession *terminal_login(const char *cwd, uint16_t columns, uint16_t rows);
