#import <AppKit/AppKit.h>

// Returns 1 when the system desktop uses the dark appearance, 0 for light.
int hopalong_system_is_dark(void) {
    NSAppearance *appearance = NSApp.effectiveAppearance;
    if (appearance == nil) { return 1; }
    NSAppearanceName best = [appearance bestMatchFromAppearancesWithNames:@[
        NSAppearanceNameAqua, NSAppearanceNameDarkAqua
    ]];
    return [best isEqualToString:NSAppearanceNameDarkAqua] ? 1 : 0;
}
