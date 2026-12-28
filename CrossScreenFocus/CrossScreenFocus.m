// CrossScreenFocus — ultra-lightweight, event-driven macOS focus-follows-display menu bar app.
// - Zero polling: uses a listen-only CGEventTap (never blocks cursor input).
// - Zero deprecated Carbon APIs: uses NSRunningApplication + AXUIElement only.
// - Auto-disables event tap when only 1 display is connected (0 idle wakeups).
// - Triggers ONLY when the pointer crosses to a different display (with 40ms debounce).

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreGraphics/CoreGraphics.h>
#include <stdint.h>

static CFMachPortRef gEventTap = NULL;
static CGDirectDisplayID gLastDisplay = kCGNullDirectDisplay;
static CGDirectDisplayID gPendingDisplay = kCGNullDirectDisplay;
static dispatch_source_t gDebounceTimer = nil;
static BOOL gHasExternalDisplay = NO;
static BOOL gUserEnabled = YES;
static const uint64_t kDebounceNs = 40ULL * 1000000ULL; // 40 ms edge debounce

static BOOL anyMouseButtonDown(void) {
    return CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonLeft) ||
           CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonRight) ||
           CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonCenter);
}

static CGDirectDisplayID displayAtPoint(CGPoint pt) {
    CGDirectDisplayID disp = kCGNullDirectDisplay;
    uint32_t count = 0;
    if (CGGetDisplaysWithPoint(pt, 1, &disp, &count) == kCGErrorSuccess && count > 0) {
        return disp;
    }
    return kCGNullDirectDisplay;
}

static BOOL isMultiDisplay(void) {
    uint32_t count = 0;
    if (CGGetActiveDisplayList(0, NULL, &count) != kCGErrorSuccess) {
        return NO;
    }
    return count >= 2;
}

static void updateTapState(void) {
    gHasExternalDisplay = isMultiDisplay();
    BOOL active = gUserEnabled && gHasExternalDisplay;
    if (gEventTap) {
        CGEventTapEnable(gEventTap, active ? true : false);
    }
    if (!active) {
        gLastDisplay = kCGNullDirectDisplay;
        gPendingDisplay = kCGNullDirectDisplay;
        if (gDebounceTimer) {
            dispatch_source_set_timer(gDebounceTimer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
        }
    }
}

static void focusAXWindowIfAvailable(pid_t pid, CGRect targetBounds) {
    if (!AXIsProcessTrusted()) return;
    AXUIElementRef appRef = AXUIElementCreateApplication(pid);
    if (!appRef) return;

    CFTypeRef windowsVal = NULL;
    if (AXUIElementCopyAttributeValue(appRef, kAXWindowsAttribute, &windowsVal) == kAXErrorSuccess &&
        windowsVal && CFGetTypeID(windowsVal) == CFArrayGetTypeID()) {
        CFArrayRef windows = (CFArrayRef)windowsVal;
        CFIndex count = CFArrayGetCount(windows);
        AXUIElementRef best = NULL;
        for (CFIndex i = 0; i < count; ++i) {
            AXUIElementRef win = (AXUIElementRef)CFArrayGetValueAtIndex(windows, i);
            CFTypeRef posVal = NULL, sizeVal = NULL;
            CGPoint pos = CGPointZero;
            CGSize sz = CGSizeZero;
            BOOL okPos = (AXUIElementCopyAttributeValue(win, kAXPositionAttribute, &posVal) == kAXErrorSuccess &&
                          posVal && AXValueGetValue((AXValueRef)posVal, kAXValueCGPointType, &pos));
            BOOL okSize = (AXUIElementCopyAttributeValue(win, kAXSizeAttribute, &sizeVal) == kAXErrorSuccess &&
                           sizeVal && AXValueGetValue((AXValueRef)sizeVal, kAXValueCGSizeType, &sz));
            if (posVal) CFRelease(posVal);
            if (sizeVal) CFRelease(sizeVal);
            if (okPos && okSize &&
                fabs(pos.x - targetBounds.origin.x) < 4.0 &&
                fabs(pos.y - targetBounds.origin.y) < 4.0 &&
                fabs(sz.width - targetBounds.size.width) < 4.0 &&
                fabs(sz.height - targetBounds.size.height) < 4.0) {
                best = win;
                break;
            }
        }
        if (best) {
            AXUIElementSetAttributeValue(best, kAXMainAttribute, kCFBooleanTrue);
            AXUIElementSetAttributeValue(appRef, kAXFocusedWindowAttribute, best);
        }
    }
    if (windowsVal) CFRelease(windowsVal);
    CFRelease(appRef);
}

static void focusTopWindowOnDisplay(CGDirectDisplayID disp, CGPoint cursorPt) {
    if (disp == kCGNullDirectDisplay || anyMouseButtonDown()) return;
    if (displayAtPoint(cursorPt) != disp) return;

    NSRunningApplication *frontApp = [[NSWorkspace sharedWorkspace] frontmostApplication];
    pid_t frontPid = frontApp ? frontApp.processIdentifier : -1;

    CFArrayRef infoList = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID);
    if (!infoList) return;

    pid_t targetPid = -1;
    CGRect targetBounds = CGRectZero;
    BOOL found = NO;

    CFIndex n = CFArrayGetCount(infoList);
    for (CFIndex i = 0; i < n; ++i) {
        NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(infoList, i);
        NSNumber *layerNum = info[(__bridge NSString *)kCGWindowLayer];
        if (!layerNum || layerNum.intValue != 0) continue;

        NSNumber *alphaNum = info[(__bridge NSString *)kCGWindowAlpha];
        if (alphaNum && alphaNum.doubleValue < 0.05) continue;

        NSDictionary *boundsDict = info[(__bridge NSString *)kCGWindowBounds];
        CGRect bounds = CGRectZero;
        if (!boundsDict || !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)boundsDict, &bounds)) {
            continue;
        }
        if (bounds.size.width < 80.0 || bounds.size.height < 60.0) continue;

        CGPoint center = CGPointMake(CGRectGetMidX(bounds), CGRectGetMidY(bounds));
        if (displayAtPoint(center) != disp) continue;

        NSNumber *pidNum = info[(__bridge NSString *)kCGWindowOwnerPID];
        if (!pidNum) continue;
        pid_t pid = (pid_t)pidNum.intValue;

        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        if (!app || app.activationPolicy != NSApplicationActivationPolicyRegular) continue;

        targetPid = pid;
        targetBounds = bounds;
        found = YES;
        break;
    }
    CFRelease(infoList);

    if (!found || targetPid <= 0) return;

    if (targetPid != frontPid) {
        NSRunningApplication *targetApp = [NSRunningApplication runningApplicationWithProcessIdentifier:targetPid];
        if (targetApp) {
            [targetApp activateWithOptions:0];
        }
    }
    focusAXWindowIfAvailable(targetPid, targetBounds);
}

static void scheduleFocusForDisplay(CGDirectDisplayID disp) {
    gPendingDisplay = disp;
    if (!gDebounceTimer) return;
    dispatch_source_set_timer(gDebounceTimer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)kDebounceNs),
                              DISPATCH_TIME_FOREVER,
                              5ULL * 1000000ULL);
}

static CGEventRef mouseCallback(CGEventTapProxy proxy,
                                CGEventType type,
                                CGEventRef event,
                                void *refcon) {
    (void)proxy;
    (void)refcon;

    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (gEventTap && gUserEnabled && gHasExternalDisplay) {
            CGEventTapEnable(gEventTap, true);
        }
        return event;
    }
    if (type != kCGEventMouseMoved || !gUserEnabled || !gHasExternalDisplay) {
        return event;
    }
    if (anyMouseButtonDown()) {
        return event;
    }

    CGPoint pt = CGEventGetLocation(event);
    CGDirectDisplayID cur = displayAtPoint(pt);
    if (cur == kCGNullDirectDisplay) return event;
    if (gLastDisplay == kCGNullDirectDisplay) {
        gLastDisplay = cur;
        return event;
    }
    if (cur != gLastDisplay) {
        gLastDisplay = cur;
        scheduleFocusForDisplay(cur);
    }
    return event;
}

@interface AppDelegate : NSObject <NSApplicationDelegate, NSMenuDelegate>
@property (strong) NSStatusItem *statusItem;
@property (strong) NSMenuItem *statusMenuItem;
@property (strong) NSMenuItem *toggleMenuItem;
@property (strong) NSMenuItem *axMenuItem;
@end

static AppDelegate *gAppDelegate = nil;

static void displayReconfigCallback(CGDirectDisplayID display,
                                    CGDisplayChangeSummaryFlags flags,
                                    void *userInfo) {
    (void)display;
    (void)userInfo;
    if (flags & (kCGDisplayAddFlag | kCGDisplayRemoveFlag | kCGDisplayEnabledFlag | kCGDisplayDisabledFlag)) {
        dispatch_async(dispatch_get_main_queue(), ^{
            updateTapState();
        });
    }
}

@implementation AppDelegate

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    gAppDelegate = self;

    gUserEnabled = [[NSUserDefaults standardUserDefaults] objectForKey:@"enabled"]
                       ? [[NSUserDefaults standardUserDefaults] boolForKey:@"enabled"]
                       : YES;

    [self setupStatusItem];
    [self setupEventTap];
    [self refreshMenu];
}

- (void)setupStatusItem {
    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSSquareStatusItemLength];
    NSImage *img = [NSImage imageWithSystemSymbolName:@"rectangle.on.rectangle" accessibilityDescription:@"CrossScreenFocus"];
    [img setTemplate:YES];
    self.statusItem.button.image = img;

    NSMenu *menu = [[NSMenu alloc] init];
    menu.delegate = self;

    self.statusMenuItem = [[NSMenuItem alloc] initWithTitle:@"状态：检测中…" action:nil keyEquivalent:@""];
    self.statusMenuItem.enabled = NO;
    [menu addItem:self.statusMenuItem];

    [menu addItem:[NSMenuItem separatorItem]];

    self.toggleMenuItem = [[NSMenuItem alloc] initWithTitle:@"暂停" action:@selector(toggleEnabled:) keyEquivalent:@""];
    self.toggleMenuItem.target = self;
    [menu addItem:self.toggleMenuItem];

    self.axMenuItem = [[NSMenuItem alloc] initWithTitle:@"打开辅助功能设置…" action:@selector(openAccessibilitySettings:) keyEquivalent:@""];
    self.axMenuItem.target = self;
    [menu addItem:self.axMenuItem];

    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:@"退出 CrossScreenFocus" action:@selector(quitApp:) keyEquivalent:@"q"];
    quitItem.target = self;
    [menu addItem:quitItem];

    self.statusItem.menu = menu;
}

- (void)setupEventTap {
    gDebounceTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(gDebounceTimer, ^{
        CGDirectDisplayID target = gPendingDisplay;
        if (target == kCGNullDirectDisplay || !gUserEnabled || !gHasExternalDisplay) return;
        CGEventRef tmpEv = CGEventCreate(NULL);
        CGPoint pt = tmpEv ? CGEventGetLocation(tmpEv) : CGPointZero;
        if (tmpEv) CFRelease(tmpEv);
        focusTopWindowOnDisplay(target, pt);
    });
    dispatch_resume(gDebounceTimer);

    CGEventMask mask = CGEventMaskBit(kCGEventMouseMoved);
    gEventTap = CGEventTapCreate(kCGHIDEventTap,
                                 kCGHeadInsertEventTap,
                                 kCGEventTapOptionListenOnly,
                                 mask,
                                 mouseCallback,
                                 NULL);
    if (!gEventTap) {
        NSLog(@"CrossScreenFocus: failed to create CGEventTap (grant Accessibility and restart).");
        return;
    }

    CFRunLoopSourceRef src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, gEventTap, 0);
    CFRunLoopAddSource(CFRunLoopGetMain(), src, kCFRunLoopCommonModes);
    CFRelease(src);

    CGDisplayRegisterReconfigurationCallback(displayReconfigCallback, NULL);
    updateTapState();
}

- (void)refreshMenu {
    BOOL trusted = AXIsProcessTrusted();
    BOOL multi = isMultiDisplay();

    if (!trusted) {
        self.statusMenuItem.title = @"状态：需要辅助功能授权";
        self.axMenuItem.hidden = NO;
    } else if (!gUserEnabled) {
        self.statusMenuItem.title = @"状态：已暂停";
        self.axMenuItem.hidden = YES;
    } else if (!multi) {
        self.statusMenuItem.title = @"状态：单屏休眠（0 占用）";
        self.axMenuItem.hidden = YES;
    } else {
        self.statusMenuItem.title = @"状态：运行中（仅跨屏触发）";
        self.axMenuItem.hidden = YES;
    }

    self.toggleMenuItem.title = gUserEnabled ? @"暂停跨屏聚焦" : @"启用跨屏聚焦";
    if (self.statusItem.button) {
        self.statusItem.button.appearsDisabled = (!trusted || !gUserEnabled || !multi);
    }
}

- (void)menuWillOpen:(NSMenu *)menu {
    (void)menu;
    updateTapState();
    [self refreshMenu];
}

- (void)toggleEnabled:(id)sender {
    (void)sender;
    gUserEnabled = !gUserEnabled;
    [[NSUserDefaults standardUserDefaults] setBool:gUserEnabled forKey:@"enabled"];
    updateTapState();
    [self refreshMenu];
}

- (void)openAccessibilitySettings:(id)sender {
    (void)sender;
    NSURL *url = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"];
    [[NSWorkspace sharedWorkspace] openURL:url];
}

- (void)quitApp:(id)sender {
    (void)sender;
    [NSApp terminate:nil];
}

@end

int main(int argc, const char *argv[]) {
    (void)argc;
    (void)argv;
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        app.activationPolicy = NSApplicationActivationPolicyAccessory;
        AppDelegate *delegate = [[AppDelegate alloc] init];
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
