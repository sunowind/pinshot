// Exercise only bitmap conversion and window coordinate mapping, never system capture.
#import "../pkg/capture/screen.m"
#include <assert.h>
#include <string.h>

static void check_window_mapping(void) {
    PinshotWindowRect w;
    // Primary display (0,0,1440,900), main_h=900: CG top-left maps 1:1.
    assert(pinshot_map_cg_window_to_screen(100, 80, 400, 300, 0, 1.0, 200, 100, 0, 0, 1440, 900, 900, &w) == 1);
    assert(w.x0 == 100 && w.y0 == 80 && w.x1 == 500 && w.y1 == 380 && w.layer == 0);

    // Self PID excluded.
    assert(pinshot_map_cg_window_to_screen(100, 80, 400, 300, 0, 1.0, 100, 100, 0, 0, 1440, 900, 900, &w) == 0);
    // Invisible alpha excluded.
    assert(pinshot_map_cg_window_to_screen(100, 80, 400, 300, 0, 0.0, 200, 100, 0, 0, 1440, 900, 900, &w) == 0);
    // Tiny window excluded.
    assert(pinshot_map_cg_window_to_screen(100, 80, 10, 300, 0, 1.0, 200, 100, 0, 0, 1440, 900, 900, &w) == 0);

    // Secondary display to the left with negative x and taller height: (-1920, 0, 1920, 1080), main_h=900.
    // Top of secondary in CG coords is main_h - (0 + 1080) = -180.
    assert(pinshot_map_cg_window_to_screen(-1920, -180, 500, 400, 0, 1.0, 200, 100, -1920, 0, 1920, 1080, 900, &w) == 1);
    assert(w.x0 == 0 && w.y0 == 0 && w.x1 == 500 && w.y1 == 400);

    // Secondary display below primary: (0, -1080, 1920, 1080), main_h=900.
    // Top of secondary in CG coords is main_h - (-1080 + 1080) = 900.
    assert(pinshot_map_cg_window_to_screen(50, 920, 2000, 300, 0, 1.0, 200, 100, 0, -1080, 1920, 1080, 900, &w) == 1);
    assert(w.x0 == 50 && w.y0 == 20 && w.x1 == 1920 && w.y1 == 320);

    // Full-screen floating overlay excluded, non-fullscreen floating window kept.
    int32_t floating = (int32_t)CGWindowLevelForKey(kCGFloatingWindowLevelKey);
    assert(pinshot_map_cg_window_to_screen(0, 0, 1440, 900, floating, 1.0, 200, 100, 0, 0, 1440, 900, 900, &w) == 0);
    assert(pinshot_map_cg_window_to_screen(20, 20, 300, 200, floating, 1.0, 200, 100, 0, 0, 1440, 900, 900, &w) == 1);
    assert(w.layer == floating);

    // Window accessor bridge checks.
    PinshotWindowRect arr[1] = { w };
    PinshotScreenResult res = { .status = PINSHOT_SCREEN_OK, .windows = arr, .window_count = 1u };
    uint64_t handle = (uintptr_t)&res;
    assert(pinshot_screen_window_count(handle) == 1u);
    int64_t row[5] = { 0 };
    assert(pinshot_screen_window_get(handle, 0u, row, 5u) == 1);
    assert(row[0] == 20 && row[1] == 20 && row[2] == 320 && row[3] == 220 && row[4] == floating);
    assert(pinshot_screen_window_get(handle, 1u, row, 5u) == 0);
    assert(pinshot_screen_window_get(handle, 0u, row, 4u) == 0);
}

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
        check_window_mapping();
        puts("ok: generated screen RGBA, orientation, alpha, short buffer and window mapping");
    }
}
