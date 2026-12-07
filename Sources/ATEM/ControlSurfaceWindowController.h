#import <Cocoa/Cocoa.h>

@class ATEMController;

NS_ASSUME_NONNULL_BEGIN

@interface ControlSurfaceWindowController : NSWindowController
@property(nonatomic, copy, nullable) void (^featureActionHandler)(NSString *feature,
                                                                     NSUInteger sessionIndex);
@property(nonatomic, readonly) NSUInteger activeSessionIndex;
- (instancetype)initWithControllers:(NSArray<ATEMController *> *)controllers;
/// Keeps each session's saved address under `nexus.atem.<namespace>.<index>.address`
/// instead of ATEM CNTRL's own keys. Used by Nexus, one namespace per hardware tab.
- (instancetype)initWithControllers:(NSArray<ATEMController *> *)controllers
                  defaultsNamespace:(nullable NSString *)defaultsNamespace;
- (void)selectSessionIndex:(NSUInteger)index;
- (void)scrollMultiviewIntoView;
/// Opens a file picker for an atem-setup/1 JSON file (docs/SETUP_FILE.md), shows what
/// it will change, and applies it to the active session after confirmation.
- (void)presentApplySetupPanel;
- (instancetype)initWithWindow:(nullable NSWindow *)window NS_UNAVAILABLE;
- (instancetype)init NS_UNAVAILABLE;
@end

NS_ASSUME_NONNULL_END
