#import <Foundation/Foundation.h>

// Only preset indices are persisted. Never store image or field contents.
static NSString *const key = @"PinshotAnnotationStyleV1";

uint32_t pinshot_style_load(void) {
    return (uint32_t)[NSUserDefaults.standardUserDefaults integerForKey:key];
}

void pinshot_style_save(uint32_t style) {
    [NSUserDefaults.standardUserDefaults setInteger:style forKey:key];
}

// Keep CLI and Launch Services in the same preference domain.
static NSString *const modeKey = @"PinshotLaunchKeysV1";
static NSUserDefaults *modeDefaults(void) {
    return [[NSUserDefaults alloc] initWithSuiteName:@"local.pinshot"];
}

int32_t pinshot_mode_load(void) {
    return (int32_t)[modeDefaults() integerForKey:modeKey];
}

void pinshot_mode_save(int32_t value) {
    [modeDefaults() setInteger:value forKey:modeKey];
}
