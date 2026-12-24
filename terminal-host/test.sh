#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
root="${OUTPOST_VT_BUILD_DIR:-$PWD/.build}"
vt="$root/ghostty/zig-out"
clang -Wall -Wextra -Werror -I"$vt/include" grid.c tests/detached.c "$vt/lib/libghostty-vt.a" -o "$root/detached"
"$root/detached"
swiftc -module-cache-path "$root/swift-cache" \
    ../Outpost/Outpost/Services/Terminal/TerminalReadingSnapshot.swift \
    tests/ReadingSnapshot.swift -o "$root/reading"
"$root/reading"
swiftc -module-cache-path "$root/swift-cache" \
    ../Outpost/Outpost/Views/Terminal/TerminalPanelLayout.swift \
    tests/PanelLayout.swift -o "$root/panel"
"$root/panel"
clang -Wall -Wextra -Werror -I"$vt/include" grid.c tests/editor.c "$vt/lib/libghostty-vt.a" -o "$root/editor"
"$root/editor"
clang -Wall -Wextra -Werror -I"$vt/include" grid.c session.c tests/session.c "$vt/lib/libghostty-vt.a" -o "$root/session"
"$root/session"
clang -Wall -Wextra -Werror -I"$vt/include" grid.c session.c tests/login.c "$vt/lib/libghostty-vt.a" -o "$root/login"
"$root/login"
clang -Wall -Wextra -Werror -fobjc-arc -framework Foundation -I"$vt/include" \
    grid.c session.c registry.m screen.m tests/registry.m "$vt/lib/libghostty-vt.a" -o "$root/registry"
"$root/registry"
clang -Wall -Wextra -Werror -fobjc-arc -framework Foundation -I"$vt/include" \
    grid.c session.c tests/fixture-login.c registry.m screen.m service.m "$vt/lib/libghostty-vt.a" -o "$root/fixture-host"
node tests/service.mjs "$root/fixture-host"
swiftc -module-cache-path "$root/swift-cache" \
    ../Outpost/Outpost/Models/JSONValue.swift \
    ../Outpost/Outpost/Services/Terminal/ManagedTerminalChannel.swift \
    tests/Channel.swift -o "$root/channel"
"$root/channel"
swiftc -module-cache-path "$root/swift-cache" \
    ../Outpost/Outpost/Views/Terminal/TerminalPanelLayout.swift \
    ../Outpost/Outpost/Services/Terminal/TerminalWorkspaces.swift \
    tests/WorkspaceFixture.swift tests/Workspaces.swift -o "$root/workspaces"
"$root/workspaces"
swiftc -module-cache-path "$root/swift-cache" \
    ../Outpost/Outpost/Models/JSONValue.swift \
    ../Outpost/Outpost/Views/Terminal/TerminalPanelLayout.swift \
    ../Outpost/Outpost/Services/Terminal/{ManagedTerminalChannel,TerminalWorkspaces,TerminalSessions}.swift \
    tests/WorkspaceFixture.swift tests/Sessions.swift -o "$root/sessions"
"$root/sessions"
swiftc -module-cache-path "$root/swift-cache" \
    ../Outpost/Outpost/Models/JSONValue.swift \
    ../Outpost/Outpost/Services/Terminal/TerminalDisplayGrid.swift \
    tests/DisplayGrid.swift -o "$root/display"
"$root/display"
swiftc -module-cache-path "$root/swift-cache" \
    ../Outpost/Outpost/Models/JSONValue.swift \
    ../Outpost/Outpost/Views/Terminal/TerminalPanelLayout.swift \
    ../Outpost/Outpost/Services/Terminal/{ManagedTerminalChannel,TerminalWorkspaces,TerminalSessions,TerminalDisplayGrid,TerminalAttachment,TerminalViewer}.swift \
    tests/Attachment.swift -o "$root/attachment"
"$root/attachment"
swiftc -module-cache-path "$root/swift-cache" \
    ../Outpost/Outpost/Services/Terminal/TerminalCodeBlocks.swift \
    tests/CodeBlocks.swift -o "$root/code-blocks"
"$root/code-blocks"
