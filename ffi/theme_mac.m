#import <AppKit/AppKit.h>
#import <dlfcn.h>

// Returns 1 when the system desktop uses the dark appearance, 0 for light.
int hopalong_system_is_dark(void) {
    NSAppearance *appearance = NSApp.effectiveAppearance;
    if (appearance == nil) { return 1; }
    NSAppearanceName best = [appearance bestMatchFromAppearancesWithNames:@[
        NSAppearanceNameAqua, NSAppearanceNameDarkAqua
    ]];
    return [best isEqualToString:NSAppearanceNameDarkAqua] ? 1 : 0;
}

// Sets the running application's Dock icon from PNG bytes. Returns 1 on success.
int hopalong_set_app_icon(const unsigned char *data, size_t len) {
    if (data == NULL || len == 0) { return 0; }
    NSData *bytes = [NSData dataWithBytes:data length:(NSUInteger)len];
    NSImage *icon = [[NSImage alloc] initWithData:bytes];
    if (icon == nil) { return 0; }
    [NSApplication sharedApplication];
    [NSApp setApplicationIconImage:icon];
    return 1;
}

// Renames the macOS application menu (the first main-menu item AppKit otherwise labels with the
// process name) and the Hide/Quit items to the UTF-8 name in data. Returns 1 on success.
int hopalong_set_app_name(const unsigned char *data, size_t len) {
    if (data == NULL || len == 0) { return 0; }
    NSString *name = [[NSString alloc] initWithBytes:data length:(NSUInteger)len encoding:NSUTF8StringEncoding];
    if (name == nil || name.length == 0) { return 0; }
    NSMenu *bar = NSApp.mainMenu;
    if (bar == nil || bar.numberOfItems == 0) { return 0; }
    NSMenuItem *appItem = [bar itemAtIndex:0];
    appItem.title = name;
    NSMenu *appMenu = appItem.submenu;
    if (appMenu != nil) {
        appMenu.title = name;
        SEL quitSel = NSSelectorFromString(@"cmdQuit:");
        for (NSMenuItem *item in appMenu.itemArray) {
            if (item.action == @selector(hide:)) {
                item.title = [@"Hide " stringByAppendingString:name];
            } else if (item.action == quitSel) {
                item.title = [@"Quit " stringByAppendingString:name];
            }
        }
    }
    return 1;
}

// Menu tracking and live resize run AppKit's nested event loop in NSEventTrackingRunLoopMode on
// the main thread, blocking the Blood frame loop inside poll. This timer fires only in that mode
// and advances the parked Blood frame state so the animation keeps running while a menu is open.
// The Blood callback is looked up at runtime so test binaries that link this file without the
// app entry point do not need the symbol.
typedef uint64_t (*HopalongLiveFrameFn)(uint64_t);

static NSTimer *g_live_timer = nil;
static id g_live_target = nil;
static uint64_t g_live_box = 0u;
static bool g_live_active = false;
static HopalongLiveFrameFn g_live_frame_fn = NULL;

@interface HopalongLiveTimer : NSObject
- (void)fire:(NSTimer *)timer;
@end

@implementation HopalongLiveTimer
- (void)fire:(NSTimer *)timer {
    (void)timer;
    if (g_live_active && g_live_box != 0u && g_live_frame_fn != NULL) {
        (void)g_live_frame_fn(g_live_box);
    }
}
@end

int hopalong_live_watch(uint64_t box_id, int active) {
    if (active) {
        if (box_id == 0u) { return 0; }
        if (g_live_frame_fn == NULL) {
            g_live_frame_fn = (HopalongLiveFrameFn)dlsym(RTLD_DEFAULT, "hopalong_live_frame");
        }
        if (g_live_frame_fn == NULL) { return 0; }
        g_live_box = box_id;
        g_live_active = true;
        if (g_live_timer == nil) {
            g_live_target = [[HopalongLiveTimer alloc] init];
            g_live_timer = [NSTimer timerWithTimeInterval:(1.0 / 60.0)
                                                   target:g_live_target
                                                 selector:@selector(fire:)
                                                 userInfo:nil
                                                  repeats:YES];
            [[NSRunLoop mainRunLoop] addTimer:g_live_timer forMode:NSEventTrackingRunLoopMode];
        }
        g_live_timer.fireDate = [NSDate dateWithTimeIntervalSinceNow:(1.0 / 60.0)];
    } else {
        g_live_active = false;
        g_live_box = 0u;
        if (g_live_timer != nil) {
            g_live_timer.fireDate = [NSDate distantFuture];
        }
    }
    return 1;
}

// Current content size of the app's visible window in 16ths of a point, packed as
// (w << 32) | h, matching HostEvent EV_RESIZE. Returns 0 when no window is visible.
int64_t hopalong_content_size(void) {
    NSWindow *win = nil;
    for (NSWindow *candidate in NSApp.windows) {
        if (candidate.isVisible && !candidate.isMiniaturized && candidate.level == NSNormalWindowLevel &&
            candidate.contentView != nil) {
            win = candidate;
            break;
        }
    }
    if (win == nil) { return 0; }
    NSRect bounds = win.contentView.bounds;
    uint32_t w = (uint32_t)llround(NSWidth(bounds) * 16.0);
    uint32_t h = (uint32_t)llround(NSHeight(bounds) * 16.0);
    if (w == 0u || h == 0u) { return 0; }
    return ((int64_t)w << 32) | (int64_t)h;
}
