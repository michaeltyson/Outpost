#import <Foundation/Foundation.h>
#import "grid.h"

// A frozen screen is read in bounded pages. Each cell carries its display
// width tag, exact Unicode cluster, SGR flags, underline, three colours and span.
// Only narrow ASCII text or empty padding may have a span greater than one.
NSDictionary *screenPage(const TerminalGrid *grid, NSUInteger offset);

// A single bounded replacement against the last acknowledged screen.
// A nil result requires a full snapshot.
NSDictionary *screenPatch(const TerminalGrid *base, const TerminalGrid *grid);
