// Headless unit tests for pure helpers and contract constants in native.m.
// No NSApplication runloop, windows, tray items, NSUserDefaults, clipboard or
// screen capture APIs are invoked.
#define PINSHOT_UI_TEST_INTERNAL 1
#import <Foundation/Foundation.h>
#include "native.m"

#include <stdio.h>

static int g_failures = 0;

static void pinshot_test_check(int condition, const char *expression, int line) {
    if (!condition) {
        g_failures += 1;
        printf("FAIL line %d: %s\n", line, expression);
    }
}

static void pinshot_test_check_string(NSString *actual,
                                      NSString *expected,
                                      const char *expression,
                                      int line) {
    BOOL equal = (actual == expected) || [actual isEqualToString:expected];
    if (!equal) {
        g_failures += 1;
        printf("FAIL line %d: %s (got \"%s\", expected \"%s\")\n",
               line,
               expression,
               actual.UTF8String ?: "(nil)",
               expected.UTF8String ?: "(nil)");
    }
}

#define CHECK(condition) pinshot_test_check((condition) ? 1 : 0, #condition, __LINE__)
#define CHECK_STR(actual, expected) \
    pinshot_test_check_string((actual), (expected), #actual " == " #expected, __LINE__)

static void test_format_spec(void) {
    CHECK_STR(pinshot_ui_format_spec(-1), @"未设置");
    CHECK_STR(pinshot_ui_format_spec(7), @"未设置");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | 128), @"未设置");

    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | 0), @"A");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | 7), @"X");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | 12), @"Q");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | 18), @"1");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | 29), @"0");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | 24), @"=");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | 42), @"\\");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | 43), @",");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | 47), @".");

    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | 122), @"F1");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | 120), @"F2");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | 99), @"F3");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | 118), @"F4");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | 96), @"F5");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | 97), @"F6");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | 98), @"F7");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | 100), @"F8");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | 101), @"F9");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | 109), @"F10");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | 103), @"F11");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | 111), @"F12");

    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | 123), @"←");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | 124), @"→");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | 125), @"↓");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | 126), @"↑");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | 36), @"↩");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | 49), @"Space");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | 53), @"⎋");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | 48), @"⇥");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | 51), @"⌫");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | 117), @"⌦");

    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | PINSHOT_UI_MOD_CMD | PINSHOT_UI_MOD_SHIFT | 7),
              @"⇧⌘X");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | PINSHOT_UI_MOD_CMD | PINSHOT_UI_MOD_OPT | 7),
              @"⌥⌘X");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID | PINSHOT_UI_MOD_CMD | PINSHOT_UI_MOD_CTRL | 7),
              @"⌃⌘X");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_SPEC_VALID
                                     | PINSHOT_UI_MOD_CTRL | PINSHOT_UI_MOD_OPT
                                     | PINSHOT_UI_MOD_SHIFT | PINSHOT_UI_MOD_CMD | 7),
              @"⌃⌥⇧⌘X");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_DEFAULT_CAPTURE_SPEC), @"⇧⌘X");
    CHECK_STR(pinshot_ui_format_spec(PINSHOT_UI_DEFAULT_CLIPBOARD_SPEC), @"⇧⌘V");
}

static void test_function_keys(void) {
    const int32_t function_keys[] = {
        122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111,
    };
    for (size_t i = 0; i < sizeof(function_keys) / sizeof(function_keys[0]); i++) {
        CHECK(pinshot_ui_is_function_key(function_keys[i]));
    }
    CHECK(!pinshot_ui_is_function_key(-1));
    CHECK(!pinshot_ui_is_function_key(0));
    CHECK(!pinshot_ui_is_function_key(94));
    CHECK(!pinshot_ui_is_function_key(95));
    CHECK(!pinshot_ui_is_function_key(102));
    CHECK(!pinshot_ui_is_function_key(104));
    CHECK(!pinshot_ui_is_function_key(110));
    CHECK(!pinshot_ui_is_function_key(112));
    CHECK(!pinshot_ui_is_function_key(119));
    CHECK(!pinshot_ui_is_function_key(121));
    CHECK(!pinshot_ui_is_function_key(123));
    CHECK(!pinshot_ui_is_function_key(127));
    CHECK(pinshot_ui_is_function_key(96));
    CHECK(pinshot_ui_is_function_key(122));
}

static void test_key_equivalent_and_modifiers(void) {
    CHECK_STR(pinshot_ui_key_equivalent(0), @"a");
    CHECK_STR(pinshot_ui_key_equivalent(7), @"x");
    CHECK_STR(pinshot_ui_key_equivalent(12), @"q");
    CHECK_STR(pinshot_ui_key_equivalent(18), @"1");
    CHECK_STR(pinshot_ui_key_equivalent(29), @"0");
    CHECK_STR(pinshot_ui_key_equivalent(24), @"=");
    CHECK_STR(pinshot_ui_key_equivalent(43), @",");
    CHECK_STR(pinshot_ui_key_equivalent(36), @"\r");
    CHECK_STR(pinshot_ui_key_equivalent(48), @"\t");
    CHECK_STR(pinshot_ui_key_equivalent(49), @" ");
    CHECK_STR(pinshot_ui_key_equivalent(51), pinshot_ui_char_string(NSBackspaceCharacter));
    CHECK_STR(pinshot_ui_key_equivalent(53), pinshot_ui_char_string(0x1B));
    CHECK_STR(pinshot_ui_key_equivalent(117), pinshot_ui_char_string(NSDeleteCharacter));
    CHECK_STR(pinshot_ui_key_equivalent(123), pinshot_ui_char_string(NSLeftArrowFunctionKey));
    CHECK_STR(pinshot_ui_key_equivalent(124), pinshot_ui_char_string(NSRightArrowFunctionKey));
    CHECK_STR(pinshot_ui_key_equivalent(125), pinshot_ui_char_string(NSDownArrowFunctionKey));
    CHECK_STR(pinshot_ui_key_equivalent(126), pinshot_ui_char_string(NSUpArrowFunctionKey));
    CHECK_STR(pinshot_ui_key_equivalent(122), pinshot_ui_char_string(NSF1FunctionKey));
    CHECK_STR(pinshot_ui_key_equivalent(120), pinshot_ui_char_string(NSF2FunctionKey));
    CHECK_STR(pinshot_ui_key_equivalent(99), pinshot_ui_char_string(NSF3FunctionKey));
    CHECK_STR(pinshot_ui_key_equivalent(118), pinshot_ui_char_string(NSF4FunctionKey));
    CHECK_STR(pinshot_ui_key_equivalent(96), pinshot_ui_char_string(NSF5FunctionKey));
    CHECK_STR(pinshot_ui_key_equivalent(97), pinshot_ui_char_string(NSF6FunctionKey));
    CHECK_STR(pinshot_ui_key_equivalent(98), pinshot_ui_char_string(NSF7FunctionKey));
    CHECK_STR(pinshot_ui_key_equivalent(100), pinshot_ui_char_string(NSF8FunctionKey));
    CHECK_STR(pinshot_ui_key_equivalent(101), pinshot_ui_char_string(NSF9FunctionKey));
    CHECK_STR(pinshot_ui_key_equivalent(109), pinshot_ui_char_string(NSF10FunctionKey));
    CHECK_STR(pinshot_ui_key_equivalent(103), pinshot_ui_char_string(NSF11FunctionKey));
    CHECK_STR(pinshot_ui_key_equivalent(111), pinshot_ui_char_string(NSF12FunctionKey));
    CHECK_STR(pinshot_ui_key_equivalent(127), @"");

    CHECK(pinshot_ui_menu_modifiers(0) == 0);
    CHECK(pinshot_ui_menu_modifiers(PINSHOT_UI_MOD_CMD) == NSEventModifierFlagCommand);
    CHECK(pinshot_ui_menu_modifiers(PINSHOT_UI_MOD_SHIFT) == NSEventModifierFlagShift);
    CHECK(pinshot_ui_menu_modifiers(PINSHOT_UI_MOD_OPT) == NSEventModifierFlagOption);
    CHECK(pinshot_ui_menu_modifiers(PINSHOT_UI_MOD_CTRL) == NSEventModifierFlagControl);
    CHECK(pinshot_ui_menu_modifiers(PINSHOT_UI_MOD_CMD | PINSHOT_UI_MOD_SHIFT)
          == (NSEventModifierFlagCommand | NSEventModifierFlagShift));
    CHECK(pinshot_ui_menu_modifiers(PINSHOT_UI_MOD_CMD | PINSHOT_UI_MOD_OPT
                                    | PINSHOT_UI_MOD_CTRL | PINSHOT_UI_MOD_SHIFT)
          == (NSEventModifierFlagCommand | NSEventModifierFlagShift
              | NSEventModifierFlagOption | NSEventModifierFlagControl));
}

static void test_constants_and_bitfields(void) {
    CHECK(PINSHOT_UI_SPEC_VALID == 0x10000);
    CHECK(PINSHOT_UI_MOD_CMD == 0x100);
    CHECK(PINSHOT_UI_MOD_SHIFT == 0x200);
    CHECK(PINSHOT_UI_MOD_OPT == 0x400);
    CHECK(PINSHOT_UI_MOD_CTRL == 0x800);
    CHECK(PINSHOT_UI_DEFAULT_CAPTURE_SPEC == 0x10307);
    CHECK(PINSHOT_UI_DEFAULT_CLIPBOARD_SPEC == 0x10309);

    CHECK(PINSHOT_UI_EVENT_NONE == 0);
    CHECK(PINSHOT_UI_EVENT_CAPTURE == 1);
    CHECK(PINSHOT_UI_EVENT_CLIPBOARD == 2);
    CHECK(PINSHOT_UI_EVENT_OPEN_SETTINGS == 3);
    CHECK(PINSHOT_UI_EVENT_QUIT == 4);
    CHECK(PINSHOT_UI_EVENT_APPLY_HOTKEYS == 5);
    CHECK(PINSHOT_UI_EVENT_SWITCH_COMMAND == 6);
    CHECK(PINSHOT_UI_EVENT_SWITCH_STANDALONE == 7);
    CHECK(PINSHOT_UI_EVENT_CAPTURE_FULLSCREEN == 8);
    CHECK(PINSHOT_UI_EVENT_CAPTURE_DELAY_3 == 9);
    CHECK(PINSHOT_UI_EVENT_CAPTURE_DELAY_5 == 10);
    CHECK(PINSHOT_UI_EVENT_TOGGLE_WINDOW_SNAP == 11);
    CHECK(PINSHOT_UI_EVENT_TOGGLE_EDGE_SNAP == 12);
    CHECK(PINSHOT_UI_EVENT_TOGGLE_SHOW_SIZE == 13);
    CHECK(PINSHOT_UI_EVENT_PREFS_CHANGED == 14);
    CHECK(PINSHOT_UI_EVENT_RELAUNCH == 15);
    CHECK(PINSHOT_UI_EVENT_OPEN_ABOUT == 16);

    CHECK(PINSHOT_UI_TOAST_NO_CLIPBOARD_IMAGE == 1);
    CHECK(PINSHOT_UI_TOAST_COPIED == 2);
    CHECK(PINSHOT_UI_TOAST_SAVED == 3);
    CHECK(PINSHOT_UI_TOAST_HOTKEYS_UPDATED == 4);
    CHECK(PINSHOT_UI_TOAST_RUNNING_IN_MENUBAR == 5);
    CHECK(PINSHOT_UI_TOAST_HOTKEY_CONFLICT == 6);
    CHECK(PINSHOT_UI_TOAST_CAPTURE_FAILED == 7);
    CHECK(PINSHOT_UI_TOAST_CLIPBOARD_ERROR == 8);
    CHECK(PINSHOT_UI_TOAST_COPY_FAILED == 9);
    CHECK(PINSHOT_UI_TOAST_SAVE_FAILED == 10);
    CHECK(PINSHOT_UI_TOAST_DELAY_3 == 11);
    CHECK(PINSHOT_UI_TOAST_DELAY_5 == 12);
    CHECK(PINSHOT_UI_TOAST_PREFS_SAVED == 13);
    CHECK(PINSHOT_UI_TOAST_COLOR_COPIED == 14);
    CHECK(PINSHOT_UI_TOAST_VERSION_COPIED == 15);

    CHECK(PINSHOT_UI_PREFS_VALID == 0x40000000);
    CHECK(PINSHOT_UI_PREF_WINDOW_SNAP == 1);
    CHECK(PINSHOT_UI_PREF_EDGE_SNAP == 2);
    CHECK(PINSHOT_UI_PREF_SHOW_SIZE == 4);
    CHECK(PINSHOT_UI_PREF_QUICK_SAVE == 8);
    CHECK(PINSHOT_UI_DEFAULT_PREFS
          == (PINSHOT_UI_PREFS_VALID | PINSHOT_UI_PREF_WINDOW_SNAP
              | PINSHOT_UI_PREF_EDGE_SNAP | PINSHOT_UI_PREF_SHOW_SIZE | (1 << 14)));
    CHECK((PINSHOT_UI_DEFAULT_PREFS & PINSHOT_UI_PREF_QUICK_SAVE) == 0);
    CHECK(((PINSHOT_UI_DEFAULT_PREFS >> 4) & 3) == 0);
    CHECK(((PINSHOT_UI_DEFAULT_PREFS >> 8) & 15) == 0);
    CHECK(((PINSHOT_UI_DEFAULT_PREFS >> 12) & 3) == 0);
    CHECK(((PINSHOT_UI_DEFAULT_PREFS >> 14) & 3) == 1);
    CHECK(((PINSHOT_UI_DEFAULT_PREFS >> 16) & 3) == 0);
    CHECK(((PINSHOT_UI_DEFAULT_PREFS >> 18) & 3) == 0);
    CHECK(((PINSHOT_UI_DEFAULT_PREFS >> 20) & 3) == 0);

    // UI segment order (small/medium/large and thin/medium/thick) maps to
    // Blood's annotation encoding (0=medium/3pt, 1=large/5pt or 26pt, 2=small/1pt or 14pt).
    CHECK(pinshot_ui_size_pref_to_segment(0) == 1);
    CHECK(pinshot_ui_size_pref_to_segment(1) == 2);
    CHECK(pinshot_ui_size_pref_to_segment(2) == 0);
    CHECK(pinshot_ui_segment_to_size_pref(0) == 2);
    CHECK(pinshot_ui_segment_to_size_pref(1) == 0);
    CHECK(pinshot_ui_segment_to_size_pref(2) == 1);
    for (int32_t pref = 0; pref <= 2; pref++) {
        NSInteger segment = pinshot_ui_size_pref_to_segment(pref);
        CHECK(pinshot_ui_segment_to_size_pref(segment) == pref);
    }

    CHECK_STR(pinshot_ui_toast_message(PINSHOT_UI_TOAST_COLOR_COPIED), @"已复制颜色代码");
    CHECK_STR(pinshot_ui_toast_message(PINSHOT_UI_TOAST_VERSION_COPIED), @"已复制版本信息");
    CHECK_STR(pinshot_ui_toast_message(PINSHOT_UI_TOAST_PREFS_SAVED), @"偏好设置已保存");
    CHECK(pinshot_ui_toast_message(0) == nil);
    CHECK(pinshot_ui_toast_glyph(PINSHOT_UI_TOAST_COLOR_COPIED) == PINSHOT_TOAST_GLYPH_SUCCESS);
    CHECK(pinshot_ui_toast_glyph(PINSHOT_UI_TOAST_VERSION_COPIED) == PINSHOT_TOAST_GLYPH_SUCCESS);
    CHECK(pinshot_ui_toast_glyph(PINSHOT_UI_TOAST_PREFS_SAVED) == PINSHOT_TOAST_GLYPH_SUCCESS);
    CHECK(pinshot_ui_toast_glyph(PINSHOT_UI_TOAST_DELAY_3) == PINSHOT_TOAST_GLYPH_DELAY);
    CHECK(pinshot_ui_toast_glyph(PINSHOT_UI_TOAST_HOTKEY_CONFLICT) == PINSHOT_TOAST_GLYPH_WARN);
}

static void test_quick_save_collisions(void) {
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL made = [fm createDirectoryAtPath:dir withIntermediateDirectories:NO attributes:nil error:NULL];
    CHECK(made);
    if (!made) return;
    NSData *old = [@"original" dataUsingEncoding:NSUTF8StringEncoding];
    NSData *next = [@"next" dataUsingEncoding:NSUTF8StringEncoding];
    for (int idx = 1; idx <= 99; idx++) {
        NSString *name = idx == 1 ? @"Pinshot-test.png" : [NSString stringWithFormat:@"Pinshot-test-%d.png", idx];
        CHECK([old writeToFile:[dir stringByAppendingPathComponent:name] atomically:NO]);
    }
    CHECK(pinshot_ui_save_unique(dir, @"test", next.bytes, next.length));
    CHECK([[NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:@"Pinshot-test-99.png"]] isEqual:old]);
    CHECK([[NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:@"Pinshot-test-100.png"]] isEqual:next]);
    // A missing subdirectory forces a publication failure after the temporary write.
    CHECK(!pinshot_ui_save_unique(dir, @"missing/path", next.bytes, next.length));
    CHECK([fm contentsOfDirectoryAtPath:dir error:NULL].count == 100);
    CHECK([fm removeItemAtPath:dir error:NULL]);
}

int main(int argc, const char *argv[]) {
    (void)argc;
    (void)argv;
    @autoreleasepool {
        test_quick_save_collisions();
        test_format_spec();
        test_function_keys();
        test_key_equivalent_and_modifiers();
        test_constants_and_bitfields();
    }
    if (g_failures > 0) {
        printf("FAILED: %d check(s)\n", g_failures);
        return 1;
    }
    printf("ok: desktop_ui native helper tests passed\n");
    return 0;
}
