// Exercise only the bitmap conversion, never the system capture entry point.
#import "../pkg/capture/screen.m"
#include <assert.h>
#include <string.h>

int main(void) {
    @autoreleasepool {
        uint8_t bytes[16] = {255,0,0,255, 0,255,0,255, 0,0,128,128, 0,0,0,0};
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef ctx = CGBitmapContextCreate(bytes, 2, 2, 8, 8, cs,
            kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
        assert(ctx);
        CGImageRef image = CGBitmapContextCreateImage(ctx);
        PinshotScreenResult res = {.image = image, .width = 2, .height = 2};
        uint64_t handle = (uintptr_t)&res;
        uint8_t out[16] = {0};
        assert(pinshot_screen_copy_pixels(handle, out, sizeof(out)) == 0);
        uint8_t expected[16] = {255,0,0,255, 0,255,0,255, 0,0,255,128, 0,0,0,0};
        assert(memcmp(out, expected, sizeof(out)) == 0);
        assert(pinshot_screen_copy_pixels(handle, out, sizeof(out) - 1) != 0);
        assert(memcmp(out, expected, sizeof(out)) == 0);
        CGImageRelease(image);
        CGContextRelease(ctx);
        CGColorSpaceRelease(cs);
        puts("ok: generated screen RGBA, orientation, alpha and short buffer");
    }
}
