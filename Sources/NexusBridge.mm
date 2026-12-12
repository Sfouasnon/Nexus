#import "NexusBridge.h"
#import "ATEM/ATEMController.h"
#import "ATEM/ControlSurfaceWindowController.h"
#import "ATEM/AudioWindowController.h"
#import "ATEM/ColorWindowController.h"
#import "ATEM/LabelsWindowController.h"
#import "ATEM/MediaWindowController.h"
#import "ATEM/HyperDeckWindowController.h"
@interface NexusBridge ()
@property(nonatomic) NSUInteger hyperdeckSession;
@property NSArray<ATEMController *> *controllers;
@property NSMutableDictionary<NSString *, NSWindowController *> *panels;
@property NSMutableDictionary<NSString *, NSView *> *views;
@end
@implementation NexusBridge
- (instancetype)initWithDemo:(BOOL)demo identifier:(NSString *)identifier {
    if ((self = [super init])) {
        _controllers = @[[ATEMController new], [ATEMController new]];
        _panels = [NSMutableDictionary new]; _views = [NSMutableDictionary new];
        ControlSurfaceWindowController *console = [[ControlSurfaceWindowController alloc]
            initWithControllers:_controllers defaultsNamespace:identifier];
        __weak NexusBridge *weakSelf = self;
        console.featureActionHandler = ^(NSString *feature, NSUInteger session) {
            if ([feature isEqualToString:@"hyperdeck"]) {
                weakSelf.hyperdeckSession = session;
                [(HyperDeckWindowController *)weakSelf.panels[@"hyperdeck"] selectSessionIndex:session];
            }
            if (weakSelf.featureHandler) weakSelf.featureHandler(feature, session);
        };
        _panels[@"switcher"] = console;
        _views[@"switcher"] = console.window.contentView;
        if (demo) for (ATEMController *controller in _controllers) [controller enterDemoMode];
    }
    return self;
}
- (NSView *)surface:(NSString *)feature session:(NSUInteger)session window:(NSWindow *)window {
    NSParameterAssert(session < 2);
    NSWindowController *panel = self.panels[feature];
    if (!panel) {
        Class type = @{@"audio": AudioWindowController.class, @"color": ColorWindowController.class,
                       @"labels": LabelsWindowController.class, @"media": MediaWindowController.class,
                       @"hyperdeck": HyperDeckWindowController.class}[feature];
        NSParameterAssert(type != Nil);
        panel = [[type alloc] initWithControllers:self.controllers initialSessionIndex:[feature isEqualToString:@"hyperdeck"] ? self.hyperdeckSession : session];
        self.panels[feature] = panel;
        self.views[feature] = panel.window.contentView;
    }
    if (![feature isEqualToString:@"hyperdeck"]) [(id)panel selectSessionIndex:session];
    // All AppKit field editing and dialogs must address the actual host window.
    panel.window = window;
    NSSegmentedControl *selector = [panel valueForKey:@"sessionSelector"];
    // Each Nexus hardware tab owns one ATEM. Keep the legacy two-session
    // selector visible for layout compatibility, but prevent it from reaching
    // the unused compatibility controller.
    selector.enabled = NO;
    selector.toolTip = @"Choose the hardware tab above to change ATEM";
    return self.views[feature];
}
- (NSString *)status:(NSUInteger)session {
    ATEMState *state = self.controllers[session].latestState;
    return state.isDemo ? @"Demo" : state.isConnected ? @"Connected" : state.isConnecting ? @"Connecting" : @"Offline";
}
- (BOOL)isOnline:(NSUInteger)session {
    ATEMState *state = self.controllers[session].latestState;
    return state.isDemo || state.isConnected;
}
- (NSString *)videoModeName:(NSUInteger)session {
    ATEMState *state = self.controllers[session].latestState;
    if (!(state.isDemo || state.isConnected)) return @"";
    for (ATEMVideoModeOption *option in state.supportedVideoModes)
        if (option.rawMode == state.videoMode) return option.displayName;
    return @"";
}
- (NSArray<NSString *> *)supportedVideoModeNames:(NSUInteger)session {
    ATEMState *state = self.controllers[session].latestState;
    if (!(state.isDemo || state.isConnected)) return @[];
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (ATEMVideoModeOption *option in state.supportedVideoModes) [names addObject:option.displayName];
    return names;
}
- (NSString *)switcherAddress:(NSUInteger)session { return self.controllers[session].currentAddress ?: @""; }
- (NSInteger)auxCount:(NSUInteger)session { return (NSInteger)self.controllers[session].latestState.auxOutputs.count; }
- (int64_t)auxSource:(NSUInteger)aux session:(NSUInteger)session {
    for (ATEMAuxState *state in self.controllers[session].latestState.auxOutputs)
        if (state.index == aux) return state.sourceID;
    return -1;
}
- (void)setAux:(NSUInteger)aux source:(int64_t)source session:(NSUInteger)session {
    [self.controllers[session] setAuxOutput:aux source:source];
}
- (NSDictionary<NSNumber *, NSString *> *)endpointNames:(NSUInteger)session {
    ATEMState *state = self.controllers[session].latestState;
    if (!(state.isDemo || state.isConnected)) return @{};
    NSMutableDictionary<NSNumber *, NSString *> *names = [NSMutableDictionary dictionary];
    for (ATEMLabelTargetState *target in state.labelTargets)
        if (target.longName.length) names[@(target.inputID)] = target.longName;
    return names;
}
- (NSArray<NSDictionary<NSString *, id> *> *)multiviewStates:(NSUInteger)session {
    ATEMState *state = self.controllers[session].latestState;
    if (!(state.isDemo || state.isConnected)) return @[];
    NSMutableArray *out = [NSMutableArray array];
    for (ATEMMultiviewState *mv in state.multiviews) {
        NSMutableDictionary<NSNumber *, NSNumber *> *windows = [NSMutableDictionary dictionary];
        for (ATEMMultiviewWindowState *w in mv.windows) windows[@(w.index)] = @(w.sourceID);
        [out addObject:@{@"index": @(mv.index), @"layout": @(mv.layout), @"windows": windows}];
    }
    return out;
}
- (void)presentApplySetupPanel:(NSUInteger)session {
    ControlSurfaceWindowController *console = (ControlSurfaceWindowController *)self.panels[@"switcher"];
    [console selectSessionIndex:session];
    [console presentApplySetupPanel];
}
- (void)applySetupJSON:(NSData *)json session:(NSUInteger)session
            completion:(void (^)(BOOL, NSString *, NSString *))completion {
    NSArray<NSString *> *problems = nil;
    ATEMSetup *setup = [ATEMSetup setupWithJSONData:json problems:&problems];
    if (!setup) {
        completion(NO, @"The setup file has problems; nothing was sent.", [problems componentsJoinedByString:@"\n"]);
        return;
    }
    [self.controllers[session] applySetup:setup completion:^(ATEMSetupReport *report) {
        completion(report.succeeded, report.summary, report.detailText);
    }];
}
// shutdown (not disconnect): stops reconnect timers, releases the address claim and joins
// the control queue, so a removed tab can't keep an ATEM connection slot.
- (void)shutdown { [(ColorWindowController *)self.panels[@"color"] shutdown]; for (ATEMController *controller in self.controllers) [controller shutdown]; }
@end
