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
/// The switcher's current video standard as the Video Standard menu names it ("2160p23.98"),
/// or "" while unknown.
- (NSString *)videoModeName:(NSUInteger)session;
/// Every standard the connected switcher accepts, named the same way. Empty while offline.
- (NSArray<NSString *> *)supportedVideoModeNames:(NSUInteger)session;
/// Opens ATEM CNTRL's "Apply setup file" flow (atem-setup/1, see ATEM CNTRL docs/SETUP_FILE.md)
/// on this tab's switcher.
- (void)presentApplySetupPanel:(NSUInteger)session;
/// Applies an atem-setup/1 file without UI. Calls back on the main queue with whether every
/// item was confirmed, a one-line summary, and the per-item report.
- (void)applySetupJSON:(NSData *)json session:(NSUInteger)session
            completion:(void (^)(BOOL succeeded, NSString *summary, NSString *detail))completion;
@end
NS_ASSUME_NONNULL_END
