#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ServiceManagement/ServiceManagement.h>

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <unistd.h>

// Native macOS shell for Pinshot: status bar item, on-demand settings window,
// non-activating toast panel and screen recording permission helpers.
//
// Nothing is created at load time. The status item appears only after an explicit
// pinshot_ui_tray_sync() call, the settings window is created on first open and released
// on close, and toasts exist for 1.8 seconds. All entry points run on the main UI thread.

#define PINSHOT_UI_SPEC_VALID 0x10000
#define PINSHOT_UI_MOD_CMD 0x100
#define PINSHOT_UI_MOD_SHIFT 0x200
#define PINSHOT_UI_MOD_OPT 0x400
#define PINSHOT_UI_MOD_CTRL 0x800

#define PINSHOT_UI_DEFAULT_CAPTURE_SPEC \
    (PINSHOT_UI_SPEC_VALID | PINSHOT_UI_MOD_CMD | PINSHOT_UI_MOD_SHIFT | 7)
#define PINSHOT_UI_DEFAULT_CLIPBOARD_SPEC \
    (PINSHOT_UI_SPEC_VALID | PINSHOT_UI_MOD_CMD | PINSHOT_UI_MOD_SHIFT | 9)

#define PINSHOT_UI_EVENT_NONE 0
#define PINSHOT_UI_EVENT_CAPTURE 1
#define PINSHOT_UI_EVENT_CLIPBOARD 2
#define PINSHOT_UI_EVENT_OPEN_SETTINGS 3
#define PINSHOT_UI_EVENT_QUIT 4
#define PINSHOT_UI_EVENT_APPLY_HOTKEYS 5
#define PINSHOT_UI_EVENT_SWITCH_COMMAND 6
#define PINSHOT_UI_EVENT_SWITCH_STANDALONE 7
#define PINSHOT_UI_EVENT_CAPTURE_FULLSCREEN 8
#define PINSHOT_UI_EVENT_CAPTURE_DELAY_3 9
#define PINSHOT_UI_EVENT_CAPTURE_DELAY_5 10
#define PINSHOT_UI_EVENT_TOGGLE_WINDOW_SNAP 11
#define PINSHOT_UI_EVENT_TOGGLE_EDGE_SNAP 12
#define PINSHOT_UI_EVENT_TOGGLE_SHOW_SIZE 13
#define PINSHOT_UI_EVENT_PREFS_CHANGED 14
#define PINSHOT_UI_EVENT_RELAUNCH 15
#define PINSHOT_UI_EVENT_OPEN_ABOUT 16

#define PINSHOT_UI_TOAST_NO_CLIPBOARD_IMAGE 1
#define PINSHOT_UI_TOAST_COPIED 2
#define PINSHOT_UI_TOAST_SAVED 3
#define PINSHOT_UI_TOAST_HOTKEYS_UPDATED 4
#define PINSHOT_UI_TOAST_RUNNING_IN_MENUBAR 5
#define PINSHOT_UI_TOAST_HOTKEY_CONFLICT 6
#define PINSHOT_UI_TOAST_CAPTURE_FAILED 7
#define PINSHOT_UI_TOAST_CLIPBOARD_ERROR 8
#define PINSHOT_UI_TOAST_COPY_FAILED 9
#define PINSHOT_UI_TOAST_SAVE_FAILED 10
#define PINSHOT_UI_TOAST_DELAY_3 11
#define PINSHOT_UI_TOAST_DELAY_5 12
#define PINSHOT_UI_TOAST_PREFS_SAVED 13
#define PINSHOT_UI_TOAST_COLOR_COPIED 14
#define PINSHOT_UI_TOAST_VERSION_COPIED 15

#define PINSHOT_UI_PREFS_VALID 0x40000000
#define PINSHOT_UI_PREF_WINDOW_SNAP 1
#define PINSHOT_UI_PREF_EDGE_SNAP 2
#define PINSHOT_UI_PREF_SHOW_SIZE 4
#define PINSHOT_UI_PREF_QUICK_SAVE 8
#define PINSHOT_UI_DEFAULT_PREFS \
    (PINSHOT_UI_PREFS_VALID | PINSHOT_UI_PREF_WINDOW_SNAP | PINSHOT_UI_PREF_EDGE_SNAP \
     | PINSHOT_UI_PREF_SHOW_SIZE | (1 << 14))

static NSString *const kPinshotPrefsKey = @"PinshotUserPrefsV1";
static NSString *const kPinshotSaveDirKey = @"PinshotSaveDirV1";

#define PINSHOT_UI_EVENT_CAPACITY 64u
#define PINSHOT_UI_RECORD_CAPTURE 1
#define PINSHOT_UI_RECORD_CLIPBOARD 2
#define PINSHOT_UI_KEY_ESCAPE 53
#define PINSHOT_UI_TOAST_LIFETIME 1.8

@class PinshotSettingsController;
@class PinshotAboutController;

static NSStatusItem *g_status_item = nil;
static id g_menu_target = nil;
static BOOL g_tray_menu_open = NO;
static PinshotSettingsController *g_settings = nil;
static PinshotAboutController *g_about = nil;
static NSPanel *g_toast_panel = nil;
static NSTimer *g_toast_timer = nil;

static int32_t g_tray_capture_spec = PINSHOT_UI_DEFAULT_CAPTURE_SPEC;
static int32_t g_tray_clipboard_spec = PINSHOT_UI_DEFAULT_CLIPBOARD_SPEC;
static int32_t g_standalone = 1;
static int32_t g_has_perm = 0;
static int32_t g_prefs_bits = 0;

static int32_t g_pending_capture_spec = PINSHOT_UI_DEFAULT_CAPTURE_SPEC;
static int32_t g_pending_clipboard_spec = PINSHOT_UI_DEFAULT_CLIPBOARD_SPEC;

static int32_t g_events[PINSHOT_UI_EVENT_CAPACITY];
static size_t g_event_head = 0u;
static size_t g_event_count = 0u;

// Posted by hotkey, tray/UI and launch IPC sources to wake a waiting UI loop
// without polling. Safe from background GCD queues: posts a sentinel event to
// the application event queue, which blood_ui_wait treats as an immediate wakeup.
void pinshot_ui_post_wakeup(void) {
    @autoreleasepool {
        if (!NSApp) {
            return;
        }
        NSEvent *ev = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                         location:NSZeroPoint
                                    modifierFlags:0
                                        timestamp:0
                                     windowNumber:0
                                          context:nil
                                          subtype:0
                                            data1:0
                                            data2:0];
        if (ev) {
            [NSApp postEvent:ev atStart:NO];
        }
    }
}

static void pinshot_ui_event_push(int32_t code) {
    if (code < PINSHOT_UI_EVENT_CAPTURE || code > PINSHOT_UI_EVENT_OPEN_ABOUT) {
        return;
    }
    if (g_event_count >= PINSHOT_UI_EVENT_CAPACITY) {
        g_event_head = (g_event_head + 1u) % PINSHOT_UI_EVENT_CAPACITY;
        g_event_count -= 1u;
    }
    size_t tail = (g_event_head + g_event_count) % PINSHOT_UI_EVENT_CAPACITY;
    g_events[tail] = code;
    g_event_count += 1u;
    pinshot_ui_post_wakeup();
}

void pinshot_ui_app_wait(int32_t timeout_ms) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        static BOOL initialized = NO;
        if (!initialized) {
            initialized = YES;
            [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
            [app finishLaunching];
        }
        NSDate *until = (timeout_ms < 0)
            ? [NSDate distantFuture]
            : [NSDate dateWithTimeIntervalSinceNow:(double)timeout_ms / 1000.0];
        NSEvent *ev = [app nextEventMatchingMask:NSEventMaskAny
                                        untilDate:until
                                           inMode:NSDefaultRunLoopMode
                                          dequeue:YES];
        if (ev) {
            if (ev.type != NSEventTypeApplicationDefined) {
                [app sendEvent:ev];
            }
            while ((ev = [app nextEventMatchingMask:NSEventMaskAny
                                           untilDate:[NSDate distantPast]
                                              inMode:NSDefaultRunLoopMode
                                             dequeue:YES]) != nil) {
                if (ev.type != NSEventTypeApplicationDefined) {
                    [app sendEvent:ev];
                }
            }
            [app updateWindows];
        }
    }
}

static int32_t pinshot_ui_ensure_prefs_loaded(void) {
    NSInteger saved = [NSUserDefaults.standardUserDefaults integerForKey:kPinshotPrefsKey];
    if (((int32_t)saved & PINSHOT_UI_PREFS_VALID) != 0) {
        g_prefs_bits = (int32_t)saved;
    } else {
        g_prefs_bits = PINSHOT_UI_DEFAULT_PREFS;
    }
    return g_prefs_bits;
}

static BOOL pinshot_ui_is_in_applications(void) {
    NSString *path = [NSBundle mainBundle].bundlePath;
    if (path.length == 0) {
        return NO;
    }
    NSString *userApps = [NSHomeDirectory() stringByAppendingPathComponent:@"Applications"];
    return [path hasPrefix:@"/Applications/"] || [path hasPrefix:[userApps stringByAppendingString:@"/"]];
}

static void pinshot_ui_activate_app_strong(void) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    [NSApp activateIgnoringOtherApps:YES];
    [[NSRunningApplication currentApplication]
        activateWithOptions:(NSApplicationActivateAllWindows | NSApplicationActivateIgnoringOtherApps)];
#pragma clang diagnostic pop
}

static BOOL pinshot_ui_is_function_key(int32_t key_code) {
    switch (key_code) {
        case 122: // F1
        case 120: // F2
        case 99:  // F3
        case 118: // F4
        case 96:  // F5
        case 97:  // F6
        case 98:  // F7
        case 100: // F8
        case 101: // F9
        case 109: // F10
        case 103: // F11
        case 111: // F12
            return YES;
        default:
            return NO;
    }
}

static void pinshot_ui_reveal_app_in_finder(void) {
    NSURL *url = [NSBundle mainBundle].bundleURL;
    if (!url) {
        return;
    }
    [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[url]];
}

static NSString *pinshot_ui_save_dir(void) {
    NSString *saved = [NSUserDefaults.standardUserDefaults stringForKey:kPinshotSaveDirKey];
    if (saved.length > 0) {
        return saved;
    }
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Desktop"];
}

static void pinshot_ui_populate_tray_menu(NSMenu *menu);
static void pinshot_ui_rebuild_tray_menu(void);
static void pinshot_ui_install_main_menu(void);
static void pinshot_ui_sync_activation_policy(void);
static void pinshot_ui_enter_regular_mode(void);
void pinshot_ui_toast(int32_t kind);

static NSString *pinshot_ui_short_version(void) {
    id value = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    if ([value isKindOfClass:[NSString class]] && ((NSString *)value).length > 0) {
        return (NSString *)value;
    }
    return @"";
}

static NSString *pinshot_ui_build_version(void) {
    id value = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleVersion"];
    if ([value isKindOfClass:[NSString class]] && ((NSString *)value).length > 0) {
        return (NSString *)value;
    }
    return @"";
}

static NSString *pinshot_ui_version_pill_text(void) {
    NSString *shortVer = pinshot_ui_short_version();
    NSString *buildVer = pinshot_ui_build_version();
    if (shortVer.length > 0 && buildVer.length > 0) {
        return [NSString stringWithFormat:@"v%@ · Build %@", shortVer, buildVer];
    }
    if (shortVer.length > 0) {
        return [NSString stringWithFormat:@"v%@", shortVer];
    }
    if (buildVer.length > 0) {
        return [NSString stringWithFormat:@"Build %@", buildVer];
    }
    return @"开发构建";
}

static NSString *pinshot_ui_version_clipboard_text(void) {
    NSString *shortVer = pinshot_ui_short_version();
    NSString *buildVer = pinshot_ui_build_version();
    NSString *osVer = [NSProcessInfo processInfo].operatingSystemVersionString ?: @"macOS";
    if (shortVer.length > 0 && buildVer.length > 0) {
        return [NSString stringWithFormat:@"Pinshot %@ (%@) — macOS %@", shortVer, buildVer, osVer];
    }
    if (shortVer.length > 0) {
        return [NSString stringWithFormat:@"Pinshot %@ — macOS %@", shortVer, osVer];
    }
    return [NSString stringWithFormat:@"Pinshot — macOS %@", osVer];
}

static void pinshot_ui_copy_version_info(void) {
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    if (!pb) {
        return;
    }
    [pb clearContents];
    if ([pb setString:pinshot_ui_version_clipboard_text() forType:NSPasteboardTypeString]) {
        pinshot_ui_toast(PINSHOT_UI_TOAST_VERSION_COPIED);
    }
}

static NSImage *pinshot_ui_app_icon_image(void) {
    NSImage *icon = NSApp.applicationIconImage;
    if (icon) {
        return icon;
    }
    NSString *bundlePath = [NSBundle mainBundle].bundlePath;
    if (bundlePath.length > 0) {
        return [[NSWorkspace sharedWorkspace] iconForFile:bundlePath];
    }
    return nil;
}

static void pinshot_ui_open_screen_recording_settings(void) {
    NSURL *url = [NSURL URLWithString:
        @"x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"];
    if (!url) {
        return;
    }
    NSWorkspaceOpenConfiguration *configuration = [NSWorkspaceOpenConfiguration configuration];
    [[NSWorkspace sharedWorkspace] openURL:url configuration:configuration completionHandler:nil];
}

static NSString *pinshot_ui_char_string(unichar ch) {
    return [NSString stringWithCharacters:&ch length:1];
}

static NSString *pinshot_ui_key_label(int32_t key_code) {
    switch (key_code) {
        case 0: return @"A";
        case 1: return @"S";
        case 2: return @"D";
        case 3: return @"F";
        case 4: return @"H";
        case 5: return @"G";
        case 6: return @"Z";
        case 7: return @"X";
        case 8: return @"C";
        case 9: return @"V";
        case 11: return @"B";
        case 12: return @"Q";
        case 13: return @"W";
        case 14: return @"E";
        case 15: return @"R";
        case 16: return @"Y";
        case 17: return @"T";
        case 18: return @"1";
        case 19: return @"2";
        case 20: return @"3";
        case 21: return @"4";
        case 22: return @"6";
        case 23: return @"5";
        case 24: return @"=";
        case 25: return @"9";
        case 26: return @"7";
        case 27: return @"-";
        case 28: return @"8";
        case 29: return @"0";
        case 30: return @"]";
        case 31: return @"O";
        case 32: return @"U";
        case 33: return @"[";
        case 34: return @"I";
        case 35: return @"P";
        case 36: return @"↩";
        case 37: return @"L";
        case 38: return @"J";
        case 39: return @"'";
        case 40: return @"K";
        case 41: return @";";
        case 42: return @"\\";
        case 43: return @",";
        case 44: return @"/";
        case 45: return @"N";
        case 46: return @"M";
        case 47: return @".";
        case 48: return @"⇥";
        case 49: return @"Space";
        case 50: return @"`";
        case 51: return @"⌫";
        case 53: return @"⎋";
        case 54: return @"⌘";
        case 55: return @"⌘";
        case 56: return @"⇧";
        case 57: return @"⇪";
        case 58: return @"⌥";
        case 59: return @"⌃";
        case 60: return @"⇧";
        case 61: return @"⌥";
        case 62: return @"⌃";
        case 64: return @"F17";
        case 79: return @"F18";
        case 80: return @"F19";
        case 90: return @"F20";
        case 96: return @"F5";
        case 97: return @"F6";
        case 98: return @"F7";
        case 99: return @"F3";
        case 100: return @"F8";
        case 101: return @"F9";
        case 103: return @"F11";
        case 105: return @"F13";
        case 106: return @"F16";
        case 107: return @"F14";
        case 109: return @"F10";
        case 111: return @"F12";
        case 113: return @"F15";
        case 114: return @"Help";
        case 115: return @"↖";
        case 116: return @"⇞";
        case 117: return @"⌦";
        case 118: return @"F4";
        case 119: return @"↘";
        case 120: return @"F2";
        case 121: return @"⇟";
        case 122: return @"F1";
        case 123: return @"←";
        case 124: return @"→";
        case 125: return @"↓";
        case 126: return @"↑";
        default: return [NSString stringWithFormat:@"键%d", key_code];
    }
}

static NSString *pinshot_ui_format_spec(int32_t spec) {
    if ((spec & PINSHOT_UI_SPEC_VALID) == 0 || (spec & 0xFF) > 127) {
        return @"未设置";
    }
    uint32_t mods = (uint32_t)spec & 0xF00u;
    NSMutableString *text = [NSMutableString string];
    if (mods & PINSHOT_UI_MOD_CTRL) [text appendString:@"⌃"];
    if (mods & PINSHOT_UI_MOD_OPT) [text appendString:@"⌥"];
    if (mods & PINSHOT_UI_MOD_SHIFT) [text appendString:@"⇧"];
    if (mods & PINSHOT_UI_MOD_CMD) [text appendString:@"⌘"];
    [text appendString:pinshot_ui_key_label(spec & 0xFF)];
    return text;
}

static NSEventModifierFlags pinshot_ui_menu_modifiers(int32_t spec) {
    NSEventModifierFlags mask = 0;
    if (spec & PINSHOT_UI_MOD_CMD) mask |= NSEventModifierFlagCommand;
    if (spec & PINSHOT_UI_MOD_SHIFT) mask |= NSEventModifierFlagShift;
    if (spec & PINSHOT_UI_MOD_OPT) mask |= NSEventModifierFlagOption;
    if (spec & PINSHOT_UI_MOD_CTRL) mask |= NSEventModifierFlagControl;
    return mask;
}

// Blood's annotation style encodes line and font presets as 0=medium, 1=large, 2=small.
// The preferences UI lists them small -> medium -> large.
static NSInteger pinshot_ui_size_pref_to_segment(int32_t pref) {
    if (pref == 1) return 2;
    if (pref == 2) return 0;
    return 1;
}

static int32_t pinshot_ui_segment_to_size_pref(NSInteger segment) {
    if (segment == 0) return 2;
    if (segment == 2) return 1;
    return 0;
}

static NSString *pinshot_ui_key_equivalent(int32_t key_code) {
    switch (key_code) {
        case 0: return @"a";
        case 1: return @"s";
        case 2: return @"d";
        case 3: return @"f";
        case 4: return @"h";
        case 5: return @"g";
        case 6: return @"z";
        case 7: return @"x";
        case 8: return @"c";
        case 9: return @"v";
        case 11: return @"b";
        case 12: return @"q";
        case 13: return @"w";
        case 14: return @"e";
        case 15: return @"r";
        case 16: return @"y";
        case 17: return @"t";
        case 18: return @"1";
        case 19: return @"2";
        case 20: return @"3";
        case 21: return @"4";
        case 22: return @"6";
        case 23: return @"5";
        case 24: return @"=";
        case 25: return @"9";
        case 26: return @"7";
        case 27: return @"-";
        case 28: return @"8";
        case 29: return @"0";
        case 30: return @"]";
        case 31: return @"o";
        case 32: return @"u";
        case 33: return @"[";
        case 34: return @"i";
        case 35: return @"p";
        case 36: return @"\r";
        case 37: return @"l";
        case 38: return @"j";
        case 39: return @"'";
        case 40: return @"k";
        case 41: return @";";
        case 42: return @"\\";
        case 43: return @",";
        case 44: return @"/";
        case 45: return @"n";
        case 46: return @"m";
        case 47: return @".";
        case 48: return @"\t";
        case 49: return @" ";
        case 50: return @"`";
        case 51: return pinshot_ui_char_string(NSBackspaceCharacter);
        case 53: return pinshot_ui_char_string(0x1B);
        case 117: return pinshot_ui_char_string(NSDeleteCharacter);
        case 123: return pinshot_ui_char_string(NSLeftArrowFunctionKey);
        case 124: return pinshot_ui_char_string(NSRightArrowFunctionKey);
        case 125: return pinshot_ui_char_string(NSDownArrowFunctionKey);
        case 126: return pinshot_ui_char_string(NSUpArrowFunctionKey);
        case 122: return pinshot_ui_char_string(NSF1FunctionKey);
        case 120: return pinshot_ui_char_string(NSF2FunctionKey);
        case 99: return pinshot_ui_char_string(NSF3FunctionKey);
        case 118: return pinshot_ui_char_string(NSF4FunctionKey);
        case 96: return pinshot_ui_char_string(NSF5FunctionKey);
        case 97: return pinshot_ui_char_string(NSF6FunctionKey);
        case 98: return pinshot_ui_char_string(NSF7FunctionKey);
        case 100: return pinshot_ui_char_string(NSF8FunctionKey);
        case 101: return pinshot_ui_char_string(NSF9FunctionKey);
        case 109: return pinshot_ui_char_string(NSF10FunctionKey);
        case 103: return pinshot_ui_char_string(NSF11FunctionKey);
        case 111: return pinshot_ui_char_string(NSF12FunctionKey);
        default: return @"";
    }
}

static NSImage *pinshot_ui_tray_image(void) {
    NSImage *image = [NSImage imageWithSize:NSMakeSize(18.0, 18.0)
                                    flipped:NO
                             drawingHandler:^BOOL(NSRect rect) {
        (void)rect;
        [[NSColor blackColor] setStroke];
        NSBezierPath *corners = [NSBezierPath bezierPath];
        corners.lineWidth = 1.6;
        corners.lineCapStyle = NSLineCapStyleRound;
        corners.lineJoinStyle = NSLineJoinStyleRound;
        // Top-left corner.
        [corners moveToPoint:NSMakePoint(2.5, 13.0)];
        [corners lineToPoint:NSMakePoint(2.5, 15.5)];
        [corners lineToPoint:NSMakePoint(5.0, 15.5)];
        // Top-right corner.
        [corners moveToPoint:NSMakePoint(13.0, 15.5)];
        [corners lineToPoint:NSMakePoint(15.5, 15.5)];
        [corners lineToPoint:NSMakePoint(15.5, 13.0)];
        // Bottom-left corner.
        [corners moveToPoint:NSMakePoint(2.5, 5.0)];
        [corners lineToPoint:NSMakePoint(2.5, 2.5)];
        [corners lineToPoint:NSMakePoint(5.0, 2.5)];
        // Bottom-right corner.
        [corners moveToPoint:NSMakePoint(13.0, 2.5)];
        [corners lineToPoint:NSMakePoint(15.5, 2.5)];
        [corners lineToPoint:NSMakePoint(15.5, 5.0)];
        [corners stroke];

        // Centered pin: round head and a short needle.
        [[NSColor blackColor] setFill];
        NSBezierPath *head = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(6.4, 8.4, 5.2, 5.2)];
        [head fill];
        NSBezierPath *needle = [NSBezierPath bezierPath];
        needle.lineWidth = 1.6;
        needle.lineCapStyle = NSLineCapStyleRound;
        [needle moveToPoint:NSMakePoint(9.0, 8.6)];
        [needle lineToPoint:NSMakePoint(9.0, 4.4)];
        [needle stroke];
        return YES;
    }];
    image.template = YES;
    return image;
}

@interface PinshotMenuItemTarget : NSObject <NSMenuDelegate>
- (void)menuCapture:(id)sender;
- (void)menuCaptureFullscreen:(id)sender;
- (void)menuCaptureDelay3:(id)sender;
- (void)menuCaptureDelay5:(id)sender;
- (void)menuClipboard:(id)sender;
- (void)menuToggleWindowSnap:(id)sender;
- (void)menuToggleEdgeSnap:(id)sender;
- (void)menuToggleShowSize:(id)sender;
- (void)menuOpenSaveDir:(id)sender;
- (void)menuOpenSettings:(id)sender;
- (void)menuOpenAbout:(id)sender;
- (void)menuOpenPermission:(id)sender;
- (void)menuRevealApp:(id)sender;
- (void)menuRelaunch:(id)sender;
- (void)menuQuit:(id)sender;
@end

void pinshot_ui_prompt_screen_permission(void);
void pinshot_ui_open_save_dir(void);

@implementation PinshotMenuItemTarget
- (void)menuWillOpen:(NSMenu *)menu {
    g_tray_menu_open = YES;
    g_has_perm = CGPreflightScreenCaptureAccess() ? 1 : 0;
    pinshot_ui_populate_tray_menu(menu);
}
- (void)menuDidClose:(NSMenu *)menu {
    (void)menu;
    g_tray_menu_open = NO;
}
- (void)menuCapture:(id)sender {
    (void)sender;
    pinshot_ui_event_push(PINSHOT_UI_EVENT_CAPTURE);
}
- (void)menuCaptureFullscreen:(id)sender {
    (void)sender;
    pinshot_ui_event_push(PINSHOT_UI_EVENT_CAPTURE_FULLSCREEN);
}
- (void)menuCaptureDelay3:(id)sender {
    (void)sender;
    pinshot_ui_event_push(PINSHOT_UI_EVENT_CAPTURE_DELAY_3);
}
- (void)menuCaptureDelay5:(id)sender {
    (void)sender;
    pinshot_ui_event_push(PINSHOT_UI_EVENT_CAPTURE_DELAY_5);
}
- (void)menuClipboard:(id)sender {
    (void)sender;
    pinshot_ui_event_push(PINSHOT_UI_EVENT_CLIPBOARD);
}
- (void)menuToggleWindowSnap:(id)sender {
    (void)sender;
    pinshot_ui_event_push(PINSHOT_UI_EVENT_TOGGLE_WINDOW_SNAP);
}
- (void)menuToggleEdgeSnap:(id)sender {
    (void)sender;
    pinshot_ui_event_push(PINSHOT_UI_EVENT_TOGGLE_EDGE_SNAP);
}
- (void)menuToggleShowSize:(id)sender {
    (void)sender;
    pinshot_ui_event_push(PINSHOT_UI_EVENT_TOGGLE_SHOW_SIZE);
}
- (void)menuOpenSaveDir:(id)sender {
    (void)sender;
    pinshot_ui_open_save_dir();
}
- (void)menuOpenSettings:(id)sender {
    (void)sender;
    pinshot_ui_event_push(PINSHOT_UI_EVENT_OPEN_SETTINGS);
}
- (void)menuOpenAbout:(id)sender {
    (void)sender;
    pinshot_ui_event_push(PINSHOT_UI_EVENT_OPEN_ABOUT);
}
- (void)menuOpenPermission:(id)sender {
    (void)sender;
    pinshot_ui_prompt_screen_permission();
}
- (void)menuRevealApp:(id)sender {
    (void)sender;
    pinshot_ui_reveal_app_in_finder();
}
- (void)menuRelaunch:(id)sender {
    (void)sender;
    pinshot_ui_event_push(PINSHOT_UI_EVENT_RELAUNCH);
}
- (void)menuQuit:(id)sender {
    (void)sender;
    pinshot_ui_event_push(PINSHOT_UI_EVENT_QUIT);
}
@end

static NSImage *pinshot_ui_symbol(NSString *name) {
    NSImage *img = [NSImage imageWithSystemSymbolName:name accessibilityDescription:nil];
    if (img) {
        img.template = YES;
    }
    return img;
}

static NSImage *pinshot_ui_symbol_or(NSString *name, NSString *fallback) {
    NSImage *image = pinshot_ui_symbol(name);
    if (!image && fallback.length > 0) {
        image = pinshot_ui_symbol(fallback);
    }
    return image;
}

static void pinshot_ui_ensure_menu_target(void) {
    if (!g_menu_target) {
        g_menu_target = [[PinshotMenuItemTarget alloc] init];
    }
}

static NSMenuItem *pinshot_ui_menu_item(NSString *title, SEL action, int32_t spec) {
    pinshot_ui_ensure_menu_target();
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:@""];
    item.target = g_menu_target;
    item.enabled = YES;
    if (spec >= 0) {
        NSString *equivalent = @"";
        if ((spec & PINSHOT_UI_SPEC_VALID) != 0 && (spec & 0xFF) <= 127) {
            equivalent = pinshot_ui_key_equivalent(spec & 0xFF);
        }
        if (equivalent.length > 0) {
            item.keyEquivalent = equivalent;
            item.keyEquivalentModifierMask = pinshot_ui_menu_modifiers(spec);
        } else {
            item.title = [NSString stringWithFormat:@"%@（%@）", title, pinshot_ui_format_spec(spec)];
        }
    }
    return item;
}

static NSMenuItem *pinshot_ui_std_menu_item(NSString *title,
                                            SEL action,
                                            id target,
                                            NSString *keyEquivalent,
                                            NSEventModifierFlags mask) {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title
                                                  action:action
                                           keyEquivalent:keyEquivalent ?: @""];
    item.target = target;
    if (keyEquivalent.length > 0) {
        item.keyEquivalentModifierMask = mask;
    }
    return item;
}

static NSMenu *pinshot_ui_make_delay_menu(void) {
    NSMenu *delayMenu = [[NSMenu alloc] initWithTitle:@"延时截图"];
    delayMenu.autoenablesItems = NO;
    [delayMenu addItem:pinshot_ui_menu_item(@"3 秒后截取区域", @selector(menuCaptureDelay3:), -1)];
    [delayMenu addItem:pinshot_ui_menu_item(@"5 秒后截取区域", @selector(menuCaptureDelay5:), -1)];
    return delayMenu;
}

static void pinshot_ui_install_main_menu(void) {
    NSApplication *app = [NSApplication sharedApplication];
    if (!app) {
        return;
    }
    pinshot_ui_ensure_menu_target();

    NSMenu *mainMenu = [[NSMenu alloc] initWithTitle:@"MainMenu"];

    // 1. Pinshot application menu (top-left bold app menu).
    NSMenuItem *appMenuItem = [[NSMenuItem alloc] initWithTitle:@"Pinshot" action:nil keyEquivalent:@""];
    NSMenu *appMenu = [[NSMenu alloc] initWithTitle:@"Pinshot"];
    [appMenu addItem:pinshot_ui_menu_item(@"关于 Pinshot", @selector(menuOpenAbout:), -1)];
    [appMenu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *settingsItem = pinshot_ui_menu_item(@"偏好设置…", @selector(menuOpenSettings:), -1);
    settingsItem.keyEquivalent = @",";
    settingsItem.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    [appMenu addItem:settingsItem];
    [appMenu addItem:[NSMenuItem separatorItem]];

    [appMenu addItem:pinshot_ui_std_menu_item(@"隐藏 Pinshot", @selector(hide:), app,
                                              @"h", NSEventModifierFlagCommand)];
    [appMenu addItem:pinshot_ui_std_menu_item(@"隐藏其他", @selector(hideOtherApplications:), app,
                                              @"h", NSEventModifierFlagCommand | NSEventModifierFlagOption)];
    [appMenu addItem:pinshot_ui_std_menu_item(@"全部显示", @selector(unhideAllApplications:), app,
                                              @"", 0)];
    [appMenu addItem:[NSMenuItem separatorItem]];

    [appMenu addItem:pinshot_ui_menu_item(@"重启 Pinshot", @selector(menuRelaunch:), -1)];
    NSMenuItem *quitItem = pinshot_ui_menu_item(@"退出 Pinshot", @selector(menuQuit:), -1);
    quitItem.keyEquivalent = @"q";
    quitItem.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    [appMenu addItem:quitItem];

    appMenuItem.submenu = appMenu;
    [mainMenu addItem:appMenuItem];

    // 2. Capture & file actions menu (avoid binding global Carbon shortcuts as keyEquivalents
    //    so pressing them never triggers both Carbon and AppKit simultaneously).
    NSMenuItem *actionMenuItem = [[NSMenuItem alloc] initWithTitle:@"操作" action:nil keyEquivalent:@""];
    NSMenu *actionMenu = [[NSMenu alloc] initWithTitle:@"操作"];
    [actionMenu addItem:pinshot_ui_menu_item(
        [NSString stringWithFormat:@"截取区域（%@）", pinshot_ui_format_spec(g_tray_capture_spec)],
        @selector(menuCapture:), -1)];
    [actionMenu addItem:pinshot_ui_menu_item(@"截取全屏", @selector(menuCaptureFullscreen:), -1)];
    NSMenuItem *delayRoot = pinshot_ui_menu_item(@"延时截图", nil, -1);
    delayRoot.submenu = pinshot_ui_make_delay_menu();
    [actionMenu addItem:delayRoot];
    [actionMenu addItem:pinshot_ui_menu_item(
        [NSString stringWithFormat:@"从剪贴板贴图（%@）", pinshot_ui_format_spec(g_tray_clipboard_spec)],
        @selector(menuClipboard:), -1)];
    [actionMenu addItem:[NSMenuItem separatorItem]];
    [actionMenu addItem:pinshot_ui_menu_item(@"打开快速保存目录", @selector(menuOpenSaveDir:), -1)];
    [actionMenu addItem:[NSMenuItem separatorItem]];
    [actionMenu addItem:pinshot_ui_std_menu_item(@"关闭窗口", @selector(performClose:), nil,
                                                 @"w", NSEventModifierFlagCommand)];
    actionMenuItem.submenu = actionMenu;
    [mainMenu addItem:actionMenuItem];

    // 3. Standard Edit menu for responder-chain shortcuts inside windows.
    NSMenuItem *editMenuItem = [[NSMenuItem alloc] initWithTitle:@"编辑" action:nil keyEquivalent:@""];
    NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"编辑"];
    [editMenu addItem:pinshot_ui_std_menu_item(@"撤销", @selector(undo:), nil,
                                               @"z", NSEventModifierFlagCommand)];
    [editMenu addItem:pinshot_ui_std_menu_item(@"重做", @selector(redo:), nil,
                                               @"Z", NSEventModifierFlagCommand | NSEventModifierFlagShift)];
    [editMenu addItem:[NSMenuItem separatorItem]];
    [editMenu addItem:pinshot_ui_std_menu_item(@"剪切", @selector(cut:), nil,
                                               @"x", NSEventModifierFlagCommand)];
    [editMenu addItem:pinshot_ui_std_menu_item(@"复制", @selector(copy:), nil,
                                               @"c", NSEventModifierFlagCommand)];
    [editMenu addItem:pinshot_ui_std_menu_item(@"粘贴", @selector(paste:), nil,
                                               @"v", NSEventModifierFlagCommand)];
    [editMenu addItem:pinshot_ui_std_menu_item(@"全选", @selector(selectAll:), nil,
                                               @"a", NSEventModifierFlagCommand)];
    editMenuItem.submenu = editMenu;
    [mainMenu addItem:editMenuItem];

    // 4. Standard Window menu.
    NSMenuItem *windowMenuItem = [[NSMenuItem alloc] initWithTitle:@"窗口" action:nil keyEquivalent:@""];
    NSMenu *windowMenu = [[NSMenu alloc] initWithTitle:@"窗口"];
    [windowMenu addItem:pinshot_ui_std_menu_item(@"最小化", @selector(performMiniaturize:), nil,
                                                 @"m", NSEventModifierFlagCommand)];
    [windowMenu addItem:pinshot_ui_std_menu_item(@"关闭", @selector(performClose:), nil,
                                                 @"w", NSEventModifierFlagCommand)];
    [windowMenu addItem:[NSMenuItem separatorItem]];
    [windowMenu addItem:pinshot_ui_std_menu_item(@"前置全部窗口", @selector(arrangeInFront:), app,
                                                 @"", 0)];
    windowMenuItem.submenu = windowMenu;
    [mainMenu addItem:windowMenuItem];

    app.mainMenu = mainMenu;
    app.windowsMenu = windowMenu;
}

static void pinshot_ui_populate_tray_menu(NSMenu *menu) {
    [menu removeAllItems];
    int32_t prefs = pinshot_ui_ensure_prefs_loaded();

    NSMenuItem *captureItem = pinshot_ui_menu_item(@"截取区域", @selector(menuCapture:), g_tray_capture_spec);
    captureItem.image = pinshot_ui_symbol(@"viewfinder");
    [menu addItem:captureItem];

    NSMenuItem *clipItem = pinshot_ui_menu_item(@"从剪贴板贴图", @selector(menuClipboard:), g_tray_clipboard_spec);
    clipItem.image = pinshot_ui_symbol(@"pin");
    [menu addItem:clipItem];

    NSMenuItem *fullscreenItem = pinshot_ui_menu_item(@"截取全屏", @selector(menuCaptureFullscreen:), -1);
    fullscreenItem.image = pinshot_ui_symbol(@"rectangle.dashed");
    [menu addItem:fullscreenItem];

    NSMenuItem *delayRoot = pinshot_ui_menu_item(@"延时截图", nil, -1);
    delayRoot.image = pinshot_ui_symbol(@"timer");
    delayRoot.submenu = pinshot_ui_make_delay_menu();
    [menu addItem:delayRoot];

    NSMenuItem *options = pinshot_ui_menu_item(@"选区选项", nil, -1);
    options.image = pinshot_ui_symbol(@"slider.horizontal.3");
    options.submenu = [[NSMenu alloc] initWithTitle:@"选区选项"];
    [menu addItem:options];

    NSMenuItem *winSnapItem = pinshot_ui_menu_item(@"窗口智能吸附", @selector(menuToggleWindowSnap:), -1);
    winSnapItem.state = (prefs & PINSHOT_UI_PREF_WINDOW_SNAP) != 0 ? NSControlStateValueOn : NSControlStateValueOff;
    [options.submenu addItem:winSnapItem];

    NSMenuItem *edgeSnapItem = pinshot_ui_menu_item(@"像素边缘吸附", @selector(menuToggleEdgeSnap:), -1);
    edgeSnapItem.state = (prefs & PINSHOT_UI_PREF_EDGE_SNAP) != 0 ? NSControlStateValueOn : NSControlStateValueOff;
    [options.submenu addItem:edgeSnapItem];

    NSMenuItem *sizeBadgeItem = pinshot_ui_menu_item(@"显示选区尺寸", @selector(menuToggleShowSize:), -1);
    sizeBadgeItem.state = (prefs & PINSHOT_UI_PREF_SHOW_SIZE) != 0 ? NSControlStateValueOn : NSControlStateValueOff;
    [options.submenu addItem:sizeBadgeItem];

    [menu addItem:[NSMenuItem separatorItem]];

    if (g_has_perm == 0) {
        NSString *warning = @"需要屏幕录制权限 — 点击打开设置";
        NSMenuItem *permItem = pinshot_ui_menu_item(warning, @selector(menuOpenPermission:), -1);
        permItem.image = pinshot_ui_symbol(@"exclamationmark.triangle.fill");
        permItem.attributedTitle = [[NSAttributedString alloc]
            initWithString:warning
                attributes:@{
                    NSFontAttributeName: [NSFont systemFontOfSize:13.0 weight:NSFontWeightSemibold],
                    NSForegroundColorAttributeName: [NSColor systemOrangeColor],
                }];
        [menu addItem:permItem];
    }

    NSMenuItem *saveDirItem = pinshot_ui_menu_item(@"打开快速保存目录", @selector(menuOpenSaveDir:), -1);
    saveDirItem.image = pinshot_ui_symbol(@"folder");
    [menu addItem:saveDirItem];

    NSMenuItem *settingsItem = pinshot_ui_menu_item(@"偏好设置…", @selector(menuOpenSettings:), -1);
    settingsItem.keyEquivalent = @",";
    settingsItem.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    settingsItem.image = pinshot_ui_symbol(@"gearshape");
    [menu addItem:settingsItem];

    NSString *shortVer = pinshot_ui_short_version();
    NSString *aboutTitle = (shortVer.length > 0)
        ? [NSString stringWithFormat:@"关于 Pinshot v%@", shortVer]
        : @"关于 Pinshot";
    NSMenuItem *aboutItem = pinshot_ui_menu_item(aboutTitle, @selector(menuOpenAbout:), -1);
    aboutItem.image = pinshot_ui_symbol(@"info.circle");
    [menu addItem:aboutItem];

    if (!pinshot_ui_is_in_applications()) {
        NSMenuItem *revealItem = pinshot_ui_menu_item(@"在 Finder 中显示 Pinshot.app", @selector(menuRevealApp:), -1);
        revealItem.image = pinshot_ui_symbol(@"arrow.up.forward.app");
        [menu addItem:revealItem];
    }

    NSMenuItem *relaunchItem = pinshot_ui_menu_item(@"重启 Pinshot", @selector(menuRelaunch:), -1);
    relaunchItem.image = pinshot_ui_symbol(@"arrow.clockwise");
    [menu addItem:relaunchItem];

    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *quitItem = pinshot_ui_menu_item(@"退出 Pinshot", @selector(menuQuit:), -1);
    quitItem.keyEquivalent = @"q";
    quitItem.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    [menu addItem:quitItem];
}

static void pinshot_ui_rebuild_tray_menu(void) {
    if (!g_status_item) {
        return;
    }
    pinshot_ui_ensure_menu_target();
    NSMenu *menu = g_status_item.menu;
    if (!menu) {
        menu = [[NSMenu alloc] initWithTitle:@""];
        menu.autoenablesItems = NO;
        menu.delegate = (id<NSMenuDelegate>)g_menu_target;
        g_status_item.menu = menu;
    }
    if (g_tray_menu_open) {
        pinshot_ui_populate_tray_menu(menu);
    }
}

static NSString *pinshot_ui_toast_message(int32_t kind) {
    switch (kind) {
        case PINSHOT_UI_TOAST_NO_CLIPBOARD_IMAGE: return @"剪贴板中没有图片";
        case PINSHOT_UI_TOAST_COPIED: return @"已复制到剪贴板";
        case PINSHOT_UI_TOAST_SAVED: return @"已保存 PNG 图片";
        case PINSHOT_UI_TOAST_HOTKEYS_UPDATED: return @"快捷键已更新";
        case PINSHOT_UI_TOAST_RUNNING_IN_MENUBAR: return @"Pinshot 已在菜单栏运行";
        case PINSHOT_UI_TOAST_HOTKEY_CONFLICT: return @"快捷键冲突，请更换组合";
        case PINSHOT_UI_TOAST_CAPTURE_FAILED: return @"截图失败，请重试";
        case PINSHOT_UI_TOAST_CLIPBOARD_ERROR: return @"无法读取剪贴板图片";
        case PINSHOT_UI_TOAST_COPY_FAILED: return @"复制失败，请重试";
        case PINSHOT_UI_TOAST_SAVE_FAILED: return @"保存失败，请重试";
        case PINSHOT_UI_TOAST_DELAY_3: return @"3 秒后开始截图…";
        case PINSHOT_UI_TOAST_DELAY_5: return @"5 秒后开始截图…";
        case PINSHOT_UI_TOAST_PREFS_SAVED: return @"偏好设置已保存";
        case PINSHOT_UI_TOAST_COLOR_COPIED: return @"已复制颜色代码";
        case PINSHOT_UI_TOAST_VERSION_COPIED: return @"已复制版本信息";
        default: return nil;
    }
}

typedef enum {
    PINSHOT_TOAST_GLYPH_SUCCESS = 1,
    PINSHOT_TOAST_GLYPH_DELAY = 2,
    PINSHOT_TOAST_GLYPH_PIN = 3,
    PINSHOT_TOAST_GLYPH_WARN = 4,
} PinshotToastGlyph;

static PinshotToastGlyph pinshot_ui_toast_glyph(int32_t kind) {
    switch (kind) {
        case PINSHOT_UI_TOAST_COPIED:
        case PINSHOT_UI_TOAST_SAVED:
        case PINSHOT_UI_TOAST_HOTKEYS_UPDATED:
        case PINSHOT_UI_TOAST_PREFS_SAVED:
        case PINSHOT_UI_TOAST_COLOR_COPIED:
        case PINSHOT_UI_TOAST_VERSION_COPIED:
            return PINSHOT_TOAST_GLYPH_SUCCESS;
        case PINSHOT_UI_TOAST_DELAY_3:
        case PINSHOT_UI_TOAST_DELAY_5:
            return PINSHOT_TOAST_GLYPH_DELAY;
        case PINSHOT_UI_TOAST_RUNNING_IN_MENUBAR:
            return PINSHOT_TOAST_GLYPH_PIN;
        default:
            return PINSHOT_TOAST_GLYPH_WARN;
    }
}

static NSColor *pinshot_ui_toast_symbol_color(int32_t kind) {
    switch (kind) {
        case PINSHOT_UI_TOAST_COPIED:
        case PINSHOT_UI_TOAST_SAVED:
        case PINSHOT_UI_TOAST_HOTKEYS_UPDATED:
        case PINSHOT_UI_TOAST_PREFS_SAVED:
        case PINSHOT_UI_TOAST_COLOR_COPIED:
        case PINSHOT_UI_TOAST_VERSION_COPIED:
            return [NSColor colorWithSRGBRed:0.20 green:0.78 blue:0.35 alpha:1.0];
        case PINSHOT_UI_TOAST_DELAY_3:
        case PINSHOT_UI_TOAST_DELAY_5:
            return [NSColor colorWithSRGBRed:0.25 green:0.61 blue:1.0 alpha:1.0];
        case PINSHOT_UI_TOAST_RUNNING_IN_MENUBAR:
            return [NSColor colorWithSRGBRed:0.35 green:0.78 blue:0.98 alpha:1.0];
        default:
            return [NSColor colorWithSRGBRed:1.0 green:0.62 blue:0.04 alpha:1.0];
    }
}

static NSDictionary<NSAttributedStringKey, id> *pinshot_ui_toast_text_attributes(void) {
    return @{
        NSFontAttributeName: [NSFont systemFontOfSize:13.0 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: [NSColor colorWithSRGBRed:0.95 green:0.97 blue:1.0 alpha:0.96],
    };
}

// Pure CoreGraphics toast view: avoids NSVisualEffectView, layer-backed Metal
// surfaces and SF Symbols so the persistent Shell stays lean (~11-13 MB).
@interface PinshotToastView : NSView
@property (nonatomic, copy) NSString *message;
@property (nonatomic, assign) int32_t kind;
- (instancetype)initWithFrame:(NSRect)frame message:(NSString *)message kind:(int32_t)kind;
@end

@implementation PinshotToastView

- (instancetype)initWithFrame:(NSRect)frame message:(NSString *)message kind:(int32_t)kind {
    self = [super initWithFrame:frame];
    if (!self) {
        return nil;
    }
    _message = [message copy] ?: @"";
    _kind = kind;
    return self;
}

- (BOOL)isOpaque {
    return NO;
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect bounds = self.bounds;
    CGFloat height = NSHeight(bounds);
    CGFloat radius = height / 2.0;

    NSRect pillRect = NSInsetRect(bounds, 0.5, 0.5);
    NSBezierPath *pill = [NSBezierPath bezierPathWithRoundedRect:pillRect xRadius:radius yRadius:radius];
    [[NSColor colorWithSRGBRed:20.0 / 255.0 green:25.0 / 255.0 blue:36.0 / 255.0 alpha:0.92] setFill];
    [pill fill];
    [[NSColor colorWithWhite:1.0 alpha:0.16] setStroke];
    pill.lineWidth = 1.0;
    [pill stroke];

    const CGFloat iconSize = 16.0;
    const CGFloat iconX = 16.0;
    const CGFloat iconY = round((height - iconSize) / 2.0);
    NSColor *tint = pinshot_ui_toast_symbol_color(self.kind);
    PinshotToastGlyph glyph = pinshot_ui_toast_glyph(self.kind);

    if (glyph == PINSHOT_TOAST_GLYPH_SUCCESS) {
        [tint setFill];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(iconX, iconY, iconSize, iconSize)] fill];
        [[NSColor whiteColor] setStroke];
        NSBezierPath *check = [NSBezierPath bezierPath];
        check.lineWidth = 1.8;
        check.lineCapStyle = NSLineCapStyleRound;
        check.lineJoinStyle = NSLineJoinStyleRound;
        [check moveToPoint:NSMakePoint(iconX + 4.3, iconY + 8.0)];
        [check lineToPoint:NSMakePoint(iconX + 7.0, iconY + 5.3)];
        [check lineToPoint:NSMakePoint(iconX + 12.0, iconY + 10.7)];
        [check stroke];
    } else if (glyph == PINSHOT_TOAST_GLYPH_DELAY) {
        [tint setStroke];
        NSBezierPath *ring = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(iconX + 1.5, iconY + 1.0, 13.0, 13.0)];
        ring.lineWidth = 1.6;
        [ring stroke];
        NSBezierPath *hands = [NSBezierPath bezierPath];
        hands.lineWidth = 1.5;
        hands.lineCapStyle = NSLineCapStyleRound;
        [hands moveToPoint:NSMakePoint(iconX + 8.0, iconY + 7.5)];
        [hands lineToPoint:NSMakePoint(iconX + 8.0, iconY + 11.2)];
        [hands moveToPoint:NSMakePoint(iconX + 8.0, iconY + 7.5)];
        [hands lineToPoint:NSMakePoint(iconX + 10.8, iconY + 7.5)];
        [hands stroke];
    } else if (glyph == PINSHOT_TOAST_GLYPH_PIN) {
        [tint setFill];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(iconX + 4.5, iconY + 8.0, 7.0, 7.0)] fill];
        [tint setStroke];
        NSBezierPath *needle = [NSBezierPath bezierPath];
        needle.lineWidth = 2.0;
        needle.lineCapStyle = NSLineCapStyleRound;
        [needle moveToPoint:NSMakePoint(iconX + 8.0, iconY + 8.5)];
        [needle lineToPoint:NSMakePoint(iconX + 8.0, iconY + 1.8)];
        [needle stroke];
    } else {
        [tint setFill];
        NSBezierPath *tri = [NSBezierPath bezierPath];
        tri.lineJoinStyle = NSLineJoinStyleRound;
        [tri moveToPoint:NSMakePoint(iconX + 8.0, iconY + 14.8)];
        [tri lineToPoint:NSMakePoint(iconX + 1.2, iconY + 2.2)];
        [tri lineToPoint:NSMakePoint(iconX + 14.8, iconY + 2.2)];
        [tri closePath];
        [tri fill];
        [[NSColor colorWithSRGBRed:20.0 / 255.0 green:25.0 / 255.0 blue:36.0 / 255.0 alpha:1.0] setStroke];
        NSBezierPath *bang = [NSBezierPath bezierPath];
        bang.lineWidth = 1.7;
        bang.lineCapStyle = NSLineCapStyleRound;
        [bang moveToPoint:NSMakePoint(iconX + 8.0, iconY + 10.8)];
        [bang lineToPoint:NSMakePoint(iconX + 8.0, iconY + 6.4)];
        [bang stroke];
        [[NSColor colorWithSRGBRed:20.0 / 255.0 green:25.0 / 255.0 blue:36.0 / 255.0 alpha:1.0] setFill];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(iconX + 7.1, iconY + 3.6, 1.8, 1.8)] fill];
    }

    NSDictionary<NSAttributedStringKey, id> *attributes = pinshot_ui_toast_text_attributes();
    NSSize textSize = [self.message sizeWithAttributes:attributes];
    CGFloat textY = round((height - textSize.height) / 2.0);
    [self.message drawAtPoint:NSMakePoint(iconX + iconSize + 9.0, textY) withAttributes:attributes];
}
@end

static NSScreen *pinshot_ui_screen_under_mouse(void) {
    NSPoint mouse = [NSEvent mouseLocation];
    for (NSScreen *screen in [NSScreen screens]) {
        if (NSPointInRect(mouse, screen.frame)) {
            return screen;
        }
    }
    NSScreen *main = [NSScreen mainScreen];
    if (main) {
        return main;
    }
    return [NSScreen screens].firstObject;
}

@interface PinshotRecorderButton : NSButton
@property (nonatomic, assign) BOOL recording;
@end

@implementation PinshotRecorderButton
- (void)setRecording:(BOOL)recording {
    if (_recording != recording) {
        _recording = recording;
        [self setNeedsDisplay:YES];
    }
}
- (void)drawRect:(NSRect)dirtyRect {
    [super drawRect:dirtyRect];
    if (self.recording) {
        NSRect borderRect = NSInsetRect(self.bounds, 1.5, 1.5);
        NSBezierPath *border = [NSBezierPath bezierPathWithRoundedRect:borderRect
                                                              xRadius:NSHeight(borderRect) / 2.0
                                                              yRadius:NSHeight(borderRect) / 2.0];
        [[NSColor controlAccentColor] setStroke];
        border.lineWidth = 2.0;
        [border stroke];
    }
}
@end

@interface PinshotColorSwatchButton : NSButton
@property (nonatomic, assign) NSInteger colorIndex;
@property (nonatomic, assign) BOOL selected;
- (instancetype)initWithFrame:(NSRect)frame colorIndex:(NSInteger)colorIndex;
@end

@implementation PinshotColorSwatchButton
- (instancetype)initWithFrame:(NSRect)frame colorIndex:(NSInteger)colorIndex {
    self = [super initWithFrame:frame];
    if (!self) {
        return nil;
    }
    _colorIndex = colorIndex;
    self.title = @"";
    self.bordered = NO;
    self.imagePosition = NSNoImage;
    self.buttonType = NSButtonTypeMomentaryChange;
    self.focusRingType = NSFocusRingTypeExterior;
    return self;
}
- (void)setSelected:(BOOL)selected {
    if (_selected != selected) {
        _selected = selected;
        [self setAccessibilityValue:selected ? @"已选中" : @"未选中"];
        [self setNeedsDisplay:YES];
    }
}
- (NSColor *)swatchColor {
    switch (self.colorIndex) {
        case 1:
            return [NSColor colorWithSRGBRed:0.20 green:0.52 blue:0.98 alpha:1.0];
        case 2:
            return [NSColor colorWithSRGBRed:0.18 green:0.76 blue:0.36 alpha:1.0];
        case 3:
            return [NSColor colorWithSRGBRed:0.98 green:0.80 blue:0.18 alpha:1.0];
        default:
            return [NSColor colorWithSRGBRed:0.95 green:0.27 blue:0.25 alpha:1.0];
    }
}
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect bounds = self.bounds;
    if (self.selected) {
        NSRect ringRect = NSInsetRect(bounds, 1.5, 1.5);
        NSBezierPath *ring = [NSBezierPath bezierPathWithOvalInRect:ringRect];
        ring.lineWidth = 2.0;
        [[NSColor controlAccentColor] setStroke];
        [ring stroke];
    }
    NSRect swatchRect = NSInsetRect(bounds, 3.5, 3.5);
    NSBezierPath *circle = [NSBezierPath bezierPathWithOvalInRect:swatchRect];
    [[self swatchColor] setFill];
    [circle fill];
    NSBezierPath *rim = [NSBezierPath bezierPathWithOvalInRect:NSInsetRect(swatchRect, 0.75, 0.75)];
    rim.lineWidth = 1.0;
    [[NSColor colorWithWhite:1.0 alpha:0.28] setStroke];
    [rim stroke];
}
@end

@interface PinshotCapsuleLabelView : NSView
@property (nonatomic, copy) NSString *text;
@property (nonatomic, strong) NSColor *textColor;
@property (nonatomic, strong) NSColor *fillColor;
@property (nonatomic, strong) NSColor *borderColor;
- (instancetype)initWithFrame:(NSRect)frame text:(NSString *)text;
@end

@implementation PinshotCapsuleLabelView
- (instancetype)initWithFrame:(NSRect)frame text:(NSString *)text {
    self = [super initWithFrame:frame];
    if (!self) {
        return nil;
    }
    _text = [text copy] ?: @"";
    _textColor = [NSColor secondaryLabelColor];
    _fillColor = [[NSColor labelColor] colorWithAlphaComponent:0.06];
    _borderColor = [[NSColor separatorColor] colorWithAlphaComponent:0.75];
    return self;
}
- (BOOL)isOpaque {
    return NO;
}
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect bounds = NSInsetRect(self.bounds, 0.5, 0.5);
    CGFloat radius = NSHeight(bounds) / 2.0;
    NSBezierPath *pill = [NSBezierPath bezierPathWithRoundedRect:bounds xRadius:radius yRadius:radius];
    [(self.fillColor ?: [[NSColor labelColor] colorWithAlphaComponent:0.06]) setFill];
    [pill fill];
    [(self.borderColor ?: [[NSColor separatorColor] colorWithAlphaComponent:0.75]) setStroke];
    pill.lineWidth = 1.0;
    [pill stroke];

    NSDictionary<NSAttributedStringKey, id> *attributes = @{
        NSFontAttributeName: [NSFont systemFontOfSize:11.0 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: self.textColor ?: [NSColor secondaryLabelColor],
    };
    NSSize textSize = [self.text sizeWithAttributes:attributes];
    NSPoint point = NSMakePoint(round((NSWidth(self.bounds) - textSize.width) / 2.0),
                                round((NSHeight(self.bounds) - textSize.height) / 2.0));
    [self.text drawAtPoint:point withAttributes:attributes];
}
@end

@interface PinshotStatusBadgeView : NSView
@property (nonatomic, assign, getter=isGranted) BOOL granted;
@end

@implementation PinshotStatusBadgeView
- (BOOL)isOpaque {
    return NO;
}
- (void)setGranted:(BOOL)granted {
    if (_granted != granted) {
        _granted = granted;
        [self setNeedsDisplay:YES];
    }
}
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    BOOL granted = self.isGranted;
    NSColor *tint = granted ? [NSColor systemGreenColor] : [NSColor systemOrangeColor];
    NSRect bounds = NSInsetRect(self.bounds, 0.5, 0.5);
    CGFloat radius = NSHeight(bounds) / 2.0;
    NSBezierPath *pill = [NSBezierPath bezierPathWithRoundedRect:bounds xRadius:radius yRadius:radius];
    [[tint colorWithAlphaComponent:0.14] setFill];
    [pill fill];
    [[tint colorWithAlphaComponent:0.45] setStroke];
    pill.lineWidth = 1.0;
    [pill stroke];

    CGFloat iconX = 11.0;
    CGFloat iconY = round((NSHeight(self.bounds) - 12.0) / 2.0);
    if (granted) {
        [tint setFill];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(iconX, iconY, 12.0, 12.0)] fill];
        NSBezierPath *check = [NSBezierPath bezierPath];
        check.lineWidth = 1.6;
        check.lineCapStyle = NSLineCapStyleRound;
        check.lineJoinStyle = NSLineJoinStyleRound;
        [check moveToPoint:NSMakePoint(iconX + 3.1, iconY + 6.2)];
        [check lineToPoint:NSMakePoint(iconX + 5.3, iconY + 3.9)];
        [check lineToPoint:NSMakePoint(iconX + 9.0, iconY + 8.2)];
        [[NSColor whiteColor] setStroke];
        [check stroke];
    } else {
        [tint setFill];
        NSBezierPath *triangle = [NSBezierPath bezierPath];
        triangle.lineJoinStyle = NSLineJoinStyleRound;
        [triangle moveToPoint:NSMakePoint(iconX + 6.0, iconY + 11.2)];
        [triangle lineToPoint:NSMakePoint(iconX + 0.8, iconY + 1.0)];
        [triangle lineToPoint:NSMakePoint(iconX + 11.2, iconY + 1.0)];
        [triangle closePath];
        [triangle fill];
        [[NSColor whiteColor] setStroke];
        NSBezierPath *bang = [NSBezierPath bezierPath];
        bang.lineWidth = 1.4;
        bang.lineCapStyle = NSLineCapStyleRound;
        [bang moveToPoint:NSMakePoint(iconX + 6.0, iconY + 7.8)];
        [bang lineToPoint:NSMakePoint(iconX + 6.0, iconY + 4.6)];
        [bang stroke];
        [[NSColor whiteColor] setFill];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(iconX + 5.2, iconY + 2.2, 1.6, 1.6)] fill];
    }

    NSString *text = granted ? @"已授权" : @"未授权";
    NSDictionary<NSAttributedStringKey, id> *attributes = @{
        NSFontAttributeName: [NSFont systemFontOfSize:11.5 weight:NSFontWeightSemibold],
        NSForegroundColorAttributeName: tint,
    };
    NSSize textSize = [text sizeWithAttributes:attributes];
    CGFloat textX = 28.0;
    CGFloat textY = round((NSHeight(self.bounds) - textSize.height) / 2.0);
    [text drawAtPoint:NSMakePoint(textX, textY) withAttributes:attributes];
}
@end

@interface PinshotKeycapView : NSView
@property (nonatomic, copy) NSString *text;
@end

@implementation PinshotKeycapView
- (BOOL)isOpaque {
    return NO;
}
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect bounds = NSInsetRect(self.bounds, 0.5, 0.5);
    NSBezierPath *badge = [NSBezierPath bezierPathWithRoundedRect:bounds xRadius:5.0 yRadius:5.0];
    [[[NSColor labelColor] colorWithAlphaComponent:0.065] setFill];
    [badge fill];
    [[[NSColor separatorColor] colorWithAlphaComponent:0.75] setStroke];
    badge.lineWidth = 1.0;
    [badge stroke];

    NSDictionary<NSAttributedStringKey, id> *attributes = @{
        NSFontAttributeName: [NSFont monospacedSystemFontOfSize:10.5 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: [NSColor labelColor],
    };
    NSSize textSize = [self.text sizeWithAttributes:attributes];
    CGFloat textX = 8.0;
    CGFloat textY = round((NSHeight(self.bounds) - textSize.height) / 2.0);
    [self.text drawAtPoint:NSMakePoint(textX, textY) withAttributes:attributes];
}
@end

static NSImageView *pinshot_ui_app_icon_view(NSRect frame) {
    NSImageView *iconView = [[NSImageView alloc] initWithFrame:frame];
    iconView.image = pinshot_ui_app_icon_image();
    iconView.imageScaling = NSImageScaleProportionallyUpOrDown;
    NSShadow *shadow = [[NSShadow alloc] init];
    shadow.shadowColor = [NSColor colorWithWhite:0.0 alpha:0.20];
    shadow.shadowBlurRadius = 8.0;
    shadow.shadowOffset = NSMakeSize(0.0, -2.0);
    iconView.shadow = shadow;
    return iconView;
}

static PinshotCapsuleLabelView *pinshot_ui_version_pill(NSString *text, CGFloat x, CGFloat y) {
    NSDictionary<NSAttributedStringKey, id> *attributes = @{
        NSFontAttributeName: [NSFont systemFontOfSize:11.0 weight:NSFontWeightMedium],
    };
    NSSize textSize = [text sizeWithAttributes:attributes];
    CGFloat width = ceil(textSize.width) + 20.0;
    return [[PinshotCapsuleLabelView alloc] initWithFrame:NSMakeRect(x, y, width, 22.0) text:text];
}

static PinshotKeycapView *pinshot_ui_keycap_view(NSString *text) {
    NSDictionary<NSAttributedStringKey, id> *attributes = @{
        NSFontAttributeName: [NSFont monospacedSystemFontOfSize:10.5 weight:NSFontWeightMedium],
    };
    NSSize textSize = [text sizeWithAttributes:attributes];
    CGFloat width = ceil(textSize.width) + 16.0;
    if (width < 28.0) width = 28.0;
    if (width > 158.0) width = 158.0;
    PinshotKeycapView *view = [[PinshotKeycapView alloc] initWithFrame:NSMakeRect(0.0, 0.0, width, 21.0)];
    view.text = text;
    [view setAccessibilityElement:YES];
    [view setAccessibilityRole:NSAccessibilityStaticTextRole];
    [view setAccessibilityLabel:text];
    return view;
}

@interface PinshotSettingsController : NSObject <NSWindowDelegate, NSToolbarDelegate>
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) NSToolbar *toolbar;
@property (nonatomic, strong) NSView *paneContainer;
@property (nonatomic, strong) NSView *currentPane;
@property (nonatomic, copy) NSDictionary<NSString *, NSView *> *panes;
// General tab
@property (nonatomic, strong) PinshotStatusBadgeView *permissionBadge;
@property (nonatomic, strong) NSSegmentedControl *modeSegmented;
@property (nonatomic, strong) NSTextField *modeHintLabel;
@property (nonatomic, strong) NSSwitch *autoLaunchSwitch;
@property (nonatomic, strong) NSTextField *autoLaunchStatusLabel;
@property (nonatomic, strong) NSTextField *installPathLabel;
// Shortcuts tab
@property (nonatomic, strong) PinshotRecorderButton *captureButton;
@property (nonatomic, strong) PinshotRecorderButton *clipboardButton;
@property (nonatomic, strong) NSButton *resetButton;
@property (nonatomic, strong) NSTextField *errorLabel;
// Capture tab
@property (nonatomic, strong) NSSwitch *windowSnapSwitch;
@property (nonatomic, strong) NSSwitch *edgeSnapSwitch;
@property (nonatomic, strong) NSSwitch *showSizeSwitch;
@property (nonatomic, strong) NSSegmentedControl *fullscreenActionSegmented;
@property (nonatomic, strong) NSTextField *saveDirLabel;
@property (nonatomic, strong) NSSwitch *quickSaveSwitch;
// Annotations tab
@property (nonatomic, strong) NSPopUpButton *defaultToolPopup;
@property (nonatomic, copy) NSArray<PinshotColorSwatchButton *> *inkButtons;
@property (nonatomic, strong) NSSegmentedControl *defaultLineSegmented;
@property (nonatomic, strong) NSSegmentedControl *defaultFontSegmented;
@property (nonatomic, strong) NSSegmentedControl *defaultCensorModeSegmented;
@property (nonatomic, strong) NSSegmentedControl *defaultCensorLevelSegmented;

@property (nonatomic, strong) id keyMonitor;
@property (nonatomic) int32_t activeCaptureSpec;
@property (nonatomic) int32_t activeClipboardSpec;
@property (nonatomic) int32_t pendingCaptureSpec;
@property (nonatomic) int32_t pendingClipboardSpec;
@property (nonatomic) int32_t standalone;
@property (nonatomic) int32_t hasPerm;
@property (nonatomic) int32_t recordingTarget;
- (instancetype)initWithCaptureSpec:(int32_t)capture
                       clipboardSpec:(int32_t)clipboard
                          standalone:(int32_t)standalone
                             hasPerm:(int32_t)hasPerm;
- (void)syncWithCaptureSpec:(int32_t)capture
                clipboardSpec:(int32_t)clipboard
                   standalone:(int32_t)standalone
                      hasPerm:(int32_t)hasPerm;
- (void)refreshPrefsControls;
- (void)present;
- (void)setSettingsErrorCode:(int32_t)code;
- (void)closeFromNative;
@end

@interface PinshotSettingsController ()
- (NSView *)buildGeneralPane;
- (NSView *)buildShortcutsPane;
- (NSView *)buildCapturePane;
- (NSView *)buildAnnotationsPane;
- (NSView *)buildAboutPane;
- (void)toolbarItemActivated:(id)sender;
- (void)showPaneWithIdentifier:(NSString *)identifier;
- (NSString *)paneTitleForIdentifier:(NSString *)identifier;
- (CGFloat)paneHeightForIdentifier:(NSString *)identifier;
- (void)resizeContentToSize:(NSSize)contentSize animated:(BOOL)animated;
- (void)applyPrefsBits:(int32_t)bits;
@end

static NSBox *pinshot_ui_card(NSRect frame) {
    NSBox *box = [[NSBox alloc] initWithFrame:frame];
    box.boxType = NSBoxCustom;
    box.titlePosition = NSNoTitle;
    box.contentViewMargins = NSMakeSize(0.0, 0.0);
    box.borderWidth = 1.0;
    box.borderColor = [[NSColor separatorColor] colorWithAlphaComponent:0.7];
    box.cornerRadius = 10.0;
    NSColor *base = [NSColor controlBackgroundColor];
    NSColor *fill = [base blendedColorWithFraction:0.05 ofColor:[NSColor quaternaryLabelColor]];
    box.fillColor = fill ?: base;
    return box;
}

static NSTextField *pinshot_ui_section_label(NSString *title, NSRect frame) {
    NSTextField *label = [NSTextField labelWithString:title];
    label.frame = frame;
    label.font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightSemibold];
    label.textColor = [NSColor labelColor];
    return label;
}

static NSTextField *pinshot_ui_row_label(NSString *title, NSRect frame) {
    NSTextField *label = [NSTextField labelWithString:title];
    label.frame = frame;
    label.font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightRegular];
    label.textColor = [NSColor labelColor];
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    return label;
}

static NSTextField *pinshot_ui_hint_label(NSString *title, NSRect frame) {
    NSTextField *label = [NSTextField wrappingLabelWithString:title];
    label.frame = frame;
    label.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightRegular];
    label.textColor = [NSColor secondaryLabelColor];
    return label;
}

static NSButton *pinshot_ui_push_button(NSString *title, NSRect frame, id target, SEL action) {
    NSButton *button = [NSButton buttonWithTitle:title target:target action:action];
    button.frame = frame;
    button.bezelStyle = NSBezelStyleRounded;
    button.font = [NSFont systemFontOfSize:12.5 weight:NSFontWeightRegular];
    return button;
}

static NSSwitch *pinshot_ui_switch(id target, SEL action) {
    NSSwitch *toggle = [[NSSwitch alloc] initWithFrame:NSMakeRect(0.0, 0.0, 40.0, 22.0)];
    toggle.target = target;
    toggle.action = action;
    return toggle;
}

static NSSegmentedControl *pinshot_ui_segmented(NSArray<NSString *> *labels,
                                               NSRect frame,
                                               id target,
                                               SEL action) {
    NSSegmentedControl *segmented = [NSSegmentedControl segmentedControlWithLabels:labels
                                                                      trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                            target:target
                                                                            action:action];
    segmented.frame = frame;
    segmented.segmentStyle = NSSegmentStyleRounded;
    segmented.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightMedium];
    if (labels.count > 0) {
        CGFloat segmentWidth = round(NSWidth(frame) / (CGFloat)labels.count);
        for (NSInteger i = 0; i < (NSInteger)labels.count; i++) {
            [segmented setWidth:segmentWidth forSegment:i];
        }
    }
    segmented.selectedSegment = 0;
    return segmented;
}

static NSPopUpButton *pinshot_ui_popup(NSArray<NSString *> *items, NSRect frame, id target, SEL action) {
    NSPopUpButton *popup = [[NSPopUpButton alloc] initWithFrame:frame pullsDown:NO];
    [popup addItemsWithTitles:items];
    popup.target = target;
    popup.action = action;
    popup.font = [NSFont systemFontOfSize:12.5 weight:NSFontWeightRegular];
    return popup;
}

static void pinshot_ui_add_divider(NSView *parent, CGFloat cardWidth, CGFloat y) {
    NSBox *line = [[NSBox alloc] initWithFrame:NSMakeRect(16.0, y, cardWidth - 32.0, 1.0)];
    line.boxType = NSBoxCustom;
    line.titlePosition = NSNoTitle;
    line.contentViewMargins = NSMakeSize(0.0, 0.0);
    line.borderWidth = 0.0;
    line.cornerRadius = 0.0;
    line.fillColor = [[NSColor separatorColor] colorWithAlphaComponent:0.65];
    [parent addSubview:line];
}

static NSTextField *pinshot_ui_add_switch_row(NSView *parent,
                                              CGFloat rowTop,
                                              CGFloat rowHeight,
                                              CGFloat cardWidth,
                                              NSString *title,
                                              NSString *subtitle,
                                              NSSwitch *toggle) {
    CGFloat toggleWidth = 40.0;
    CGFloat toggleX = cardWidth - 16.0 - toggleWidth;
    toggle.frame = NSMakeRect(round(toggleX),
                              round(rowTop - (rowHeight + 22.0) / 2.0),
                              toggleWidth,
                              22.0);
    [parent addSubview:toggle];

    CGFloat textWidth = toggleX - 12.0 - 16.0;
    NSTextField *titleLabel = pinshot_ui_row_label(title,
        NSMakeRect(16.0, round(rowTop - 8.0 - 18.0), textWidth, 18.0));
    [parent addSubview:titleLabel];

    NSTextField *subtitleLabel = [NSTextField labelWithString:subtitle ?: @""];
    subtitleLabel.frame = NSMakeRect(16.0, round(rowTop - 8.0 - 18.0 - 3.0 - 15.0), textWidth, 15.0);
    subtitleLabel.font = [NSFont systemFontOfSize:11.0 weight:NSFontWeightRegular];
    subtitleLabel.textColor = [NSColor secondaryLabelColor];
    subtitleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [parent addSubview:subtitleLabel];
    return subtitleLabel;
}

static void pinshot_ui_add_control_row(NSView *parent,
                                       CGFloat rowTop,
                                       CGFloat rowHeight,
                                       CGFloat cardWidth,
                                       NSString *title,
                                       NSView *control,
                                       CGFloat controlWidth,
                                       CGFloat controlHeight) {
    CGFloat controlX = cardWidth - 16.0 - controlWidth;
    control.frame = NSMakeRect(round(controlX),
                               round(rowTop - (rowHeight + controlHeight) / 2.0),
                               controlWidth,
                               controlHeight);
    [parent addSubview:control];

    CGFloat titleWidth = controlX - 12.0 - 16.0;
    NSTextField *label = pinshot_ui_row_label(title,
        NSMakeRect(16.0, round(rowTop - (rowHeight + 18.0) / 2.0), titleWidth, 18.0));
    [parent addSubview:label];
}

static void pinshot_ui_add_metadata_row(NSView *parent,
                                        CGFloat rowTop,
                                        CGFloat rowHeight,
                                        CGFloat cardWidth,
                                        CGFloat labelWidth,
                                        NSString *labelText,
                                        NSString *valueText,
                                        BOOL truncateMiddle) {
    CGFloat labelHeight = 16.0;
    CGFloat y = round(rowTop - (rowHeight + labelHeight) / 2.0);
    NSTextField *label = [NSTextField labelWithString:labelText];
    label.frame = NSMakeRect(16.0, y, labelWidth, labelHeight);
    label.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightRegular];
    label.textColor = [NSColor secondaryLabelColor];
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    [parent addSubview:label];

    CGFloat valueX = 16.0 + labelWidth + 12.0;
    NSTextField *value = [NSTextField labelWithString:valueText ?: @""];
    value.frame = NSMakeRect(valueX, y, cardWidth - 16.0 - valueX, labelHeight);
    value.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightRegular];
    value.textColor = [NSColor labelColor];
    value.lineBreakMode = truncateMiddle ? NSLineBreakByTruncatingMiddle : NSLineBreakByTruncatingTail;
    value.toolTip = valueText;
    [parent addSubview:value];
}

static void pinshot_ui_add_cheatsheet_row(NSView *parent,
                                          CGFloat rowTop,
                                          CGFloat rowHeight,
                                          NSString *keys,
                                          NSString *action) {
    PinshotKeycapView *keycap = pinshot_ui_keycap_view(keys);
    NSRect keycapFrame = keycap.frame;
    keycapFrame.origin.x = 16.0;
    keycapFrame.origin.y = round(rowTop - rowHeight + (rowHeight - NSHeight(keycapFrame)) / 2.0);
    keycap.frame = keycapFrame;
    [parent addSubview:keycap];

    NSTextField *actionLabel = [NSTextField labelWithString:action];
    actionLabel.frame = NSMakeRect(188.0,
                                   round(rowTop - rowHeight + (rowHeight - 18.0) / 2.0),
                                   276.0,
                                   18.0);
    actionLabel.font = [NSFont systemFontOfSize:12.5 weight:NSFontWeightRegular];
    actionLabel.textColor = [NSColor labelColor];
    actionLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [parent addSubview:actionLabel];
}

@implementation PinshotSettingsController

- (instancetype)initWithCaptureSpec:(int32_t)capture
                       clipboardSpec:(int32_t)clipboard
                          standalone:(int32_t)standalone
                             hasPerm:(int32_t)hasPerm {
    self = [super init];
    if (!self) {
        return nil;
    }
    _activeCaptureSpec = capture;
    _activeClipboardSpec = clipboard;
    _pendingCaptureSpec = capture;
    _pendingClipboardSpec = clipboard;
    _standalone = standalone;
    _hasPerm = hasPerm;
    _recordingTarget = 0;

    NSRect contentRect = NSMakeRect(0.0, 0.0, 520.0, 416.0);
    NSWindow *window = [[NSWindow alloc] initWithContentRect:contentRect
                                                  styleMask:(NSWindowStyleMaskTitled
                                                             | NSWindowStyleMaskClosable
                                                             | NSWindowStyleMaskMiniaturizable)
                                                    backing:NSBackingStoreBuffered
                                                      defer:NO];
    window.title = @"通用";
    window.releasedWhenClosed = NO;
    window.delegate = self;
    window.tabbingMode = NSWindowTabbingModeDisallowed;
    window.contentMinSize = NSMakeSize(520.0, 120.0);
    window.contentMaxSize = NSMakeSize(520.0, 1000.0);
    _window = window;

    NSView *content = window.contentView;
    if (!content) {
        return nil;
    }

    NSToolbar *toolbar = [[NSToolbar alloc] initWithIdentifier:@"PinshotPreferencesToolbar"];
    toolbar.delegate = self;
    toolbar.allowsUserCustomization = NO;
    toolbar.autosavesConfiguration = NO;
    toolbar.displayMode = NSToolbarDisplayModeIconAndLabel;
    if (@available(macOS 11.0, *)) {
        window.toolbarStyle = NSWindowToolbarStylePreference;
    }
    _toolbar = toolbar;
    window.toolbar = toolbar;

    NSView *paneContainer = [[NSView alloc] initWithFrame:content.bounds];
    paneContainer.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _paneContainer = paneContainer;
    [content addSubview:paneContainer];

    NSView *generalPane = [self buildGeneralPane];
    NSView *shortcutsPane = [self buildShortcutsPane];
    NSView *capturePane = [self buildCapturePane];
    NSView *annotationsPane = [self buildAnnotationsPane];
    NSView *aboutPane = [self buildAboutPane];
    self.panes = @{
        @"general": generalPane,
        @"shortcuts": shortcutsPane,
        @"capture": capturePane,
        @"annotations": annotationsPane,
        @"about": aboutPane,
    };

    toolbar.selectedItemIdentifier = @"general";
    [self showPaneWithIdentifier:@"general"];

    [self refreshLabels];
    [self refreshMode];
    [self refreshPermission];
    [self refreshAutoLaunch];
    [self refreshPrefsControls];
    return self;
}

- (NSView *)buildGeneralPane {
    NSView *pane = [[NSView alloc] initWithFrame:NSMakeRect(0.0, 0.0, 520.0, 416.0)];

    NSBox *permissionCard = pinshot_ui_card(NSMakeRect(20.0, 256.0, 480.0, 142.0));
    NSView *pc = permissionCard.contentView;
    [pc addSubview:pinshot_ui_section_label(@"屏幕录制权限", NSMakeRect(16.0, 110.0, 240.0, 18.0))];

    _permissionBadge = [[PinshotStatusBadgeView alloc] initWithFrame:NSMakeRect(376.0, 107.0, 88.0, 24.0)];
    [pc addSubview:_permissionBadge];

    [pc addSubview:pinshot_ui_hint_label(
        @"若系统设置列表中未找到 Pinshot，可点「在 Finder 中显示」将 Pinshot.app 拖入列表；勾选后请点「重启生效」。",
        NSMakeRect(16.0, 66.0, 448.0, 36.0))];

    NSButton *openSettingsButton = pinshot_ui_push_button(@"打开系统设置", NSMakeRect(16.0, 16.0, 122.0, 28.0),
                                                          self, @selector(openScreenRecordingSettings:));
    [pc addSubview:openSettingsButton];
    NSButton *revealAppButton = pinshot_ui_push_button(@"在 Finder 中显示", NSMakeRect(146.0, 16.0, 136.0, 28.0),
                                                       self, @selector(revealAppInFinder:));
    [pc addSubview:revealAppButton];
    NSButton *relaunchButton = pinshot_ui_push_button(@"重启生效", NSMakeRect(290.0, 16.0, 112.0, 28.0),
                                                      self, @selector(relaunchApp:));
    [pc addSubview:relaunchButton];
    [pane addSubview:permissionCard];

    NSBox *modeCard = pinshot_ui_card(NSMakeRect(20.0, 18.0, 480.0, 222.0));
    NSView *mc = modeCard.contentView;
    [mc addSubview:pinshot_ui_section_label(@"运行模式与启动", NSMakeRect(16.0, 190.0, 240.0, 18.0))];

    _modeSegmented = pinshot_ui_segmented(@[@"独立常驻", @"仅命令 / Tinycast"],
                                          NSMakeRect(16.0, 152.0, 448.0, 28.0),
                                          self, @selector(modeChanged:));
    [mc addSubview:_modeSegmented];

    _modeHintLabel = pinshot_ui_hint_label(@"", NSMakeRect(16.0, 110.0, 448.0, 34.0));
    [mc addSubview:_modeHintLabel];

    pinshot_ui_add_divider(mc, 480.0, 100.0);

    _autoLaunchSwitch = pinshot_ui_switch(self, @selector(autoLaunchChanged:));
    _autoLaunchStatusLabel = pinshot_ui_add_switch_row(mc, 100.0, 48.0, 480.0,
                                                       @"登录 macOS 时自动启动", @"", _autoLaunchSwitch);

    pinshot_ui_add_divider(mc, 480.0, 46.0);

    _installPathLabel = pinshot_ui_hint_label(@"", NSMakeRect(16.0, 10.0, 448.0, 32.0));
    [mc addSubview:_installPathLabel];
    [pane addSubview:modeCard];

    return pane;
}

- (NSView *)buildShortcutsPane {
    NSView *pane = [[NSView alloc] initWithFrame:NSMakeRect(0.0, 0.0, 520.0, 540.0)];

    NSBox *hotkeyCard = pinshot_ui_card(NSMakeRect(20.0, 334.0, 480.0, 188.0));
    NSView *hc = hotkeyCard.contentView;
    [hc addSubview:pinshot_ui_section_label(@"全局快捷键", NSMakeRect(16.0, 156.0, 240.0, 18.0))];

    _captureButton = [[PinshotRecorderButton alloc] initWithFrame:NSMakeRect(224.0, 112.0, 240.0, 32.0)];
    _captureButton.bezelStyle = NSBezelStyleRounded;
    _captureButton.font = [NSFont monospacedSystemFontOfSize:12.5 weight:NSFontWeightMedium];
    _captureButton.target = self;
    _captureButton.action = @selector(recordCapture:);
    _captureButton.toolTip = @"点击后按下新的组合键，Esc 取消录制";
    [hc addSubview:_captureButton];
    [hc addSubview:pinshot_ui_row_label(@"截取屏幕区域", NSMakeRect(16.0, 119.0, 196.0, 18.0))];

    pinshot_ui_add_divider(hc, 480.0, 104.0);

    _clipboardButton = [[PinshotRecorderButton alloc] initWithFrame:NSMakeRect(224.0, 64.0, 240.0, 32.0)];
    _clipboardButton.bezelStyle = NSBezelStyleRounded;
    _clipboardButton.font = [NSFont monospacedSystemFontOfSize:12.5 weight:NSFontWeightMedium];
    _clipboardButton.target = self;
    _clipboardButton.action = @selector(recordClipboard:);
    _clipboardButton.toolTip = @"点击后按下新的组合键，Esc 取消录制";
    [hc addSubview:_clipboardButton];
    [hc addSubview:pinshot_ui_row_label(@"从剪贴板贴图", NSMakeRect(16.0, 71.0, 196.0, 18.0))];

    pinshot_ui_add_divider(hc, 480.0, 56.0);

    _resetButton = pinshot_ui_push_button(@"恢复默认", NSMakeRect(16.0, 14.0, 132.0, 28.0),
                                          self, @selector(restoreDefaults:));
    [hc addSubview:_resetButton];

    _errorLabel = [NSTextField labelWithString:@""];
    _errorLabel.frame = NSMakeRect(160.0, 19.0, 304.0, 18.0);
    _errorLabel.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightRegular];
    _errorLabel.textColor = [NSColor systemRedColor];
    _errorLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [_errorLabel setHidden:YES];
    [hc addSubview:_errorLabel];
    [pane addSubview:hotkeyCard];

    NSBox *keysCard = pinshot_ui_card(NSMakeRect(20.0, 18.0, 480.0, 300.0));
    NSView *kc = keysCard.contentView;
    [kc addSubview:pinshot_ui_section_label(@"编辑器内常用按键", NSMakeRect(16.0, 268.0, 280.0, 18.0))];

    pinshot_ui_add_cheatsheet_row(kc, 256.0, 27.0, @"双击选区 / ⏎ / ⌘C", @"复制并退出");
    pinshot_ui_add_cheatsheet_row(kc, 229.0, 27.0, @"⌘P", @"置顶贴图，保留剪贴板内容");
    pinshot_ui_add_cheatsheet_row(kc, 202.0, 27.0, @"⌘S", @"保存 PNG");
    pinshot_ui_add_cheatsheet_row(kc, 175.0, 27.0, @"Tab / ⌥", @"切换窗口吸附 / 暂停边缘吸附");
    pinshot_ui_add_cheatsheet_row(kc, 148.0, 27.0, @"Space", @"按住拖动选区");
    pinshot_ui_add_cheatsheet_row(kc, 121.0, 27.0, @"⌘Z / ⇧⌘Z", @"撤销 / 重做");
    pinshot_ui_add_cheatsheet_row(kc, 94.0, 27.0, @"Delete / ↑↓←→", @"删除 / 微调标注");
    pinshot_ui_add_cheatsheet_row(kc, 67.0, 27.0, @"H / G / I", @"高亮 / 放大镜 / 取色器");
    pinshot_ui_add_cheatsheet_row(kc, 40.0, 27.0, @"Esc", @"取消当前操作或退出");
    [pane addSubview:keysCard];

    return pane;
}

- (NSView *)buildCapturePane {
    NSView *pane = [[NSView alloc] initWithFrame:NSMakeRect(0.0, 0.0, 520.0, 450.0)];

    NSBox *snapCard = pinshot_ui_card(NSMakeRect(20.0, 236.0, 480.0, 196.0));
    NSView *sc = snapCard.contentView;
    [sc addSubview:pinshot_ui_section_label(@"选区与吸附", NSMakeRect(16.0, 164.0, 240.0, 18.0))];

    _windowSnapSwitch = pinshot_ui_switch(self, @selector(prefsControlChanged:));
    pinshot_ui_add_switch_row(sc, 156.0, 48.0, 480.0,
                              @"窗口智能吸附", @"悬停高亮窗口，单击即可选中", _windowSnapSwitch);
    pinshot_ui_add_divider(sc, 480.0, 108.0);

    _edgeSnapSwitch = pinshot_ui_switch(self, @selector(prefsControlChanged:));
    pinshot_ui_add_switch_row(sc, 108.0, 48.0, 480.0,
                              @"像素边缘吸附", @"松手自动贴合像素级界面边界", _edgeSnapSwitch);
    pinshot_ui_add_divider(sc, 480.0, 60.0);

    _showSizeSwitch = pinshot_ui_switch(self, @selector(prefsControlChanged:));
    pinshot_ui_add_switch_row(sc, 60.0, 48.0, 480.0,
                              @"选区尺寸标签", @"在选区左上角显示宽高尺寸", _showSizeSwitch);
    [pane addSubview:snapCard];

    NSBox *outputCard = pinshot_ui_card(NSMakeRect(20.0, 18.0, 480.0, 202.0));
    NSView *oc = outputCard.contentView;
    [oc addSubview:pinshot_ui_section_label(@"全屏与输出", NSMakeRect(16.0, 170.0, 240.0, 18.0))];

    _fullscreenActionSegmented = pinshot_ui_segmented(@[@"直接复制", @"进入标注", @"直接保存"],
                                                      NSMakeRect(224.0, 126.0, 240.0, 26.0),
                                                      self, @selector(prefsControlChanged:));
    pinshot_ui_add_control_row(oc, 162.0, 46.0, 480.0,
                               @"全屏截图后动作", _fullscreenActionSegmented, 240.0, 26.0);
    pinshot_ui_add_divider(oc, 480.0, 116.0);

    [oc addSubview:pinshot_ui_row_label(@"快速保存目录", NSMakeRect(16.0, 79.0, 100.0, 18.0))];
    NSBox *pathPill = pinshot_ui_card(NSMakeRect(128.0, 75.0, 196.0, 26.0));
    pathPill.cornerRadius = 6.0;
    pathPill.borderColor = [[NSColor separatorColor] colorWithAlphaComponent:0.55];
    [oc addSubview:pathPill];
    _saveDirLabel = [NSTextField labelWithString:@""];
    _saveDirLabel.frame = NSMakeRect(136.0, 80.0, 180.0, 16.0);
    _saveDirLabel.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightRegular];
    _saveDirLabel.textColor = [NSColor secondaryLabelColor];
    _saveDirLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [oc addSubview:_saveDirLabel];

    NSButton *chooseDirButton = pinshot_ui_push_button(@"更改…", NSMakeRect(342.0, 76.0, 62.0, 24.0),
                                                       self, @selector(chooseSaveDir:));
    chooseDirButton.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightRegular];
    [oc addSubview:chooseDirButton];
    NSButton *openDirButton = pinshot_ui_push_button(@"打开", NSMakeRect(410.0, 76.0, 54.0, 24.0),
                                                     self, @selector(openSaveDir:));
    openDirButton.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightRegular];
    [oc addSubview:openDirButton];
    pinshot_ui_add_divider(oc, 480.0, 60.0);

    _quickSaveSwitch = pinshot_ui_switch(self, @selector(prefsControlChanged:));
    pinshot_ui_add_switch_row(oc, 60.0, 48.0, 480.0,
                              @"快速保存（跳过弹窗）",
                              @"点击「保存」时直接写入默认目录，不再弹出面板",
                              _quickSaveSwitch);
    [pane addSubview:outputCard];

    return pane;
}

- (NSView *)buildAnnotationsPane {
    NSView *pane = [[NSView alloc] initWithFrame:NSMakeRect(0.0, 0.0, 520.0, 460.0)];

    NSBox *toolCard = pinshot_ui_card(NSMakeRect(20.0, 300.0, 480.0, 142.0));
    NSView *tc = toolCard.contentView;
    [tc addSubview:pinshot_ui_section_label(@"默认工具与颜色", NSMakeRect(16.0, 110.0, 240.0, 18.0))];

    _defaultToolPopup = pinshot_ui_popup(
        @[@"矩形", @"椭圆", @"直线", @"箭头", @"画笔", @"荧光笔",
          @"脱敏 / 马赛克", @"序号", @"文字", @"聚光灯高亮", @"放大镜"],
        NSMakeRect(204.0, 66.0, 260.0, 26.0),
        self, @selector(prefsControlChanged:));
    pinshot_ui_add_control_row(tc, 102.0, 46.0, 480.0,
                               @"默认标注工具", _defaultToolPopup, 260.0, 26.0);
    pinshot_ui_add_divider(tc, 480.0, 56.0);

    [tc addSubview:pinshot_ui_row_label(@"默认颜色", NSMakeRect(16.0, 24.0, 196.0, 18.0))];
    NSMutableArray<PinshotColorSwatchButton *> *buttons = [NSMutableArray arrayWithCapacity:4];
    NSArray<NSString *> *colorNames = @[@"红色", @"蓝色", @"绿色", @"黄色"];
    for (NSInteger i = 0; i < 4; i++) {
        PinshotColorSwatchButton *button = [[PinshotColorSwatchButton alloc]
            initWithFrame:NSMakeRect(338.0 + i * 34.0, 21.0, 24.0, 24.0)
               colorIndex:i];
        button.tag = i;
        button.target = self;
        button.action = @selector(swatchClicked:);
        button.toolTip = colorNames[(NSUInteger)i];
        [button setAccessibilityLabel:button.toolTip];
        [tc addSubview:button];
        [buttons addObject:button];
    }
    self.inkButtons = buttons;
    [pane addSubview:toolCard];

    NSBox *styleCard = pinshot_ui_card(NSMakeRect(20.0, 18.0, 480.0, 266.0));
    NSView *stc = styleCard.contentView;
    [stc addSubview:pinshot_ui_section_label(@"线条、文字与脱敏", NSMakeRect(16.0, 234.0, 280.0, 18.0))];

    _defaultLineSegmented = pinshot_ui_segmented(@[@"细 1pt", @"中 3pt", @"粗 5pt"],
                                                 NSMakeRect(224.0, 193.0, 240.0, 26.0),
                                                 self, @selector(prefsControlChanged:));
    pinshot_ui_add_control_row(stc, 226.0, 40.0, 480.0,
                               @"默认线宽", _defaultLineSegmented, 240.0, 26.0);
    pinshot_ui_add_divider(stc, 480.0, 186.0);

    _defaultFontSegmented = pinshot_ui_segmented(@[@"小 14", @"中 18", @"大 26"],
                                                 NSMakeRect(224.0, 153.0, 240.0, 26.0),
                                                 self, @selector(prefsControlChanged:));
    pinshot_ui_add_control_row(stc, 186.0, 40.0, 480.0,
                               @"默认字号", _defaultFontSegmented, 240.0, 26.0);
    pinshot_ui_add_divider(stc, 480.0, 146.0);

    _defaultCensorModeSegmented = pinshot_ui_segmented(@[@"马赛克", @"模糊", @"实心"],
                                                       NSMakeRect(224.0, 113.0, 240.0, 26.0),
                                                       self, @selector(prefsControlChanged:));
    pinshot_ui_add_control_row(stc, 146.0, 40.0, 480.0,
                               @"默认脱敏方式", _defaultCensorModeSegmented, 240.0, 26.0);
    pinshot_ui_add_divider(stc, 480.0, 106.0);

    _defaultCensorLevelSegmented = pinshot_ui_segmented(@[@"轻", @"中", @"强"],
                                                        NSMakeRect(224.0, 73.0, 240.0, 26.0),
                                                        self, @selector(prefsControlChanged:));
    pinshot_ui_add_control_row(stc, 106.0, 40.0, 480.0,
                               @"默认脱敏强度", _defaultCensorLevelSegmented, 240.0, 26.0);
    pinshot_ui_add_divider(stc, 480.0, 66.0);

    NSButton *resetAnnotationsButton = pinshot_ui_push_button(@"恢复默认标注偏好",
                                                              NSMakeRect(16.0, 20.0, 154.0, 28.0),
                                                              self, @selector(resetAnnotationPrefs:));
    [stc addSubview:resetAnnotationsButton];
    [stc addSubview:pinshot_ui_hint_label(@"仅恢复工具、颜色、线宽、字号与脱敏默认值",
                                         NSMakeRect(184.0, 25.0, 280.0, 18.0))];
    [pane addSubview:styleCard];

    return pane;
}

- (NSView *)buildAboutPane {
    NSView *pane = [[NSView alloc] initWithFrame:NSMakeRect(0.0, 0.0, 520.0, 422.0)];

    NSBox *heroCard = pinshot_ui_card(NSMakeRect(20.0, 270.0, 480.0, 134.0));
    NSView *hc = heroCard.contentView;
    [hc addSubview:pinshot_ui_app_icon_view(NSMakeRect(24.0, 35.0, 64.0, 64.0))];

    NSTextField *nameLabel = [NSTextField labelWithString:@"Pinshot"];
    nameLabel.frame = NSMakeRect(108.0, 86.0, 348.0, 24.0);
    nameLabel.font = [NSFont systemFontOfSize:20.0 weight:NSFontWeightSemibold];
    nameLabel.textColor = [NSColor labelColor];
    [hc addSubview:nameLabel];

    NSString *versionText = pinshot_ui_version_pill_text();
    PinshotCapsuleLabelView *versionPill = pinshot_ui_version_pill(versionText, 108.0, 56.0);
    [hc addSubview:versionPill];

    NSTextField *taglineLabel = [NSTextField labelWithString:@"轻量原生截图、标注与贴图工具"];
    taglineLabel.frame = NSMakeRect(108.0, 28.0, 348.0, 18.0);
    taglineLabel.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightRegular];
    taglineLabel.textColor = [NSColor secondaryLabelColor];
    taglineLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [hc addSubview:taglineLabel];
    [pane addSubview:heroCard];

    NSBox *metaCard = pinshot_ui_card(NSMakeRect(20.0, 18.0, 480.0, 236.0));
    NSView *ic = metaCard.contentView;
    [ic addSubview:pinshot_ui_section_label(@"应用与环境", NSMakeRect(16.0, 204.0, 240.0, 18.0))];

    NSString *bundleId = [NSBundle mainBundle].bundleIdentifier ?: @"local.pinshot";
    NSString *osVer = [NSProcessInfo processInfo].operatingSystemVersionString ?: @"macOS";
    NSString *bundlePath = [NSBundle mainBundle].bundlePath ?: @"未打包运行";

    pinshot_ui_add_metadata_row(ic, 196.0, 34.0, 480.0, 88.0, @"标识符", bundleId, NO);
    pinshot_ui_add_divider(ic, 480.0, 162.0);
    pinshot_ui_add_metadata_row(ic, 162.0, 34.0, 480.0, 88.0, @"架构", @"Apple Silicon", NO);
    pinshot_ui_add_divider(ic, 480.0, 128.0);
    pinshot_ui_add_metadata_row(ic, 128.0, 34.0, 480.0, 88.0, @"系统版本", osVer, NO);
    pinshot_ui_add_divider(ic, 480.0, 94.0);
    pinshot_ui_add_metadata_row(ic, 94.0, 34.0, 480.0, 88.0, @"安装位置", bundlePath, YES);
    pinshot_ui_add_divider(ic, 480.0, 60.0);

    NSButton *copyButton = pinshot_ui_push_button(@"复制版本信息", NSMakeRect(16.0, 22.0, 126.0, 28.0),
                                                  self, @selector(copyVersionInfo:));
    [ic addSubview:copyButton];
    NSButton *revealButton = pinshot_ui_push_button(@"在 Finder 中显示", NSMakeRect(150.0, 22.0, 140.0, 28.0),
                                                    self, @selector(revealAppInFinder:));
    [ic addSubview:revealButton];
    [pane addSubview:metaCard];

    return pane;
}

- (NSToolbarItem *)toolbar:(NSToolbar *)toolbar
    itemForItemIdentifier:(NSToolbarItemIdentifier)itemIdentifier
willBeInsertedIntoToolbar:(BOOL)flag {
    (void)toolbar;
    (void)flag;
    NSString *label = nil;
    NSString *symbol = nil;
    NSString *fallback = nil;
    if ([itemIdentifier isEqualToString:@"general"]) {
        label = @"通用";
        symbol = @"gearshape";
        fallback = @"gearshape";
    } else if ([itemIdentifier isEqualToString:@"shortcuts"]) {
        label = @"快捷键";
        symbol = @"command";
        fallback = @"command";
    } else if ([itemIdentifier isEqualToString:@"capture"]) {
        label = @"截图与选区";
        symbol = @"viewfinder";
        fallback = @"viewfinder";
    } else if ([itemIdentifier isEqualToString:@"annotations"]) {
        label = @"标注默认";
        symbol = @"pencil.and.outline";
        fallback = @"pencil";
    } else if ([itemIdentifier isEqualToString:@"about"]) {
        label = @"关于";
        symbol = @"info.circle";
        fallback = @"info.circle";
    } else {
        return nil;
    }
    NSToolbarItem *item = [[NSToolbarItem alloc] initWithItemIdentifier:itemIdentifier];
    item.label = label;
    item.paletteLabel = label;
    item.toolTip = label;
    item.image = pinshot_ui_symbol_or(symbol, fallback);
    item.target = self;
    item.action = @selector(toolbarItemActivated:);
    return item;
}

- (NSArray<NSToolbarItemIdentifier> *)toolbarDefaultItemIdentifiers:(NSToolbar *)toolbar {
    (void)toolbar;
    return @[@"general", @"shortcuts", @"capture", @"annotations", @"about"];
}

- (NSArray<NSToolbarItemIdentifier> *)toolbarAllowedItemIdentifiers:(NSToolbar *)toolbar {
    (void)toolbar;
    return @[@"general", @"shortcuts", @"capture", @"annotations", @"about"];
}

- (NSArray<NSToolbarItemIdentifier> *)toolbarSelectableItemIdentifiers:(NSToolbar *)toolbar {
    (void)toolbar;
    return @[@"general", @"shortcuts", @"capture", @"annotations", @"about"];
}

- (void)toolbarItemActivated:(id)sender {
    NSString *identifier = nil;
    if ([sender isKindOfClass:[NSToolbarItem class]]) {
        identifier = ((NSToolbarItem *)sender).itemIdentifier;
    }
    if (identifier.length == 0) {
        identifier = self.toolbar.selectedItemIdentifier;
    }
    if (identifier.length > 0) {
        self.toolbar.selectedItemIdentifier = identifier;
        [self showPaneWithIdentifier:identifier];
    }
}

- (NSString *)paneTitleForIdentifier:(NSString *)identifier {
    if ([identifier isEqualToString:@"general"]) return @"通用";
    if ([identifier isEqualToString:@"shortcuts"]) return @"快捷键";
    if ([identifier isEqualToString:@"capture"]) return @"截图与选区";
    if ([identifier isEqualToString:@"annotations"]) return @"标注默认";
    if ([identifier isEqualToString:@"about"]) return @"关于";
    return @"Pinshot 偏好设置";
}

- (CGFloat)paneHeightForIdentifier:(NSString *)identifier {
    if ([identifier isEqualToString:@"general"]) return 416.0;
    if ([identifier isEqualToString:@"shortcuts"]) return 540.0;
    if ([identifier isEqualToString:@"capture"]) return 450.0;
    if ([identifier isEqualToString:@"annotations"]) return 460.0;
    if ([identifier isEqualToString:@"about"]) return 422.0;
    return 416.0;
}

- (void)resizeContentToSize:(NSSize)contentSize animated:(BOOL)animated {
    NSWindow *window = self.window;
    if (!window) {
        return;
    }
    NSRect oldFrame = window.frame;
    NSRect newFrame = [window frameRectForContentRect:NSMakeRect(0.0, 0.0, contentSize.width, contentSize.height)];
    newFrame.origin.x = oldFrame.origin.x;
    newFrame.origin.y = oldFrame.origin.y + oldFrame.size.height - newFrame.size.height;
    if (fabs(NSHeight(newFrame) - NSHeight(oldFrame)) < 0.5
        && fabs(NSWidth(newFrame) - NSWidth(oldFrame)) < 0.5) {
        return;
    }
    [window setFrame:newFrame display:YES animate:animated];
}

- (void)showPaneWithIdentifier:(NSString *)identifier {
    NSView *pane = self.panes[identifier];
    if (!pane || !self.paneContainer) {
        return;
    }
    CGFloat height = [self paneHeightForIdentifier:identifier];
    BOOL paneChanged = (pane != self.currentPane);
    if (paneChanged) {
        if (self.currentPane) {
            [self.currentPane removeFromSuperview];
        }
        pane.frame = NSMakeRect(0.0, 0.0, 520.0, height);
        pane.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        pane.alphaValue = 0.0;
        [self.paneContainer addSubview:pane];
        self.currentPane = pane;
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
            context.duration = 0.16;
            pane.animator.alphaValue = 1.0;
        } completionHandler:^{
            pane.alphaValue = 1.0;
        }];
    }
    self.window.title = [self paneTitleForIdentifier:identifier];
    [self resizeContentToSize:NSMakeSize(520.0, height)
                     animated:paneChanged && self.window.isVisible];
}

- (void)dealloc {
    if (_keyMonitor) {
        [NSEvent removeMonitor:_keyMonitor];
        _keyMonitor = nil;
    }
}

- (void)refreshLabels {
    if (self.recordingTarget == PINSHOT_UI_RECORD_CAPTURE) {
        self.captureButton.title = @"请按下快捷键… · Esc 取消";
        self.captureButton.recording = YES;
    } else {
        self.captureButton.title = pinshot_ui_format_spec(self.pendingCaptureSpec);
        self.captureButton.recording = NO;
    }
    if (self.recordingTarget == PINSHOT_UI_RECORD_CLIPBOARD) {
        self.clipboardButton.title = @"请按下快捷键… · Esc 取消";
        self.clipboardButton.recording = YES;
    } else {
        self.clipboardButton.title = pinshot_ui_format_spec(self.pendingClipboardSpec);
        self.clipboardButton.recording = NO;
    }
}

- (void)refreshMode {
    self.modeSegmented.selectedSegment = self.standalone != 0 ? 0 : 1;
    self.modeHintLabel.stringValue = self.standalone != 0
        ? @"在菜单栏常驻，并通过全局快捷键随时截图、贴图与标注。"
        : @"仅响应命令行 / Tinycast 请求，不在菜单栏常驻。";
}

- (void)refreshPermission {
    self.permissionBadge.granted = self.hasPerm != 0;
    NSString *bundlePath = [NSBundle mainBundle].bundlePath ?: @"";
    if (bundlePath.length == 0) {
        self.installPathLabel.stringValue = @"开发模式运行（未打包为 .app）";
    } else if (pinshot_ui_is_in_applications()) {
        self.installPathLabel.stringValue = [NSString stringWithFormat:@"安装位置：%@", bundlePath];
    } else {
        self.installPathLabel.stringValue = [NSString stringWithFormat:
            @"当前位置：%@（建议安装到 /Applications 以保持权限稳定）", bundlePath];
    }
}

- (void)refreshPrefsControls {
    int32_t bits = pinshot_ui_ensure_prefs_loaded();
    self.windowSnapSwitch.state = (bits & PINSHOT_UI_PREF_WINDOW_SNAP) != 0
        ? NSControlStateValueOn : NSControlStateValueOff;
    self.edgeSnapSwitch.state = (bits & PINSHOT_UI_PREF_EDGE_SNAP) != 0
        ? NSControlStateValueOn : NSControlStateValueOff;
    self.showSizeSwitch.state = (bits & PINSHOT_UI_PREF_SHOW_SIZE) != 0
        ? NSControlStateValueOn : NSControlStateValueOff;
    self.quickSaveSwitch.state = (bits & PINSHOT_UI_PREF_QUICK_SAVE) != 0
        ? NSControlStateValueOn : NSControlStateValueOff;

    NSInteger fs = (bits >> 4) & 3;
    if (fs > 2) fs = 0;
    self.fullscreenActionSegmented.selectedSegment = fs;

    NSInteger tool = (bits >> 8) & 15;
    if (tool > 10) tool = 0;
    [self.defaultToolPopup selectItemAtIndex:tool];

    NSInteger cmode = (bits >> 12) & 3;
    if (cmode > 2) cmode = 0;
    self.defaultCensorModeSegmented.selectedSegment = cmode;

    NSInteger clevel = (bits >> 14) & 3;
    if (clevel > 2) clevel = 1;
    self.defaultCensorLevelSegmented.selectedSegment = clevel;

    NSInteger ink = (bits >> 16) & 3;
    for (NSUInteger i = 0; i < self.inkButtons.count; i++) {
        self.inkButtons[i].selected = ((NSInteger)i == ink);
    }

    NSInteger line = (bits >> 18) & 3;
    if (line > 2) line = 0;
    self.defaultLineSegmented.selectedSegment = pinshot_ui_size_pref_to_segment((int32_t)line);

    NSInteger font = (bits >> 20) & 3;
    if (font > 2) font = 0;
    self.defaultFontSegmented.selectedSegment = pinshot_ui_size_pref_to_segment((int32_t)font);

    NSString *saveDir = pinshot_ui_save_dir();
    self.saveDirLabel.stringValue = saveDir;
    self.saveDirLabel.toolTip = saveDir;
}

- (void)applyPrefsBits:(int32_t)bits {
    g_prefs_bits = bits;
    [NSUserDefaults.standardUserDefaults setInteger:bits forKey:kPinshotPrefsKey];
    [self refreshPrefsControls];
    pinshot_ui_rebuild_tray_menu();
    pinshot_ui_event_push(PINSHOT_UI_EVENT_PREFS_CHANGED);
}

- (void)prefsControlChanged:(id)sender {
    (void)sender;
    int32_t bits = PINSHOT_UI_PREFS_VALID;
    if (self.windowSnapSwitch.state == NSControlStateValueOn) bits |= PINSHOT_UI_PREF_WINDOW_SNAP;
    if (self.edgeSnapSwitch.state == NSControlStateValueOn) bits |= PINSHOT_UI_PREF_EDGE_SNAP;
    if (self.showSizeSwitch.state == NSControlStateValueOn) bits |= PINSHOT_UI_PREF_SHOW_SIZE;
    if (self.quickSaveSwitch.state == NSControlStateValueOn) bits |= PINSHOT_UI_PREF_QUICK_SAVE;

    int32_t fs = (int32_t)self.fullscreenActionSegmented.selectedSegment;
    int32_t tool = (int32_t)self.defaultToolPopup.indexOfSelectedItem;
    int32_t cmode = (int32_t)self.defaultCensorModeSegmented.selectedSegment;
    int32_t clevel = (int32_t)self.defaultCensorLevelSegmented.selectedSegment;
    NSInteger ink = -1;
    for (NSUInteger i = 0; i < self.inkButtons.count; i++) {
        if (self.inkButtons[i].selected) {
            ink = (NSInteger)i;
            break;
        }
    }
    int32_t line = pinshot_ui_segment_to_size_pref(self.defaultLineSegmented.selectedSegment);
    int32_t font = pinshot_ui_segment_to_size_pref(self.defaultFontSegmented.selectedSegment);

    if (fs < 0 || fs > 2) fs = 0;
    if (tool < 0 || tool > 10) tool = 0;
    if (cmode < 0 || cmode > 2) cmode = 0;
    if (clevel < 0 || clevel > 2) clevel = 1;
    if (ink < 0 || ink > 3) ink = 0;

    bits |= (fs << 4) | (tool << 8) | (cmode << 12) | (clevel << 14)
         | ((int32_t)ink << 16) | (line << 18) | (font << 20);
    [self applyPrefsBits:bits];
}

- (void)swatchClicked:(id)sender {
    NSButton *button = (NSButton *)sender;
    NSInteger selected = button.tag;
    for (NSUInteger i = 0; i < self.inkButtons.count; i++) {
        self.inkButtons[i].selected = ((NSInteger)i == selected);
    }
    [self prefsControlChanged:sender];
}

- (void)resetAnnotationPrefs:(id)sender {
    (void)sender;
    int32_t bits = pinshot_ui_ensure_prefs_loaded();
    int32_t preserved = bits & 0x0F;
    int32_t fs = (bits >> 4) & 3;
    if (fs > 2) fs = 0;
    bits = PINSHOT_UI_PREFS_VALID | preserved | (fs << 4) | (1 << 14);
    [self applyPrefsBits:bits];
    pinshot_ui_toast(PINSHOT_UI_TOAST_PREFS_SAVED);
}

- (void)chooseSaveDir:(id)sender {
    (void)sender;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = NO;
    panel.canChooseDirectories = YES;
    panel.canCreateDirectories = YES;
    panel.allowsMultipleSelection = NO;
    panel.prompt = @"选择目录";
    panel.directoryURL = [NSURL fileURLWithPath:pinshot_ui_save_dir() isDirectory:YES];
    if ([panel runModal] == NSModalResponseOK && panel.URL.path.length > 0) {
        [NSUserDefaults.standardUserDefaults setObject:panel.URL.path forKey:kPinshotSaveDirKey];
        self.saveDirLabel.stringValue = panel.URL.path;
        self.saveDirLabel.toolTip = panel.URL.path;
        pinshot_ui_event_push(PINSHOT_UI_EVENT_PREFS_CHANGED);
    }
}

- (void)openSaveDir:(id)sender {
    (void)sender;
    pinshot_ui_open_save_dir();
}

- (void)revealAppInFinder:(id)sender {
    (void)sender;
    pinshot_ui_reveal_app_in_finder();
}

- (void)relaunchApp:(id)sender {
    (void)sender;
    pinshot_ui_event_push(PINSHOT_UI_EVENT_RELAUNCH);
}

- (void)copyVersionInfo:(id)sender {
    (void)sender;
    pinshot_ui_copy_version_info();
}

- (void)refreshAutoLaunch {
    self.autoLaunchStatusLabel.textColor = [NSColor secondaryLabelColor];
    if (@available(macOS 13.0, *)) {
        SMAppServiceStatus status = SMAppService.mainAppService.status;
        if (status == SMAppServiceStatusEnabled) {
            self.autoLaunchSwitch.state = NSControlStateValueOn;
            self.autoLaunchStatusLabel.stringValue = @"已注册为登录项";
        } else if (status == SMAppServiceStatusRequiresApproval) {
            self.autoLaunchSwitch.state = NSControlStateValueOn;
            self.autoLaunchStatusLabel.stringValue = @"请在系统设置中批准";
            self.autoLaunchStatusLabel.textColor = [NSColor systemOrangeColor];
        } else {
            self.autoLaunchSwitch.state = NSControlStateValueOff;
            self.autoLaunchStatusLabel.stringValue = @"登录后自动在菜单栏启动 Pinshot";
        }
    } else {
        self.autoLaunchSwitch.state = NSControlStateValueOff;
        self.autoLaunchSwitch.enabled = NO;
        self.autoLaunchStatusLabel.stringValue = @"需要 macOS 13 或更新版本";
        self.autoLaunchStatusLabel.textColor = [NSColor systemRedColor];
    }
}

- (void)updateErrorLabel:(int32_t)code {
    NSString *text = @"";
    if (code == 1) {
        text = @"快捷键组合无效";
    } else if (code == 2) {
        text = @"两个快捷键不能相同";
    } else if (code == 3) {
        text = @"快捷键与其他应用冲突，请更换组合";
    } else if (code == 4) {
        text = @"快捷键注册失败";
    } else if (code != 0) {
        text = @"快捷键设置失败";
    }
    self.errorLabel.stringValue = text;
    [self.errorLabel setHidden:(text.length == 0)];
}

- (void)stopRecording {
    if (self.keyMonitor) {
        [NSEvent removeMonitor:self.keyMonitor];
        self.keyMonitor = nil;
    }
    self.recordingTarget = 0;
    [self refreshLabels];
}

- (void)beginRecordingForTarget:(int32_t)target {
    if (self.keyMonitor) {
        [NSEvent removeMonitor:self.keyMonitor];
        self.keyMonitor = nil;
    }
    [self updateErrorLabel:0];
    self.recordingTarget = target;
    __weak PinshotSettingsController *weakSelf = self;
    self.keyMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown
                                                           handler:^NSEvent *(NSEvent *event) {
        PinshotSettingsController *strongSelf = weakSelf;
        if (!strongSelf) {
            return event;
        }
        return [strongSelf handleKeyEvent:event];
    }];
    [self refreshLabels];
}

- (NSEvent *)handleKeyEvent:(NSEvent *)event {
    if (self.recordingTarget == 0) {
        return event;
    }
    if (event.keyCode == PINSHOT_UI_KEY_ESCAPE) {
        [self updateErrorLabel:0];
        [self stopRecording];
        return nil;
    }
    NSEventModifierFlags flags = event.modifierFlags
        & (NSEventModifierFlagCommand | NSEventModifierFlagShift
           | NSEventModifierFlagOption | NSEventModifierFlagControl);
    int32_t mods = 0;
    if (flags & NSEventModifierFlagCommand) mods |= PINSHOT_UI_MOD_CMD;
    if (flags & NSEventModifierFlagShift) mods |= PINSHOT_UI_MOD_SHIFT;
    if (flags & NSEventModifierFlagOption) mods |= PINSHOT_UI_MOD_OPT;
    if (flags & NSEventModifierFlagControl) mods |= PINSHOT_UI_MOD_CTRL;
    int32_t keyCode = (int32_t)event.keyCode;
    if (keyCode < 0 || keyCode > 127) {
        return nil;
    }
    BOOL bareFunctionKey = (mods == 0 && pinshot_ui_is_function_key(keyCode));
    BOOL hasPrimaryModifier = (mods & (PINSHOT_UI_MOD_CMD | PINSHOT_UI_MOD_OPT
                                       | PINSHOT_UI_MOD_CTRL)) != 0;
    if (!bareFunctionKey && !hasPrimaryModifier) {
        self.errorLabel.stringValue = @"请配合 ⌘ / ⌥ / ⌃ 使用，或直接按 F1–F12";
        [self.errorLabel setHidden:NO];
        return nil;
    }
    int32_t spec = PINSHOT_UI_SPEC_VALID | mods | keyCode;
    if (self.recordingTarget == PINSHOT_UI_RECORD_CAPTURE) {
        self.pendingCaptureSpec = spec;
    } else {
        self.pendingClipboardSpec = spec;
    }
    g_pending_capture_spec = self.pendingCaptureSpec;
    g_pending_clipboard_spec = self.pendingClipboardSpec;
    [self stopRecording];
    pinshot_ui_event_push(PINSHOT_UI_EVENT_APPLY_HOTKEYS);
    return nil;
}

- (void)recordCapture:(id)sender {
    (void)sender;
    if (self.recordingTarget == PINSHOT_UI_RECORD_CAPTURE) {
        [self stopRecording];
        return;
    }
    [self beginRecordingForTarget:PINSHOT_UI_RECORD_CAPTURE];
}

- (void)recordClipboard:(id)sender {
    (void)sender;
    if (self.recordingTarget == PINSHOT_UI_RECORD_CLIPBOARD) {
        [self stopRecording];
        return;
    }
    [self beginRecordingForTarget:PINSHOT_UI_RECORD_CLIPBOARD];
}

- (void)restoreDefaults:(id)sender {
    (void)sender;
    if (self.keyMonitor) {
        [NSEvent removeMonitor:self.keyMonitor];
        self.keyMonitor = nil;
    }
    self.recordingTarget = 0;
    self.pendingCaptureSpec = PINSHOT_UI_DEFAULT_CAPTURE_SPEC;
    self.pendingClipboardSpec = PINSHOT_UI_DEFAULT_CLIPBOARD_SPEC;
    g_pending_capture_spec = self.pendingCaptureSpec;
    g_pending_clipboard_spec = self.pendingClipboardSpec;
    [self updateErrorLabel:0];
    [self refreshLabels];
    pinshot_ui_event_push(PINSHOT_UI_EVENT_APPLY_HOTKEYS);
}

- (void)modeChanged:(id)sender {
    (void)sender;
    int32_t wanted = self.modeSegmented.selectedSegment == 0 ? 1 : 0;
    if (wanted == self.standalone) {
        [self refreshMode];
        return;
    }
    self.standalone = wanted;
    [self refreshMode];
    pinshot_ui_event_push(wanted != 0 ? PINSHOT_UI_EVENT_SWITCH_STANDALONE
                                      : PINSHOT_UI_EVENT_SWITCH_COMMAND);
}

- (void)openScreenRecordingSettings:(id)sender {
    (void)sender;
    pinshot_ui_open_screen_recording_settings();
}

- (void)autoLaunchChanged:(id)sender {
    NSSwitch *toggle = (NSSwitch *)sender;
    BOOL wanted = toggle.state == NSControlStateValueOn;
    self.autoLaunchStatusLabel.textColor = [NSColor secondaryLabelColor];
    if (@available(macOS 13.0, *)) {
        NSError *error = nil;
        SMAppService *service = SMAppService.mainAppService;
        BOOL ok = wanted ? [service registerAndReturnError:&error]
                         : [service unregisterAndReturnError:&error];
        if (!ok) {
            toggle.state = wanted ? NSControlStateValueOff : NSControlStateValueOn;
            NSString *detail = (error.localizedDescription.length > 0)
                ? error.localizedDescription
                : @"请稍后重试";
            self.autoLaunchStatusLabel.stringValue = [NSString stringWithFormat:@"设置失败：%@", detail];
            self.autoLaunchStatusLabel.textColor = [NSColor systemRedColor];
            self.autoLaunchStatusLabel.toolTip = detail;
            return;
        }
        if (service.status == SMAppServiceStatusRequiresApproval) {
            self.autoLaunchStatusLabel.stringValue = @"请在系统设置中批准";
            self.autoLaunchStatusLabel.textColor = [NSColor systemOrangeColor];
        } else if (wanted) {
            self.autoLaunchStatusLabel.stringValue = @"已注册为登录项";
        } else {
            self.autoLaunchStatusLabel.stringValue = @"登录后自动在菜单栏启动 Pinshot";
        }
        self.autoLaunchStatusLabel.toolTip = nil;
    } else {
        toggle.state = wanted ? NSControlStateValueOff : NSControlStateValueOn;
        toggle.enabled = NO;
        self.autoLaunchStatusLabel.stringValue = @"需要 macOS 13 或更新版本";
        self.autoLaunchStatusLabel.textColor = [NSColor systemRedColor];
    }
}

- (void)syncWithCaptureSpec:(int32_t)capture
                clipboardSpec:(int32_t)clipboard
                   standalone:(int32_t)standalone
                      hasPerm:(int32_t)hasPerm {
    self.activeCaptureSpec = capture;
    self.activeClipboardSpec = clipboard;
    self.standalone = standalone;
    self.hasPerm = hasPerm;
    if (self.recordingTarget == 0) {
        self.pendingCaptureSpec = capture;
        self.pendingClipboardSpec = clipboard;
    } else {
        if (self.recordingTarget != PINSHOT_UI_RECORD_CAPTURE) {
            self.pendingCaptureSpec = capture;
        }
        if (self.recordingTarget != PINSHOT_UI_RECORD_CLIPBOARD) {
            self.pendingClipboardSpec = clipboard;
        }
    }
    [self refreshLabels];
    [self refreshMode];
    [self refreshPermission];
    [self refreshPrefsControls];
}

- (void)windowDidBecomeKey:(NSNotification *)notification {
    (void)notification;
    self.hasPerm = CGPreflightScreenCaptureAccess() ? 1 : 0;
    g_has_perm = self.hasPerm;
    [self refreshPermission];
    [self refreshAutoLaunch];
    [self refreshPrefsControls];
    pinshot_ui_rebuild_tray_menu();
}

- (void)windowDidResignKey:(NSNotification *)notification {
    (void)notification;
    if (self.keyMonitor || self.recordingTarget != 0) {
        [self stopRecording];
    }
}

- (void)present {
    pinshot_ui_enter_regular_mode();
    [self.window center];
    self.window.collectionBehavior = self.window.collectionBehavior
        | NSWindowCollectionBehaviorMoveToActiveSpace;
    pinshot_ui_activate_app_strong();
    [self.window deminiaturize:nil];
    [self.window makeKeyAndOrderFront:nil];
    [self.window orderFrontRegardless];
}

- (void)setSettingsErrorCode:(int32_t)code {
    if (code == 0) {
        self.activeCaptureSpec = self.pendingCaptureSpec;
        self.activeClipboardSpec = self.pendingClipboardSpec;
        g_tray_capture_spec = self.activeCaptureSpec;
        g_tray_clipboard_spec = self.activeClipboardSpec;
        if (NSApp.mainMenu) {
            pinshot_ui_install_main_menu();
        }
    } else {
        self.pendingCaptureSpec = self.activeCaptureSpec;
        self.pendingClipboardSpec = self.activeClipboardSpec;
    }
    if (self.keyMonitor) {
        [NSEvent removeMonitor:self.keyMonitor];
        self.keyMonitor = nil;
    }
    self.recordingTarget = 0;
    [self updateErrorLabel:code];
    [self refreshLabels];
    if (code != 0) {
        self.toolbar.selectedItemIdentifier = @"shortcuts";
        [self showPaneWithIdentifier:@"shortcuts"];
    }
}

- (void)closeFromNative {
    if (self.keyMonitor) {
        [NSEvent removeMonitor:self.keyMonitor];
        self.keyMonitor = nil;
    }
    NSWindow *window = self.window;
    if (window) {
        if (window.delegate == self) {
            [window close];
        } else {
            [window orderOut:nil];
        }
    }
    if (g_settings == self) {
        PinshotSettingsController *keepAlive = self;
        (void)keepAlive;
        g_settings = nil;
    }
    pinshot_ui_sync_activation_policy();
}

- (void)windowWillClose:(NSNotification *)notification {
    (void)notification;
    if (self.keyMonitor) {
        [NSEvent removeMonitor:self.keyMonitor];
        self.keyMonitor = nil;
    }
    self.window.delegate = nil;
    if (g_settings == self) {
        PinshotSettingsController *keepAlive = self;
        (void)keepAlive;
        g_settings = nil;
    }
    pinshot_ui_sync_activation_policy();
    pinshot_ui_post_wakeup();
}
@end

@interface PinshotAboutWindow : NSWindow
@end

@implementation PinshotAboutWindow
- (void)cancelOperation:(id)sender {
    (void)sender;
    [self performClose:nil];
}
@end

@interface PinshotAboutController : NSObject <NSWindowDelegate>
@property (nonatomic, strong) NSWindow *window;
- (void)present;
- (void)closeFromNative;
@end

@implementation PinshotAboutController

- (instancetype)init {
    self = [super init];
    if (!self) {
        return nil;
    }
    NSRect contentRect = NSMakeRect(0.0, 0.0, 360.0, 452.0);
    PinshotAboutWindow *window = [[PinshotAboutWindow alloc] initWithContentRect:contentRect
                                                                       styleMask:(NSWindowStyleMaskTitled
                                                                                  | NSWindowStyleMaskClosable)
                                                                         backing:NSBackingStoreBuffered
                                                                           defer:NO];
    window.title = @"关于 Pinshot";
    window.releasedWhenClosed = NO;
    window.delegate = self;
    window.tabbingMode = NSWindowTabbingModeDisallowed;
    window.contentMinSize = contentRect.size;
    window.contentMaxSize = contentRect.size;
    _window = window;

    NSView *content = window.contentView;
    if (!content) {
        return nil;
    }

    NSBox *heroCard = pinshot_ui_card(NSMakeRect(20.0, 252.0, 320.0, 180.0));
    NSView *hc = heroCard.contentView;
    [hc addSubview:pinshot_ui_app_icon_view(NSMakeRect(128.0, 100.0, 64.0, 64.0))];

    NSTextField *titleLabel = [NSTextField labelWithString:@"Pinshot"];
    titleLabel.frame = NSMakeRect(20.0, 68.0, 280.0, 24.0);
    titleLabel.alignment = NSTextAlignmentCenter;
    titleLabel.font = [NSFont systemFontOfSize:20.0 weight:NSFontWeightSemibold];
    titleLabel.textColor = [NSColor labelColor];
    [hc addSubview:titleLabel];

    NSString *versionText = pinshot_ui_version_pill_text();
    PinshotCapsuleLabelView *versionPill = pinshot_ui_version_pill(versionText, 0.0, 38.0);
    NSRect pillFrame = versionPill.frame;
    pillFrame.origin.x = round((320.0 - NSWidth(pillFrame)) / 2.0);
    versionPill.frame = pillFrame;
    [hc addSubview:versionPill];

    NSTextField *taglineLabel = [NSTextField labelWithString:@"轻量原生截图、标注与贴图工具"];
    taglineLabel.frame = NSMakeRect(20.0, 14.0, 280.0, 16.0);
    taglineLabel.alignment = NSTextAlignmentCenter;
    taglineLabel.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightRegular];
    taglineLabel.textColor = [NSColor secondaryLabelColor];
    taglineLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [hc addSubview:taglineLabel];
    [content addSubview:heroCard];

    NSBox *metaCard = pinshot_ui_card(NSMakeRect(20.0, 20.0, 320.0, 216.0));
    NSView *ic = metaCard.contentView;
    [ic addSubview:pinshot_ui_section_label(@"应用与环境", NSMakeRect(16.0, 184.0, 200.0, 18.0))];

    NSString *bundleId = [NSBundle mainBundle].bundleIdentifier ?: @"local.pinshot";
    NSString *osVer = [NSProcessInfo processInfo].operatingSystemVersionString ?: @"macOS";
    NSString *bundlePath = [NSBundle mainBundle].bundlePath ?: @"未打包运行";

    pinshot_ui_add_metadata_row(ic, 176.0, 32.0, 320.0, 68.0, @"标识符", bundleId, NO);
    pinshot_ui_add_divider(ic, 320.0, 144.0);
    pinshot_ui_add_metadata_row(ic, 144.0, 32.0, 320.0, 68.0, @"架构", @"Apple Silicon", NO);
    pinshot_ui_add_divider(ic, 320.0, 112.0);
    pinshot_ui_add_metadata_row(ic, 112.0, 32.0, 320.0, 68.0, @"系统版本", osVer, NO);
    pinshot_ui_add_divider(ic, 320.0, 80.0);
    pinshot_ui_add_metadata_row(ic, 80.0, 32.0, 320.0, 68.0, @"安装位置", bundlePath, YES);
    pinshot_ui_add_divider(ic, 320.0, 48.0);

    NSButton *copyButton = pinshot_ui_push_button(@"复制版本信息", NSMakeRect(16.0, 17.0, 138.0, 26.0),
                                                  self, @selector(copyVersionInfo:));
    [ic addSubview:copyButton];
    NSButton *settingsButton = pinshot_ui_push_button(@"偏好设置…", NSMakeRect(166.0, 17.0, 138.0, 26.0),
                                                      self, @selector(openSettings:));
    [ic addSubview:settingsButton];
    [content addSubview:metaCard];

    return self;
}

- (void)copyVersionInfo:(id)sender {
    (void)sender;
    pinshot_ui_copy_version_info();
}

- (void)openSettings:(id)sender {
    (void)sender;
    pinshot_ui_event_push(PINSHOT_UI_EVENT_OPEN_SETTINGS);
}

- (void)present {
    pinshot_ui_enter_regular_mode();
    [self.window center];
    self.window.collectionBehavior = self.window.collectionBehavior
        | NSWindowCollectionBehaviorMoveToActiveSpace;
    pinshot_ui_activate_app_strong();
    [self.window deminiaturize:nil];
    [self.window makeKeyAndOrderFront:nil];
    [self.window orderFrontRegardless];
}

- (void)closeFromNative {
    NSWindow *window = self.window;
    if (window) {
        if (window.delegate == self) {
            [window close];
        } else {
            [window orderOut:nil];
        }
    }
    if (g_about == self) {
        PinshotAboutController *keepAlive = self;
        (void)keepAlive;
        g_about = nil;
    }
    pinshot_ui_sync_activation_policy();
}

- (void)windowWillClose:(NSNotification *)notification {
    (void)notification;
    self.window.delegate = nil;
    if (g_about == self) {
        PinshotAboutController *keepAlive = self;
        (void)keepAlive;
        g_about = nil;
    }
    pinshot_ui_sync_activation_policy();
    pinshot_ui_post_wakeup();
}
@end

static BOOL pinshot_ui_has_foreground_window(void) {
    BOOL settingsOpen = (g_settings != nil && g_settings.window != nil && g_settings.window.visible);
    BOOL aboutOpen = (g_about != nil && g_about.window != nil && g_about.window.visible);
    return settingsOpen || aboutOpen;
}

static void pinshot_ui_enter_regular_mode(void) {
    NSApplication *app = [NSApplication sharedApplication];
    if (!app) {
        return;
    }
    pinshot_ui_install_main_menu();
    if ([app activationPolicy] != NSApplicationActivationPolicyRegular) {
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
    }
}

static void pinshot_ui_sync_activation_policy(void) {
    NSApplication *app = [NSApplication sharedApplication];
    if (!app) {
        return;
    }
    if (pinshot_ui_has_foreground_window()) {
        pinshot_ui_install_main_menu();
        if ([app activationPolicy] != NSApplicationActivationPolicyRegular) {
            [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        }
    } else {
        if ([app activationPolicy] != NSApplicationActivationPolicyAccessory) {
            [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        }
    }
}

int32_t pinshot_ui_settings_is_open(void) {
    return pinshot_ui_has_foreground_window() ? 1 : 0;
}

void pinshot_ui_tray_sync(int32_t capture_spec, int32_t clipboard_spec, int32_t standalone, int32_t has_perm) {
    @autoreleasepool {
        g_tray_capture_spec = capture_spec;
        g_tray_clipboard_spec = clipboard_spec;
        g_standalone = standalone;
        g_has_perm = has_perm;
        pinshot_ui_sync_activation_policy();
        if (!g_status_item) {
            g_status_item = [[NSStatusBar systemStatusBar] statusItemWithLength:NSSquareStatusItemLength];
            if (g_status_item) {
                g_status_item.button.image = pinshot_ui_tray_image();
                g_status_item.button.imagePosition = NSImageOnly;
                g_status_item.button.toolTip = @"Pinshot";
                [g_status_item.button setAccessibilityLabel:@"Pinshot"];
                g_status_item.visible = YES;
            }
        }
        pinshot_ui_rebuild_tray_menu();
        if (g_settings) {
            [g_settings syncWithCaptureSpec:capture_spec
                              clipboardSpec:clipboard_spec
                                 standalone:standalone
                                    hasPerm:has_perm];
            g_pending_capture_spec = g_settings.pendingCaptureSpec;
            g_pending_clipboard_spec = g_settings.pendingClipboardSpec;
        } else {
            g_pending_capture_spec = capture_spec;
            g_pending_clipboard_spec = clipboard_spec;
        }
    }
}

void pinshot_ui_tray_hide(void) {
    @autoreleasepool {
        g_tray_menu_open = NO;
        if (g_status_item) {
            g_status_item.menu = nil;
            [[NSStatusBar systemStatusBar] removeStatusItem:g_status_item];
            g_status_item = nil;
        }
        if (!pinshot_ui_has_foreground_window()) {
            g_menu_target = nil;
        }
    }
}

int32_t pinshot_ui_poll(void) {
    @autoreleasepool {
        if (g_event_count == 0u) {
            return PINSHOT_UI_EVENT_NONE;
        }
        int32_t code = g_events[g_event_head];
        g_event_head = (g_event_head + 1u) % PINSHOT_UI_EVENT_CAPACITY;
        g_event_count -= 1u;
        return code;
    }
}

int32_t pinshot_ui_pending_capture_spec(void) {
    return g_pending_capture_spec;
}

int32_t pinshot_ui_pending_clipboard_spec(void) {
    return g_pending_clipboard_spec;
}

void pinshot_ui_settings_open(int32_t capture_spec, int32_t clipboard_spec, int32_t standalone, int32_t has_perm) {
    @autoreleasepool {
        g_tray_capture_spec = capture_spec;
        g_tray_clipboard_spec = clipboard_spec;
        g_pending_capture_spec = capture_spec;
        g_pending_clipboard_spec = clipboard_spec;
        if (!g_settings) {
            g_settings = [[PinshotSettingsController alloc] initWithCaptureSpec:capture_spec
                                                                   clipboardSpec:clipboard_spec
                                                                      standalone:standalone
                                                                         hasPerm:has_perm];
        } else {
            [g_settings syncWithCaptureSpec:capture_spec
                              clipboardSpec:clipboard_spec
                                 standalone:standalone
                                    hasPerm:has_perm];
        }
        if (g_settings) {
            g_pending_capture_spec = g_settings.pendingCaptureSpec;
            g_pending_clipboard_spec = g_settings.pendingClipboardSpec;
            [g_settings present];
        }
    }
}

void pinshot_ui_settings_set_error(int32_t code) {
    @autoreleasepool {
        if (g_settings) {
            [g_settings setSettingsErrorCode:code];
            g_pending_capture_spec = g_settings.pendingCaptureSpec;
            g_pending_clipboard_spec = g_settings.pendingClipboardSpec;
        }
    }
}

void pinshot_ui_settings_close(void) {
    @autoreleasepool {
        if (g_settings) {
            [g_settings closeFromNative];
        }
        if (g_about) {
            [g_about closeFromNative];
        }
        pinshot_ui_sync_activation_policy();
    }
}

void pinshot_ui_about_open(void) {
    @autoreleasepool {
        if (!g_about) {
            g_about = [[PinshotAboutController alloc] init];
        }
        if (g_about) {
            [g_about present];
        }
    }
}

void pinshot_ui_toast(int32_t kind) {
    @autoreleasepool {
        NSString *message = pinshot_ui_toast_message(kind);
        if (message.length == 0) {
            return;
        }
        if (g_toast_timer) {
            [g_toast_timer invalidate];
            g_toast_timer = nil;
        }
        if (g_toast_panel) {
            [g_toast_panel orderOut:nil];
            [g_toast_panel close];
            g_toast_panel = nil;
        }

        NSDictionary<NSAttributedStringKey, id> *attributes = pinshot_ui_toast_text_attributes();
        NSSize textSize = [message sizeWithAttributes:attributes];
        CGFloat width = ceil(textSize.width) + 16.0 + 18.0 + 8.0 + 16.0;
        if (width < 132.0) {
            width = 132.0;
        }
        CGFloat height = 40.0;

        NSRect frame = NSMakeRect(0.0, 0.0, width, height);
        NSPanel *panel = [[NSPanel alloc] initWithContentRect:frame
                                                    styleMask:(NSWindowStyleMaskBorderless
                                                               | NSWindowStyleMaskNonactivatingPanel)
                                                      backing:NSBackingStoreBuffered
                                                        defer:NO];
        panel.opaque = NO;
        panel.backgroundColor = [NSColor clearColor];
        panel.hasShadow = YES;
        panel.ignoresMouseEvents = YES;
        panel.level = NSStatusWindowLevel;
        panel.releasedWhenClosed = NO;
        panel.becomesKeyOnlyIfNeeded = YES;
        panel.hidesOnDeactivate = NO;
        panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces
            | NSWindowCollectionBehaviorFullScreenAuxiliary
            | NSWindowCollectionBehaviorTransient;
        PinshotToastView *view = [[PinshotToastView alloc] initWithFrame:NSMakeRect(0.0, 0.0, width, height)
                                                                 message:message
                                                                    kind:kind];
        panel.contentView = view;

        NSScreen *screen = pinshot_ui_screen_under_mouse();
        if (screen) {
            NSRect visible = screen.visibleFrame;
            CGFloat x = NSMidX(visible) - width / 2.0;
            CGFloat y = NSMinY(visible) + NSHeight(visible) * 0.16;
            [panel setFrameOrigin:NSMakePoint(round(x), round(y))];
        } else {
            [panel center];
        }
        [panel orderFrontRegardless];
        g_toast_panel = panel;

        __weak NSPanel *weakPanel = panel;
        g_toast_timer = [NSTimer scheduledTimerWithTimeInterval:PINSHOT_UI_TOAST_LIFETIME
                                                         repeats:NO
                                                           block:^(NSTimer *timer) {
            (void)timer;
            NSPanel *strongPanel = weakPanel;
            if (!strongPanel || g_toast_panel != strongPanel) {
                return;
            }
            g_toast_timer = nil;
            if (g_toast_panel == strongPanel) {
                [strongPanel orderOut:nil];
                [strongPanel close];
                g_toast_panel = nil;
            }
        }];
    }
}

int32_t pinshot_ui_has_screen_permission(void) {
    return CGPreflightScreenCaptureAccess() ? 1 : 0;
}

void pinshot_ui_prompt_screen_permission(void) {
    @autoreleasepool {
        if (!CGPreflightScreenCaptureAccess()) {
            (void)CGRequestScreenCaptureAccess();
        }
        pinshot_ui_activate_app_strong();
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"需要屏幕录制权限";
        NSString *locationHint = pinshot_ui_is_in_applications()
            ? @"如果在系统设置列表中未看到 Pinshot，可点击「在 Finder 中显示」后直接将 Pinshot.app 拖入列表。开启开关后请点击「重启 Pinshot」立即生效。"
            : @"当前应用不在 /Applications 中。可点击「在 Finder 中显示」将 Pinshot.app 拖入系统设置的屏幕录制列表（或先运行 scripts/install.sh 安装到应用程序），开启后点击「重启 Pinshot」生效。";
        alert.informativeText = [NSString stringWithFormat:
            @"Pinshot 需要“屏幕录制”权限才能截取屏幕。\n\n%@", locationHint];
        alert.alertStyle = NSAlertStyleInformational;
        [alert addButtonWithTitle:@"打开系统设置"];
        [alert addButtonWithTitle:@"在 Finder 中显示"];
        [alert addButtonWithTitle:@"重启 Pinshot"];
        [alert addButtonWithTitle:@"稍后"];
        NSModalResponse resp = [alert runModal];
        if (resp == NSAlertFirstButtonReturn) {
            pinshot_ui_open_screen_recording_settings();
        } else if (resp == NSAlertSecondButtonReturn) {
            pinshot_ui_reveal_app_in_finder();
        } else if (resp == NSAlertThirdButtonReturn) {
            pinshot_ui_event_push(PINSHOT_UI_EVENT_RELAUNCH);
        }
    }
}

int32_t pinshot_ui_prefs_load(void) {
    @autoreleasepool {
        NSInteger saved = [NSUserDefaults.standardUserDefaults integerForKey:kPinshotPrefsKey];
        if (((int32_t)saved & PINSHOT_UI_PREFS_VALID) != 0) {
            g_prefs_bits = (int32_t)saved;
        }
        return (int32_t)saved;
    }
}

void pinshot_ui_prefs_save(int32_t bits) {
    @autoreleasepool {
        if ((bits & PINSHOT_UI_PREFS_VALID) == 0) {
            bits = PINSHOT_UI_DEFAULT_PREFS;
        }
        g_prefs_bits = bits;
        [NSUserDefaults.standardUserDefaults setInteger:bits forKey:kPinshotPrefsKey];
        pinshot_ui_rebuild_tray_menu();
        if (g_settings) {
            [g_settings refreshPrefsControls];
        }
    }
}

void pinshot_ui_relaunch(void) {
    @autoreleasepool {
        NSString *bundlePath = [NSBundle mainBundle].bundlePath;
        if (bundlePath.length == 0 || ![bundlePath hasSuffix:@".app"]) {
            return;
        }
        NSString *script = [NSString stringWithFormat:
            @"pid=%d; i=0; while kill -0 \"$pid\" 2>/dev/null && [ \"$i\" -lt 100 ]; do sleep 0.05; i=$((i + 1)); done; /usr/bin/open -n \"$1\"",
            (int)getpid()];
        NSTask *task = [[NSTask alloc] init];
        task.executableURL = [NSURL fileURLWithPath:@"/bin/sh"];
        task.arguments = @[@"-c", script, @"_", bundlePath];
        NSError *error = nil;
        if (![task launchAndReturnError:&error]) {
            NSLog(@"Pinshot relaunch failed: %@", error.localizedDescription);
        }
    }
}

void pinshot_ui_open_save_dir(void) {
    @autoreleasepool {
        NSString *dir = pinshot_ui_save_dir();
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:dir]) {
            (void)[fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        }
        NSURL *url = [NSURL fileURLWithPath:dir isDirectory:YES];
        [[NSWorkspace sharedWorkspace] openURL:url];
    }
}

// Publish only complete PNGs. A concurrent save can claim a name between
// checking and writing, so let the filesystem decide each collision.
static BOOL pinshot_ui_save_unique(NSString *dir, NSString *stamp, const uint8_t *bytes, size_t len) {
    NSString *pattern = [dir stringByAppendingPathComponent:@".pinshot-XXXXXX"];
    char *tmp = strdup(pattern.fileSystemRepresentation);
    if (!tmp) return NO;
    int fd = mkstemp(tmp);
    if (fd < 0) {
        free(tmp);
        return NO;
    }
    size_t written = 0;
    while (written < len) {
        ssize_t n = write(fd, bytes + written, len - written);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) break;
        written += (size_t)n;
    }
    BOOL saved = NO;
    if (close(fd) == 0 && written == len) {
        for (int idx = 1; idx <= 1000; idx++) {
            NSString *name = idx == 1 ? [NSString stringWithFormat:@"Pinshot-%@.png", stamp]
                                      : [NSString stringWithFormat:@"Pinshot-%@-%d.png", stamp, idx];
            NSString *path = [dir stringByAppendingPathComponent:name];
            if (renamex_np(tmp, path.fileSystemRepresentation, RENAME_EXCL) == 0) {
                saved = YES;
                break;
            }
            if (errno != EEXIST) break;
        }
    }
    if (!saved) unlink(tmp);
    free(tmp);
    return saved;
}

int32_t pinshot_ui_quick_save_png(const uint8_t *bytes, uint64_t len) {
    @autoreleasepool {
        if (!bytes || len == 0u || len > (uint64_t)(256u * 1024u * 1024u)) {
            return 0;
        }
        NSString *dir = pinshot_ui_save_dir();
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:dir]) {
            NSError *mkErr = nil;
            if (![fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:&mkErr]) {
                return 0;
            }
        }
        NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
        fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        fmt.dateFormat = @"yyyyMMdd-HHmmss";
        NSString *stamp = [fmt stringFromDate:[NSDate date]];
        return pinshot_ui_save_unique(dir, stamp, bytes, (size_t)len) ? 1 : 0;
    }
}

int32_t pinshot_ui_copy_text(const uint8_t *bytes, uint64_t len) {
    @autoreleasepool {
        if (!bytes || len == 0u || len > (uint64_t)NSIntegerMax) {
            return 0;
        }
        NSString *text = [[NSString alloc] initWithBytes:bytes
                                                  length:(NSUInteger)len
                                                encoding:NSUTF8StringEncoding];
        if (text.length == 0) {
            return 0;
        }
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        if (!pb) {
            return 0;
        }
        [pb clearContents];
        return [pb setString:text forType:NSPasteboardTypeString] ? 1 : 0;
    }
}
