#import <Foundation/Foundation.h>

// Only preset indices are persisted. Never store image or field contents.
static NSString *const key = @"PinshotAnnotationStyleV1";

uint32_t pinshot_style_load(void) {
    return (uint32_t)[NSUserDefaults.standardUserDefaults integerForKey:key];
}

void pinshot_style_save(uint32_t style) {
    [NSUserDefaults.standardUserDefaults setInteger:style forKey:key];
}
