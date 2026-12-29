// Exercise only bitmap conversion, offline native frame helpers and window coordinate mapping,
// never system capture or TCC.
#import "../pkg/capture/screen.m"
#include <assert.h>
#include <mach/mach.h>
#include <string.h>

static CGImageRef make_image(const uint8_t *pixels, size_t w, size_t h) {
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    assert(cs);
    CGContextRef ctx = CGBitmapContextCreate((void *)pixels, w, h, 8u, w * 4u, cs,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    assert(ctx);
    CGImageRef image = CGBitmapContextCreateImage(ctx);
    assert(image);
    CGContextRelease(ctx);
    CGColorSpaceRelease(cs);
    return image;
}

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

static void check_legacy_generated_rgba(void) {
    uint8_t bytes[16] = {255,0,0,255, 0,255,0,255, 0,0,128,128, 0,0,0,0};
    CGImageRef image = make_image(bytes, 2, 2);
    PinshotScreenResult res = {.image = image, .width = 2, .height = 2};
    uint64_t handle = (uintptr_t)&res;
    uint8_t out[16] = {0};
    assert(pinshot_screen_copy_pixels(handle, out, sizeof(out)) == 0);
    uint8_t expected[16] = {255,0,0,255, 0,255,0,255, 0,0,255,128, 0,0,0,0};
    assert(memcmp(out, expected, sizeof(out)) == 0);
    assert(pinshot_screen_copy_pixels(handle, out, sizeof(out) - 1) != 0);
    assert(memcmp(out, expected, sizeof(out)) == 0);
    CGImageRelease(image);
}

static void check_rasterize_and_crop(void) {
    uint8_t pixels[4u * 3u * 4u];
    for (size_t y = 0u; y < 3u; y++) {
        for (size_t x = 0u; x < 4u; x++) {
            uint8_t *px = pixels + (y * 4u + x) * 4u;
            px[0] = (uint8_t)(10u + x * 30u);
            px[1] = (uint8_t)(20u + y * 50u);
            px[2] = (uint8_t)(30u + (uint8_t)(x + y * 4u) * 7u);
            px[3] = 255u;
        }
    }
    CGImageRef image = make_image(pixels, 4u, 3u);

    PinshotScreenResult res = {0};
    res.image = CGImageRetain(image);
    assert(pinshot_screen_rasterize_image(&res, image) == PINSHOT_SCREEN_OK);
    assert(res.pixels != NULL && res.mapped_len == sizeof(pixels));
    assert(res.image == NULL);
    assert(res.width == 4u && res.height == 3u);
    assert(res.status == PINSHOT_SCREEN_OK);
    uint64_t handle = (uintptr_t)&res;

    uint8_t out[sizeof(pixels)] = {0};
    assert(pinshot_screen_copy_pixels(handle, out, sizeof(out)) == PINSHOT_SCREEN_OK);
    assert(memcmp(out, pixels, sizeof(out)) == 0);
    assert(pinshot_screen_copy_pixels(handle, out, sizeof(out) - 1u) != PINSHOT_SCREEN_OK);

    // Exact sub-rect copy from (1,1) size 2x2.
    uint8_t crop[16u] = {0};
    assert(pinshot_screen_crop_rgba(handle, 1u, 1u, 2u, 2u, crop, sizeof(crop)) == PINSHOT_SCREEN_OK);
    uint8_t expected[16u];
    memcpy(expected, pixels + (1u * 4u + 1u) * 4u, 8u);
    memcpy(expected + 8u, pixels + (2u * 4u + 1u) * 4u, 8u);
    assert(memcmp(crop, expected, sizeof(crop)) == 0);

    // Boundary, empty, overflow, short/long buffer, null and invalid status checks.
    assert(pinshot_screen_crop_rgba(handle, 3u, 0u, 2u, 1u, crop, 8u) != PINSHOT_SCREEN_OK);
    assert(pinshot_screen_crop_rgba(handle, 0u, 2u, 1u, 2u, crop, 8u) != PINSHOT_SCREEN_OK);
    assert(pinshot_screen_crop_rgba(handle, 0u, 0u, 0u, 1u, crop, 16u) != PINSHOT_SCREEN_OK);
    assert(pinshot_screen_crop_rgba(handle, 0u, 0u, 1u, 0u, crop, 16u) != PINSHOT_SCREEN_OK);
    assert(pinshot_screen_crop_rgba(handle, UINT32_MAX, 0u, 2u, 1u, crop, 16u) != PINSHOT_SCREEN_OK);
    assert(pinshot_screen_crop_rgba(handle, 0u, 0u, 1u, 1u, crop, 3u) != PINSHOT_SCREEN_OK);
    assert(pinshot_screen_crop_rgba(handle, 0u, 0u, 1u, 1u, crop, 5u) != PINSHOT_SCREEN_OK);
    assert(pinshot_screen_crop_rgba(handle, 0u, 0u, 1u, 1u, NULL, 4u) != PINSHOT_SCREEN_OK);
    assert(pinshot_screen_crop_rgba(0u, 0u, 0u, 1u, 1u, crop, 4u) != PINSHOT_SCREEN_OK);
    assert(pinshot_screen_crop_rgba(handle, 0u, 0u, 0x40000000u, 4u, crop, 16u) != PINSHOT_SCREEN_OK);
    res.status = PINSHOT_SCREEN_ERR_FAILED;
    assert(pinshot_screen_crop_rgba(handle, 0u, 0u, 1u, 1u, crop, 4u) != PINSHOT_SCREEN_OK);
    res.status = PINSHOT_SCREEN_OK;

    // Upload rejects zero host/slot and returns 0 without a real UI runtime.
    assert(pinshot_screen_upload_external(handle, 0u, 1u) == 0);
    assert(pinshot_screen_upload_external(handle, 1u, 0u) == 0);
    assert(pinshot_screen_upload_external(handle, 1u, 2u) == 0);
    assert(pinshot_screen_upload_external(handle, 0u, 0u) == 0);

    // Rasterize rejects a null image and leaves no mapped buffer behind.
    PinshotScreenResult bad = {0};
    assert(pinshot_screen_rasterize_image(&bad, NULL) != PINSHOT_SCREEN_OK);
    assert(bad.pixels == NULL && bad.mapped_len == 0u);
    assert(pinshot_screen_rasterize_image(NULL, image) != PINSHOT_SCREEN_OK);

    munmap(res.pixels, res.mapped_len);
    CGImageRelease(image);
}

static void fill_card(uint8_t *buf, size_t fw, size_t fh,
    size_t cx0, size_t cy0, size_t cx1, size_t cy1) {
    for (size_t y = 0u; y < fh; y++) {
        for (size_t x = 0u; x < fw; x++) {
            int inside = x >= cx0 && x < cx1 && y >= cy0 && y < cy1;
            uint8_t *px = buf + (y * fw + x) * 4u;
            px[0] = inside ? 240u : 30u;
            px[1] = inside ? 240u : 35u;
            px[2] = inside ? 245u : 45u;
            px[3] = 255u;
        }
    }
}

static void check_snap_edge(void) {
    const size_t fw = 200u, fh = 150u, len = fw * fh * 4u;
    uint8_t *pixels = malloc(len);
    assert(pixels);
    fill_card(pixels, fw, fh, 80u, 40u, 160u, 110u);
    CGImageRef image = make_image(pixels, fw, fh);

    PinshotScreenResult res = {0};
    assert(pinshot_screen_rasterize_image(&res, image) == PINSHOT_SCREEN_OK);
    uint64_t handle = (uintptr_t)&res;

    // Vertical sharp edges at x=80 and x=160.
    assert(pinshot_screen_snap_edge(handle, 1, 200, 150, 158, 30, 120, 4) == 160);
    assert(pinshot_screen_snap_edge(handle, 1, 200, 150, 82, 30, 120, 4) == 80);
    // Radius bounds: 2pt misses x=160 from 155, 6pt reaches it.
    assert(pinshot_screen_snap_edge(handle, 1, 200, 150, 155, 30, 120, 2) == -1);
    assert(pinshot_screen_snap_edge(handle, 1, 200, 150, 155, 30, 120, 6) == 160);
    // Horizontal sharp edges at y=40 and y=110.
    assert(pinshot_screen_snap_edge(handle, 0, 200, 150, 38, 60, 180, 4) == 40);
    assert(pinshot_screen_snap_edge(handle, 0, 200, 150, 112, 60, 180, 4) == 110);
    assert(pinshot_screen_snap_edge(handle, 0, 200, 150, 105, 60, 180, 2) == -1);

    // Invalid inputs and too-short spans return -1.
    assert(pinshot_screen_snap_edge(0u, 1, 200, 150, 158, 30, 120, 4) == -1);
    assert(pinshot_screen_snap_edge(handle, 1, 0, 150, 158, 30, 120, 4) == -1);
    assert(pinshot_screen_snap_edge(handle, 1, 200, 0, 158, 30, 120, 4) == -1);
    assert(pinshot_screen_snap_edge(handle, 1, 200, 150, 158, 30, 120, 0) == -1);
    assert(pinshot_screen_snap_edge(handle, 1, 200, 150, 158, 30, 120, -3) == -1);
    assert(pinshot_screen_snap_edge(handle, 1, 200, 150, 158, 30, 32, 4) == -1);

    munmap(res.pixels, res.mapped_len);
    CGImageRelease(image);
    free(pixels);

    // Flat frame has no strong gradient edge.
    const size_t flat_w = 64u, flat_h = 64u, flat_len = flat_w * flat_h * 4u;
    uint8_t *flat = malloc(flat_len);
    assert(flat);
    memset(flat, 120, flat_len);
    for (size_t i = 3u; i < flat_len; i += 4u) {
        flat[i] = 255u;
    }
    CGImageRef flat_image = make_image(flat, flat_w, flat_h);
    PinshotScreenResult flat_res = {0};
    assert(pinshot_screen_rasterize_image(&flat_res, flat_image) == PINSHOT_SCREEN_OK);
    uint64_t flat_handle = (uintptr_t)&flat_res;
    assert(pinshot_screen_snap_edge(flat_handle, 1, 64, 64, 30, 10, 50, 4) == -1);
    assert(pinshot_screen_snap_edge(flat_handle, 0, 64, 64, 30, 10, 50, 4) == -1);
    munmap(flat_res.pixels, flat_res.mapped_len);
    CGImageRelease(flat_image);
    free(flat);

    // 2x Retina frame: logical 200x150, pixels 400x300 with card at (160,80)-(320,220).
    const size_t fw2 = 400u, fh2 = 300u, len2 = fw2 * fh2 * 4u;
    uint8_t *pixels2 = malloc(len2);
    assert(pixels2);
    fill_card(pixels2, fw2, fh2, 160u, 80u, 320u, 220u);
    CGImageRef image2 = make_image(pixels2, fw2, fh2);
    PinshotScreenResult res2 = {0};
    assert(pinshot_screen_rasterize_image(&res2, image2) == PINSHOT_SCREEN_OK);
    uint64_t handle2 = (uintptr_t)&res2;
    assert(pinshot_screen_snap_edge(handle2, 1, 200, 150, 158, 30, 120, 4) == 160);
    assert(pinshot_screen_snap_edge(handle2, 0, 200, 150, 38, 60, 180, 4) == 40);
    munmap(res2.pixels, res2.mapped_len);
    CGImageRelease(image2);
    free(pixels2);
}

static uint64_t phys_footprint_bytes(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    kern_return_t kr = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count);
    assert(kr == KERN_SUCCESS);
    return (uint64_t)info.phys_footprint;
}

static void check_mmap_release_footprint(void) {
    const size_t w = 2048u, h = 1024u, len = w * h * 4u;
    uint8_t *src = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(src != MAP_FAILED);
    memset(src, 0xFF, len);
    CGImageRef big = make_image(src, w, h);

    // Warm rasterization paths before recording the footprint baseline.
    PinshotScreenResult *warm = calloc(1u, sizeof(*warm));
    assert(warm);
    assert(pinshot_screen_rasterize_image(warm, big) == PINSHOT_SCREEN_OK);
    pinshot_screen_free((uintptr_t)warm);

    uint64_t before = phys_footprint_bytes();
    PinshotScreenResult *res = calloc(1u, sizeof(*res));
    assert(res);
    assert(pinshot_screen_rasterize_image(res, big) == PINSHOT_SCREEN_OK);
    assert(res->pixels != NULL && res->mapped_len == len);
    assert(res->image == NULL && res->width == w && res->height == h);
    uint64_t during = phys_footprint_bytes();
    assert(during > before + len / 2u);

    pinshot_screen_free((uintptr_t)res);
    uint64_t after = phys_footprint_bytes();
    assert(after + len / 2u < during);
    assert(after < before + 2u * 1024u * 1024u);

    CGImageRelease(big);
    munmap(src, len);
}

int main(void) {
    @autoreleasepool {
        check_legacy_generated_rgba();
        check_window_mapping();
        check_rasterize_and_crop();
        check_snap_edge();
        check_mmap_release_footprint();
        puts("ok: generated screen RGBA, mmap rasterize/crop/snap, footprint release and window mapping");
    }
}
