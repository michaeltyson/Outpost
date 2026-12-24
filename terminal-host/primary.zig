
// Ghostty 1.4's public C grid functions only address the active screen.
// Scope the lookup to a synchronous read on the single host event loop.
// ScreenSet.switchTo only selects a page list. It never runs a VT mode
// transition, resets a cursor, or touches pending parser state.
export fn outpost_read_primary(
    terminal: Terminal,
    context: *anyopaque,
    read_grid: *const fn (*anyopaque) callconv(.c) bool,
) bool {
    const screens = &(terminal orelse return false).terminal.screens;
    const previous = screens.active_key;
    screens.switchTo(.primary);
    defer screens.switchTo(previous);
    return read_grid(context);
}
