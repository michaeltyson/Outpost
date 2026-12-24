#import <Foundation/Foundation.h>
#import "session.h"

typedef TerminalSession *(*ShellLauncher)(const char *, uint16_t, uint16_t);

// Single owner loop. The registry lives for one local permission generation.
@interface TerminalRegistry : NSObject
@property(nonatomic, readonly) NSString *hostID;
- (instancetype)initWithLauncher:(ShellLauncher)launcher;
- (NSDictionary *)request:(NSDictionary *)message;
- (void)detachAll;
- (void)pump;
@end
