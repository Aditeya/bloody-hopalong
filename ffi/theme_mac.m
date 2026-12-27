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
