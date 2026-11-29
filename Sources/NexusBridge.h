#import <Cocoa/Cocoa.h>
NS_ASSUME_NONNULL_BEGIN
@interface NexusBridge : NSObject
@property(nonatomic, copy, nullable) void (^featureHandler)(NSString *, NSUInteger);
- (instancetype)initWithDemo:(BOOL)demo identifier:(NSString *)identifier;
- (NSView *)surface:(NSString *)feature session:(NSUInteger)session window:(NSWindow *)window;
- (NSString *)status:(NSUInteger)session;
- (void)shutdown;
// Topology surface (thin slice): aux routing and readback on one session's controller.
- (BOOL)isOnline:(NSUInteger)session;
- (NSString *)switcherAddress:(NSUInteger)session;
- (NSInteger)auxCount:(NSUInteger)session;
/// The aux's current SDK source ID from the latest published state, or -1 if unknown.
- (int64_t)auxSource:(NSUInteger)aux session:(NSUInteger)session;
/// Sends setAuxOutput. `aux` is 0-based.
- (void)setAux:(NSUInteger)aux source:(int64_t)source session:(NSUInteger)session;
@end
NS_ASSUME_NONNULL_END
