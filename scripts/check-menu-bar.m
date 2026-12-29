// Exercise the native shell and settings in separate processes with isolated defaults.
#include "../pkg/desktop_ui/native.m"
#include <assert.h>

static void sync_tray(void) {
    pinshot_ui_tray_sync(PINSHOT_UI_DEFAULT_CAPTURE_SPEC, PINSHOT_UI_DEFAULT_CLIPBOARD_SPEC, 1, 0);
}

static void check_menu(NSMenu *menu) {
    assert([menu itemWithTitle:@"偏好设置…"]);
    for (NSMenuItem *item in menu.itemArray) {
        assert(![item.title hasPrefix:@"关于"]);
        assert(![item.title containsString:@"检查更新"]);
    }
}

static void toggle_in_settings(void) {
    PinshotSettingsController *settings = [[PinshotSettingsController alloc]
        initWithCaptureSpec:PINSHOT_UI_DEFAULT_CAPTURE_SPEC clipboardSpec:PINSHOT_UI_DEFAULT_CLIPBOARD_SPEC
        standalone:1 hasPerm:0];
    assert(settings.panes[@"about"]);
    assert([[settings.toolbar.items valueForKey:@"itemIdentifier"] containsObject:@"about"]);
    NSSwitch *toggle = settings.hideMenuBarIconSwitch;
    assert(toggle.enabled && toggle.superview);
    assert(NSContainsRect(toggle.superview.bounds, toggle.frame));
    assert((toggle.state == NSControlStateValueOn) == pinshot_ui_menu_bar_icon_hidden());
    toggle.state = toggle.state == NSControlStateValueOn ? NSControlStateValueOff : NSControlStateValueOn;
    assert([toggle sendAction:toggle.action to:toggle.target]);
    assert(pinshot_ui_poll() == PINSHOT_UI_EVENT_PREFS_CHANGED);
    assert(pinshot_ui_poll() == PINSHOT_UI_EVENT_NONE);
    // Keep this process alive until the shell has read the change.
    putchar('1');
    fflush(stdout);
    (void)getchar();
}

static void check_toggle(BOOL hide) {
    NSTask *worker = [[NSTask alloc] init];
    worker.executableURL = NSBundle.mainBundle.executableURL;
    worker.arguments = @[@"toggle"];
    NSPipe *ready = [NSPipe pipe];
    NSPipe *done = [NSPipe pipe];
    worker.standardOutput = ready;
    worker.standardInput = done;
    assert([worker launchAndReturnError:nil]);
    assert([ready.fileHandleForReading readDataOfLength:1].length == 1);
    sync_tray();
    assert(g_status_item.visible == !hide);
    assert(pinshot_ui_menu_bar_icon_hidden() == hide);
    assert(g_standalone && g_tray_capture_spec == PINSHOT_UI_DEFAULT_CAPTURE_SPEC);
    [done.fileHandleForWriting closeFile];
    [worker waitUntilExit];
    assert(worker.terminationStatus == 0);
}

static void check_reopen(void) {
    NSTask *reopen = [[NSTask alloc] init];
    reopen.executableURL = [NSURL fileURLWithPath:@"/usr/bin/open"];
    reopen.arguments = @[NSBundle.mainBundle.bundlePath];
    assert([reopen launchAndReturnError:nil]);
    NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:5];
    while (limit.timeIntervalSinceNow > 0 && !g_event_count) pinshot_ui_app_wait(50);
    assert(pinshot_ui_poll() == PINSHOT_UI_EVENT_OPEN_SETTINGS);
    assert(pinshot_ui_poll() == PINSHOT_UI_EVENT_NONE);
    [reopen waitUntilExit];
    assert(reopen.terminationStatus == 0);
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc != 2) return 2;
        assert([NSBundle.mainBundle.bundleIdentifier hasPrefix:@"local.pinshot.menucheck."]);
        [NSApplication sharedApplication];
        if (strcmp(argv[1], "toggle") == 0) {
            toggle_in_settings();
            return 0;
        }
        BOOL initiallyVisible = strcmp(argv[1], "hide") == 0;
        sync_tray();
        pinshot_ui_app_wait(0);
        assert(g_status_item.visible == initiallyVisible);
        assert(pinshot_ui_poll() == PINSHOT_UI_EVENT_NONE);
        if (initiallyVisible) {
            pinshot_ui_populate_tray_menu(g_status_item.menu);
            check_menu(g_status_item.menu);
            pinshot_ui_install_main_menu();
            check_menu(NSApp.mainMenu.itemArray.firstObject.submenu);
        } else {
            assert(!g_status_item);
            check_reopen();
        }
        check_toggle(initiallyVisible);
        sync_tray();
        assert(g_status_item.visible == !initiallyVisible);
        if (!initiallyVisible) {
            check_toggle(YES);
            check_toggle(NO);
            assert(g_status_item.menu.delegate);
        }
        pinshot_ui_tray_hide();
        assert(!g_status_item);
    }
    return 0;
}
