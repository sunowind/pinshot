#import <AppKit/AppKit.h>
#include <math.h>
#include <stddef.h>
#include <stdint.h>

// macOS bridge for Pinshot: panel dragging needs the pointer in screen space, and the Blood
// v0.0.26 UI shell does not surface NSEventTypeMagnify. Both use small AppKit hooks instead of
// maintaining a Blood fork.
extern void *blood_mac_nswindow(uint64_t host);
extern uint64_t blood_ui_post_event(uint64_t host, uint64_t kind, uint64_t mods, int64_t a, int64_t b);

#define PINSHOT_PINCH_HOST_CAP 16u
#define PINSHOT_EV_SCROLL 6u
#define PINSHOT_WHEEL_PRECISE 0x00400000u

static uint64_t g_pinch_hosts[PINSHOT_PINCH_HOST_CAP];
static size_t g_pinch_host_count = 0u;
static id g_pinch_monitor = nil;

void pinshot_pointer(float *x, float *y) {
    @autoreleasepool {
        NSPoint p = [NSEvent mouseLocation];
        if (x) *x = (float)p.x;
        if (y) *y = (float)p.y;
    }
}

void pinshot_pinch_sync(const uint64_t *hosts, size_t count) {
    if (count > PINSHOT_PINCH_HOST_CAP) count = PINSHOT_PINCH_HOST_CAP;
    g_pinch_host_count = count;
    for (size_t i = 0u; i < count; i++) {
        g_pinch_hosts[i] = hosts[i];
    }
}

void pinshot_pinch_install(void) {
    if (g_pinch_monitor) return;
    g_pinch_monitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskMagnify
        handler:^NSEvent *(NSEvent *event) {
        if (!event || event.type != NSEventTypeMagnify) return event;
        uint64_t host = 0u;
        for (size_t i = 0u; i < g_pinch_host_count; i++) {
            NSWindow *window = (__bridge NSWindow *)blood_mac_nswindow(g_pinch_hosts[i]);
            if (window && window.windowNumber == event.windowNumber) {
                host = g_pinch_hosts[i];
                break;
            }
        }
        if (host == 0u) return event;
        double m = (double)event.magnification;
        if (isfinite(m) && m != 0.0) {
            // Pinch-out (positive magnification) becomes a negative viewport scroll delta, so the
            // existing wheel zoom path enlarges the panel. Magnitude is carried in points.
            int64_t b = (int64_t)llround(m * 6400.0);
            if (b != 0) {
                (void)blood_ui_post_event(host, PINSHOT_EV_SCROLL, PINSHOT_WHEEL_PRECISE, 0, b);
            }
        }
        return nil;
    }];
}

// Restoring old pins must not make them key ahead of a newly pinned selection.
void pinshot_panel_visible(uint64_t host, int32_t visible) {
    @autoreleasepool {
        NSWindow *window = (__bridge NSWindow *)blood_mac_nswindow(host);
        if (visible) [window orderFrontRegardless];
        else [window orderOut:nil];
    }
}

// A pin can be only 24 points wide. AppKit places the menu outside the
// panel bounds and handles dismissal without resizing the image.
@interface PinshotMenuTarget : NSObject
@property(nonatomic) int32_t choice;
@end

@implementation PinshotMenuTarget
- (void)choose:(NSMenuItem *)sender {
    self.choice = (int32_t)sender.tag;
}
@end

int32_t pinshot_context_menu(void) {
    @autoreleasepool {
        PinshotMenuTarget *target = [PinshotMenuTarget new];
        NSMenu *menu = [[NSMenu alloc] initWithTitle:@""];
        NSArray<NSString *> *titles = @[@"复制", @"另存为…", @"恢复初始显示尺寸", @"关闭"];
        NSArray<NSString *> *symbols = @[@"doc.on.doc", @"square.and.arrow.down", @"arrow.counterclockwise", @"xmark.circle"];
        NSArray<NSString *> *equivalents = @[@"c", @"s", @"0", @""];
        for (NSUInteger i = 0; i < titles.count; ++i) {
            if (i == 3) [menu addItem:[NSMenuItem separatorItem]];
            NSMenuItem *item = [menu addItemWithTitle:titles[i] action:@selector(choose:)
                                       keyEquivalent:equivalents[i]];
            NSImage *icon = [NSImage imageWithSystemSymbolName:symbols[i]
                                     accessibilityDescription:titles[i]];
            if (icon) {
                icon.template = YES;
                item.image = icon;
            }
            item.target = target;
            item.tag = (NSInteger)i + 1;
        }
        [menu popUpMenuPositioningItem:nil atLocation:NSEvent.mouseLocation inView:nil];
        return target.choice;
    }
}
