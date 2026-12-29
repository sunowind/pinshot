#import <Foundation/Foundation.h>

// Only preset indices are persisted. Never store image or field contents.
static NSString *const key = @"PinshotAnnotationStyleV1";

uint32_t pinshot_style_load(void) {
    return (uint32_t)[NSUserDefaults.standardUserDefaults integerForKey:key];
}

void pinshot_style_save(uint32_t style) {
    [NSUserDefaults.standardUserDefaults setInteger:style forKey:key];
}

// CLI and Launch Services share the app's standard preference domain (bundle identifier
// local.pinshot). Passing that bundle identifier to initWithSuiteName: is unsupported.
static NSString *const modeKey = @"PinshotLaunchKeysV1";

int32_t pinshot_mode_load(void) {
    return (int32_t)[NSUserDefaults.standardUserDefaults integerForKey:modeKey];
}

void pinshot_mode_save(int32_t value) {
    [NSUserDefaults.standardUserDefaults setInteger:value forKey:modeKey];
}
