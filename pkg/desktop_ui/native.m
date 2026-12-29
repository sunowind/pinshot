#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ServiceManagement/ServiceManagement.h>

#include <stdint.h>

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

#define PINSHOT_UI_EVENT_CAPACITY 64u
#define PINSHOT_UI_RECORD_CAPTURE 1
#define PINSHOT_UI_RECORD_CLIPBOARD 2
#define PINSHOT_UI_KEY_ESCAPE 53
#define PINSHOT_UI_TOAST_LIFETIME 1.8

@class PinshotSettingsController;

static NSStatusItem *g_status_item = nil;
static id g_menu_target = nil;
static PinshotSettingsController *g_settings = nil;
static NSPanel *g_toast_panel = nil;
static NSTimer *g_toast_timer = nil;

static int32_t g_tray_capture_spec = PINSHOT_UI_DEFAULT_CAPTURE_SPEC;
static int32_t g_tray_clipboard_spec = PINSHOT_UI_DEFAULT_CLIPBOARD_SPEC;
static int32_t g_standalone = 1;
static int32_t g_has_perm = 0;

static int32_t g_pending_capture_spec = PINSHOT_UI_DEFAULT_CAPTURE_SPEC;
static int32_t g_pending_clipboard_spec = PINSHOT_UI_DEFAULT_CLIPBOARD_SPEC;

static int32_t g_events[PINSHOT_UI_EVENT_CAPACITY];
static size_t g_event_head = 0u;
static size_t g_event_count = 0u;

static void pinshot_ui_event_push(int32_t code) {
    if (code < PINSHOT_UI_EVENT_CAPTURE || code > PINSHOT_UI_EVENT_SWITCH_STANDALONE) {
        return;
    }
    if (g_event_count >= PINSHOT_UI_EVENT_CAPACITY) {
        g_event_head = (g_event_head + 1u) % PINSHOT_UI_EVENT_CAPACITY;
        g_event_count -= 1u;
    }
    size_t tail = (g_event_head + g_event_count) % PINSHOT_UI_EVENT_CAPACITY;
    g_events[tail] = code;
    g_event_count += 1u;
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

@interface PinshotMenuItemTarget : NSObject
- (void)menuCapture:(id)sender;
- (void)menuClipboard:(id)sender;
- (void)menuOpenSettings:(id)sender;
- (void)menuOpenPermission:(id)sender;
- (void)menuQuit:(id)sender;
@end

@implementation PinshotMenuItemTarget
- (void)menuCapture:(id)sender {
    (void)sender;
    pinshot_ui_event_push(PINSHOT_UI_EVENT_CAPTURE);
}
- (void)menuClipboard:(id)sender {
    (void)sender;
    pinshot_ui_event_push(PINSHOT_UI_EVENT_CLIPBOARD);
}
- (void)menuOpenSettings:(id)sender {
    (void)sender;
    pinshot_ui_event_push(PINSHOT_UI_EVENT_OPEN_SETTINGS);
}
- (void)menuOpenPermission:(id)sender {
    (void)sender;
    pinshot_ui_open_screen_recording_settings();
}
- (void)menuQuit:(id)sender {
    (void)sender;
    pinshot_ui_event_push(PINSHOT_UI_EVENT_QUIT);
}
@end

static NSMenuItem *pinshot_ui_menu_item(NSString *title, SEL action, int32_t spec) {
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

static void pinshot_ui_rebuild_tray_menu(void) {
    if (!g_status_item) {
        return;
    }
    if (!g_menu_target) {
        g_menu_target = [[PinshotMenuItemTarget alloc] init];
    }
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@""];
    menu.autoenablesItems = NO;
    [menu addItem:pinshot_ui_menu_item(@"截取屏幕", @selector(menuCapture:), g_tray_capture_spec)];
    [menu addItem:pinshot_ui_menu_item(@"贴图剪贴板", @selector(menuClipboard:), g_tray_clipboard_spec)];
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItem:pinshot_ui_menu_item(@"快捷键与偏好设置…", @selector(menuOpenSettings:), -1)];
    if (g_has_perm == 0) {
        [menu addItem:pinshot_ui_menu_item(@"需要屏幕录制权限…", @selector(menuOpenPermission:), -1)];
    }
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItem:pinshot_ui_menu_item(@"退出 Pinshot", @selector(menuQuit:), -1)];
    g_status_item.menu = menu;
}

@interface PinshotToastView : NSView
@property (nonatomic, copy) NSString *message;
@end

@implementation PinshotToastView
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSBezierPath *background = [NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:10.0 yRadius:10.0];
    [[NSColor colorWithCalibratedWhite:0.10 alpha:0.88] setFill];
    [background fill];
    if (self.message.length == 0) {
        return;
    }
    NSDictionary<NSAttributedStringKey, id> *attributes = @{
        NSFontAttributeName: [NSFont systemFontOfSize:13.0 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: [NSColor whiteColor],
    };
    NSSize textSize = [self.message sizeWithAttributes:attributes];
    NSPoint origin = NSMakePoint((NSWidth(self.bounds) - textSize.width) / 2.0,
                                 (NSHeight(self.bounds) - textSize.height) / 2.0);
    [self.message drawAtPoint:origin withAttributes:attributes];
}
@end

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
        default: return nil;
    }
}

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

@interface PinshotSettingsController : NSObject <NSWindowDelegate>
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) NSButton *captureButton;
@property (nonatomic, strong) NSButton *clipboardButton;
@property (nonatomic, strong) NSButton *resetButton;
@property (nonatomic, strong) NSTextField *errorLabel;
@property (nonatomic, strong) NSButton *standaloneRadio;
@property (nonatomic, strong) NSButton *commandRadio;
@property (nonatomic, strong) NSTextField *permissionLabel;
@property (nonatomic, strong) NSButton *openSettingsButton;
@property (nonatomic, strong) NSButton *autoLaunchCheckbox;
@property (nonatomic, strong) NSTextField *integrationErrorLabel;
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
- (void)present;
- (void)setSettingsErrorCode:(int32_t)code;
- (void)closeFromNative;
@end

static NSTextField *pinshot_ui_section_label(NSString *title, NSRect frame) {
    NSTextField *label = [NSTextField labelWithString:title];
    label.frame = frame;
    label.font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightSemibold];
    label.textColor = [NSColor secondaryLabelColor];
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

static NSButton *pinshot_ui_push_button(NSString *title, NSRect frame, id target, SEL action) {
    NSButton *button = [NSButton buttonWithTitle:title target:target action:action];
    button.frame = frame;
    button.bezelStyle = NSBezelStylePush;
    button.font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightRegular];
    return button;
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

    NSRect contentRect = NSMakeRect(0.0, 0.0, 420.0, 340.0);
    NSWindow *window = [[NSWindow alloc] initWithContentRect:contentRect
                                                  styleMask:(NSWindowStyleMaskTitled
                                                             | NSWindowStyleMaskClosable
                                                             | NSWindowStyleMaskMiniaturizable)
                                                    backing:NSBackingStoreBuffered
                                                      defer:NO];
    window.title = @"Pinshot 偏好设置";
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

    NSTextField *shortcutsHeader = pinshot_ui_section_label(@"全局快捷键", NSMakeRect(24.0, 308.0, 372.0, 18.0));
    [content addSubview:shortcutsHeader];

    NSTextField *captureLabel = pinshot_ui_row_label(@"截取屏幕", NSMakeRect(24.0, 280.0, 118.0, 18.0));
    [content addSubview:captureLabel];
    _captureButton = pinshot_ui_push_button(@"", NSMakeRect(150.0, 274.0, 190.0, 28.0),
                                            self, @selector(recordCapture:));
    _captureButton.toolTip = @"点击后按下新的组合键，Esc 取消录制";
    [content addSubview:_captureButton];

    NSTextField *clipboardLabel = pinshot_ui_row_label(@"贴图剪贴板", NSMakeRect(24.0, 242.0, 118.0, 18.0));
    [content addSubview:clipboardLabel];
    _clipboardButton = pinshot_ui_push_button(@"", NSMakeRect(150.0, 236.0, 190.0, 28.0),
                                              self, @selector(recordClipboard:));
    _clipboardButton.toolTip = @"点击后按下新的组合键，Esc 取消录制";
    [content addSubview:_clipboardButton];

    _resetButton = pinshot_ui_push_button(@"恢复默认", NSMakeRect(150.0, 198.0, 120.0, 28.0),
                                          self, @selector(restoreDefaults:));
    [content addSubview:_resetButton];

    _errorLabel = [NSTextField labelWithString:@""];
    _errorLabel.frame = NSMakeRect(24.0, 174.0, 372.0, 18.0);
    _errorLabel.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightRegular];
    _errorLabel.textColor = [NSColor systemRedColor];
    [_errorLabel setHidden:YES];
    [content addSubview:_errorLabel];

    NSTextField *modeHeader = pinshot_ui_section_label(@"运行模式", NSMakeRect(24.0, 148.0, 372.0, 18.0));
    [content addSubview:modeHeader];

    _standaloneRadio = [NSButton radioButtonWithTitle:@"独立常驻（菜单栏 + 快捷键）"
                                               target:self
                                               action:@selector(modeChanged:)];
    _standaloneRadio.frame = NSMakeRect(24.0, 122.0, 372.0, 20.0);
    _standaloneRadio.tag = 1;
    _standaloneRadio.font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightRegular];
    [content addSubview:_standaloneRadio];

    _commandRadio = [NSButton radioButtonWithTitle:@"仅命令 / Tinycast 模式"
                                            target:self
                                            action:@selector(modeChanged:)];
    _commandRadio.frame = NSMakeRect(24.0, 96.0, 372.0, 20.0);
    _commandRadio.tag = 0;
    _commandRadio.font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightRegular];
    [content addSubview:_commandRadio];

    NSTextField *integrationHeader = pinshot_ui_section_label(@"系统集成", NSMakeRect(24.0, 70.0, 372.0, 18.0));
    [content addSubview:integrationHeader];

    _permissionLabel = [NSTextField labelWithString:@""];
    _permissionLabel.frame = NSMakeRect(24.0, 42.0, 236.0, 18.0);
    _permissionLabel.font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightRegular];
    [content addSubview:_permissionLabel];

    _openSettingsButton = pinshot_ui_push_button(@"打开系统设置", NSMakeRect(274.0, 36.0, 122.0, 28.0),
                                                 self, @selector(openScreenRecordingSettings:));
    [content addSubview:_openSettingsButton];

    _autoLaunchCheckbox = [NSButton checkboxWithTitle:@"登录时自动启动"
                                               target:self
                                               action:@selector(autoLaunchChanged:)];
    _autoLaunchCheckbox.frame = NSMakeRect(24.0, 20.0, 196.0, 20.0);
    _autoLaunchCheckbox.font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightRegular];
    [content addSubview:_autoLaunchCheckbox];

    _integrationErrorLabel = [NSTextField labelWithString:@""];
    _integrationErrorLabel.frame = NSMakeRect(222.0, 20.0, 174.0, 20.0);
    _integrationErrorLabel.font = [NSFont systemFontOfSize:11.0 weight:NSFontWeightRegular];
    _integrationErrorLabel.textColor = [NSColor systemRedColor];
    _integrationErrorLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [content addSubview:_integrationErrorLabel];

    [self refreshLabels];
    [self refreshMode];
    [self refreshPermission];
    [self refreshAutoLaunch];
    return self;
}

- (void)dealloc {
    if (_keyMonitor) {
        [NSEvent removeMonitor:_keyMonitor];
        _keyMonitor = nil;
    }
}

- (void)refreshLabels {
    if (self.recordingTarget == PINSHOT_UI_RECORD_CAPTURE) {
        self.captureButton.title = @"按下新快捷键…";
    } else {
        self.captureButton.title = pinshot_ui_format_spec(self.pendingCaptureSpec);
    }
    if (self.recordingTarget == PINSHOT_UI_RECORD_CLIPBOARD) {
        self.clipboardButton.title = @"按下新快捷键…";
    } else {
        self.clipboardButton.title = pinshot_ui_format_spec(self.pendingClipboardSpec);
    }
}

- (void)refreshMode {
    self.standaloneRadio.state = self.standalone != 0 ? NSControlStateValueOn : NSControlStateValueOff;
    self.commandRadio.state = self.standalone == 0 ? NSControlStateValueOn : NSControlStateValueOff;
}

- (void)refreshPermission {
    if (self.hasPerm != 0) {
        self.permissionLabel.stringValue = @"屏幕录制权限：已授权";
        self.permissionLabel.textColor = [NSColor labelColor];
    } else {
        self.permissionLabel.stringValue = @"屏幕录制权限：未授权";
        self.permissionLabel.textColor = [NSColor systemOrangeColor];
    }
}

- (void)refreshAutoLaunch {
    self.integrationErrorLabel.stringValue = @"";
    if (@available(macOS 13.0, *)) {
        SMAppServiceStatus status = SMAppService.mainAppService.status;
        if (status == SMAppServiceStatusEnabled) {
            self.autoLaunchCheckbox.state = NSControlStateValueOn;
        } else if (status == SMAppServiceStatusRequiresApproval) {
            self.autoLaunchCheckbox.state = NSControlStateValueOn;
            self.integrationErrorLabel.stringValue = @"请在系统设置中批准";
        } else {
            self.autoLaunchCheckbox.state = NSControlStateValueOff;
        }
    } else {
        self.autoLaunchCheckbox.state = NSControlStateValueOff;
        self.autoLaunchCheckbox.enabled = NO;
        self.integrationErrorLabel.stringValue = @"需要 macOS 13 或更新版本";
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
    if (keyCode < 0 || keyCode > 127 || mods == 0) {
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
    NSButton *button = (NSButton *)sender;
    int32_t wanted = button.tag == 1 ? 1 : 0;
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
    NSButton *checkbox = (NSButton *)sender;
    BOOL wanted = checkbox.state == NSControlStateValueOn;
    if (@available(macOS 13.0, *)) {
        NSError *error = nil;
        SMAppService *service = SMAppService.mainAppService;
        BOOL ok = wanted ? [service registerAndReturnError:&error]
                         : [service unregisterAndReturnError:&error];
        if (!ok) {
            checkbox.state = wanted ? NSControlStateValueOff : NSControlStateValueOn;
            NSString *detail = (error.localizedDescription.length > 0)
                ? error.localizedDescription
                : @"请稍后重试";
            self.integrationErrorLabel.stringValue = [NSString stringWithFormat:@"设置失败：%@", detail];
            self.integrationErrorLabel.toolTip = detail;
            return;
        }
        if (service.status == SMAppServiceStatusRequiresApproval) {
            self.integrationErrorLabel.stringValue = @"请在系统设置中批准";
        } else {
            self.integrationErrorLabel.stringValue = @"";
        }
        self.integrationErrorLabel.toolTip = nil;
    } else {
        checkbox.state = wanted ? NSControlStateValueOff : NSControlStateValueOn;
        checkbox.enabled = NO;
        self.integrationErrorLabel.stringValue = @"需要 macOS 13 或更新版本";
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
}

- (void)present {
    [self.window center];
    if (@available(macOS 14.0, *)) {
        [NSApp activate];
    }
    [self.window makeKeyAndOrderFront:nil];
}

- (void)setSettingsErrorCode:(int32_t)code {
    if (code == 0) {
        self.activeCaptureSpec = self.pendingCaptureSpec;
        self.activeClipboardSpec = self.pendingClipboardSpec;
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
}
@end

void pinshot_ui_tray_sync(int32_t capture_spec, int32_t clipboard_spec, int32_t standalone, int32_t has_perm) {
    @autoreleasepool {
        g_tray_capture_spec = capture_spec;
        g_tray_clipboard_spec = clipboard_spec;
        g_standalone = standalone;
        g_has_perm = has_perm;
        if (!g_status_item) {
            g_status_item = [[NSStatusBar systemStatusBar] statusItemWithLength:NSSquareStatusItemLength];
            if (g_status_item) {
                g_status_item.button.image = pinshot_ui_tray_image();
                g_status_item.button.imagePosition = NSImageOnly;
                g_status_item.button.toolTip = @"Pinshot";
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
        if (g_status_item) {
            g_status_item.menu = nil;
            [[NSStatusBar systemStatusBar] removeStatusItem:g_status_item];
            g_status_item = nil;
        }
        g_menu_target = nil;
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

        NSDictionary<NSAttributedStringKey, id> *attributes = @{
            NSFontAttributeName: [NSFont systemFontOfSize:13.0 weight:NSFontWeightMedium],
        };
        NSSize textSize = [message sizeWithAttributes:attributes];
        CGFloat width = ceil(textSize.width) + 38.0;
        if (width < 128.0) {
            width = 128.0;
        }
        CGFloat height = 36.0;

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
        PinshotToastView *view = [[PinshotToastView alloc] initWithFrame:NSMakeRect(0.0, 0.0, width, height)];
        view.message = message;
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
            [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
                (void)context;
                context.duration = 0.25;
                strongPanel.animator.alphaValue = 0.0;
            } completionHandler:^{
                if (g_toast_panel == strongPanel) {
                    [strongPanel orderOut:nil];
                    [strongPanel close];
                    g_toast_panel = nil;
                }
            }];
        }];
    }
}

int32_t pinshot_ui_has_screen_permission(void) {
    return CGPreflightScreenCaptureAccess() ? 1 : 0;
}

void pinshot_ui_prompt_screen_permission(void) {
    @autoreleasepool {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"需要屏幕录制权限";
        alert.informativeText = @"Pinshot 需要“屏幕录制”权限来截取屏幕区域。请在“系统设置 > 隐私与安全性 > 屏幕录制”中启用 Pinshot，然后重试。";
        alert.alertStyle = NSAlertStyleInformational;
        [alert addButtonWithTitle:@"打开系统设置"];
        [alert addButtonWithTitle:@"取消"];
        if ([alert runModal] == NSAlertFirstButtonReturn) {
            pinshot_ui_open_screen_recording_settings();
        }
    }
}
