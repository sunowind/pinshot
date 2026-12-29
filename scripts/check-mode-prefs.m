// Runs inside a temporary real .app bundle to exercise pinshot_mode_load/save with
// actual NSBundle/NSUserDefaults domain resolution. Never touches local.pinshot.
#import <Foundation/Foundation.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int32_t pinshot_mode_load(void);
void pinshot_mode_save(int32_t value);
int32_t pinshot_capture_spec_load(void);
void pinshot_capture_spec_save(int32_t value);
int32_t pinshot_clipboard_spec_load(void);
void pinshot_clipboard_spec_save(int32_t value);

static int fail(const char *message) {
    fprintf(stderr, "mode prefs check: %s\n", message);
    return 2;
}

int main(int argc, char **argv) {
    NSString *bundle = NSBundle.mainBundle.bundleIdentifier;
    if (bundle == nil || ![bundle hasPrefix:@"local.pinshot.prefscheck."]) {
        fprintf(stderr, "mode prefs check: unexpected bundle identifier %s\n",
            bundle ? bundle.UTF8String : "(null)");
        return 2;
    }
    if (argc == 2 && strcmp(argv[1], "save-specs") == 0) {
        pinshot_capture_spec_save(0x10000 | 122); // F1
        pinshot_clipboard_spec_save(0x10000 | 0x400); // Option+A
        return 0;
    }
    if (argc == 2 && strcmp(argv[1], "load-specs") == 0) {
        printf("%x %x\n", (unsigned)pinshot_capture_spec_load(), (unsigned)pinshot_clipboard_spec_load());
        return 0;
    }
    if (argc == 2 && strcmp(argv[1], "load") == 0) {
        printf("%d\n", (int)pinshot_mode_load());
        return 0;
    }
    if (argc == 3 && strcmp(argv[1], "save") == 0) {
        char *end = NULL;
        long value = strtol(argv[2], &end, 10);
        if (end == argv[2] || *end != '\0' || value < INT32_MIN || value > INT32_MAX) {
            return fail("invalid mode value");
        }
        pinshot_mode_save((int32_t)value);
        printf("%d\n", (int)pinshot_mode_load());
        return 0;
    }
    return fail("usage: save <i32> | load | save-specs | load-specs");
}
