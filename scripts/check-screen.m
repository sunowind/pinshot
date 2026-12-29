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


static void check_underdrawn_detection(void) {
    assert(pinshot_screen_is_underdrawn(0u) == 1);
    PinshotScreenResult empty = {0};
    assert(pinshot_screen_is_underdrawn((uintptr_t)&empty) == 1);

    uint8_t transparent[4u * 4u * 4u] = {0};
    PinshotScreenResult tr = { .pixels = transparent, .width = 4u, .height = 4u };
    assert(pinshot_screen_is_underdrawn((uintptr_t)&tr) == 1);
    PinshotScreenResult zero_w = { .pixels = transparent, .width = 0u, .height = 4u };
    assert(pinshot_screen_is_underdrawn((uintptr_t)&zero_w) == 1);

    // All-transparent pixels stay transparent even with nonzero RGB noise.
    uint8_t ghost[4u * 4u * 4u];
    for (size_t i = 0u; i < sizeof(ghost); i += 4u) {
        ghost[i] = 200u;
        ghost[i + 1u] = 10u;
        ghost[i + 2u] = 1u;
        ghost[i + 3u] = 0u;
    }
    PinshotScreenResult gh = { .pixels = ghost, .width = 4u, .height = 4u };
    assert(pinshot_screen_is_underdrawn((uintptr_t)&gh) == 1);

    uint8_t black[4u * 4u * 4u];
    for (size_t i = 0u; i < sizeof(black); i += 4u) {
        black[i] = 0u;
        black[i + 1u] = 0u;
        black[i + 2u] = 8u;
        black[i + 3u] = 255u;
    }
    PinshotScreenResult blk = { .pixels = black, .width = 4u, .height = 4u };
    assert(pinshot_screen_is_underdrawn((uintptr_t)&blk) == 1);

    uint8_t flat[4u * 4u * 4u];
    for (size_t i = 0u; i < sizeof(flat); i += 4u) {
        flat[i] = 120u;
        flat[i + 1u] = 80u;
        flat[i + 2u] = 200u;
        flat[i + 3u] = 255u;
    }
    PinshotScreenResult flt = { .pixels = flat, .width = 4u, .height = 4u };
    assert(pinshot_screen_is_underdrawn((uintptr_t)&flt) == 1);

    // Spread 6 stays flat; spread 7 clears the threshold.
    uint8_t spread6[4u * 4u * 4u];
    uint8_t spread7[4u * 4u * 4u];
    for (size_t i = 0u; i < 16u; i++) {
        uint8_t r6 = i < 8u ? 100u : 106u;
        uint8_t r7 = i < 8u ? 100u : 107u;
        size_t off = i * 4u;
        spread6[off] = r6;
        spread6[off + 1u] = 120u;
        spread6[off + 2u] = 130u;
        spread6[off + 3u] = 255u;
        spread7[off] = r7;
        spread7[off + 1u] = 120u;
        spread7[off + 2u] = 130u;
        spread7[off + 3u] = 255u;
    }
    PinshotScreenResult s6 = { .pixels = spread6, .width = 4u, .height = 4u };
    PinshotScreenResult s7 = { .pixels = spread7, .width = 4u, .height = 4u };
    assert(pinshot_screen_is_underdrawn((uintptr_t)&s6) == 1);
    assert(pinshot_screen_is_underdrawn((uintptr_t)&s7) == 0);

    uint8_t *card = malloc(64u * 64u * 4u);
    assert(card);
    fill_card(card, 64u, 64u, 16u, 16u, 48u, 48u);
    PinshotScreenResult content = { .pixels = card, .width = 64u, .height = 64u };
    assert(pinshot_screen_is_underdrawn((uintptr_t)&content) == 0);
    free(card);
}

static PinshotScreenResult *alloc_mapped_pattern(uint32_t w, uint32_t h, uint8_t seed) {
    PinshotScreenResult *res = calloc(1u, sizeof(PinshotScreenResult));
    assert(res);
    size_t len = (size_t)w * (size_t)h * 4u;
    uint8_t *pixels = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(pixels != MAP_FAILED);
    size_t count = (size_t)w * (size_t)h;
    for (size_t k = 0u; k < count; k++) {
        uint8_t *px = pixels + k * 4u;
        px[0] = (uint8_t)(seed + k * 3u);
        px[1] = (uint8_t)(seed + k * 5u);
        px[2] = (uint8_t)(seed + k * 7u);
        px[3] = 255u;
    }
    res->pixels = pixels;
    res->mapped_len = len;
    res->width = w;
    res->height = h;
    res->status = PINSHOT_SCREEN_OK;
    return res;
}

static void check_screen_set_accessors(void) {
    PinshotScreenResult *a = alloc_mapped_pattern(4u, 3u, 10u);
    PinshotScreenResult *b = alloc_mapped_pattern(2u, 2u, 90u);
    a->x = 0;
    a->y = 0;
    a->pt_width = 4;
    a->pt_height = 3;
    b->x = 100;
    b->y = -20;
    b->pt_width = 2;
    b->pt_height = 2;
    PinshotWindowRect *bwins = calloc(2u, sizeof(PinshotWindowRect));
    assert(bwins);
    bwins[0] = (PinshotWindowRect){ .x0 = 1, .y0 = 2, .x1 = 5, .y1 = 6, .layer = 0 };
    bwins[1] = (PinshotWindowRect){ .x0 = 3, .y0 = 1, .x1 = 9, .y1 = 8, .layer = 3 };
    b->windows = bwins;
    b->window_count = 2u;

    PinshotScreenSet *set = calloc(1u, sizeof(PinshotScreenSet));
    assert(set);
    set->displays = calloc(2u, sizeof(PinshotScreenResult *));
    set->display_ids = calloc(2u, sizeof(CGDirectDisplayID));
    assert(set->displays && set->display_ids);
    set->displays[0] = a;
    set->displays[1] = b;
    set->display_ids[0] = 7u;
    set->display_ids[1] = 42u;
    set->count = 2u;
    set->status = PINSHOT_SCREEN_OK;
    uint64_t sh = (uint64_t)(uintptr_t)set;

    assert(pinshot_screens_status(sh) == PINSHOT_SCREEN_OK);
    assert(pinshot_screens_status(0u) == PINSHOT_SCREEN_ERR_FAILED);
    assert(pinshot_screens_count(sh) == 2u);
    assert(pinshot_screens_count(0u) == 0u);
    assert(pinshot_screens_display_id(sh, 0u) == 7u);
    assert(pinshot_screens_display_id(sh, 1u) == 42u);
    assert(pinshot_screens_display_id(sh, 2u) == 0u);
    assert(pinshot_screens_display_id(0u, 0u) == 0u);
    uint64_t h0 = pinshot_screens_display_handle(sh, 0u);
    uint64_t h1 = pinshot_screens_display_handle(sh, 1u);
    assert(h0 == (uint64_t)(uintptr_t)a);
    assert(h1 == (uint64_t)(uintptr_t)b);
    assert(pinshot_screens_display_handle(sh, 2u) == 0u);
    assert(pinshot_screens_display_handle(0u, 0u) == 0u);

    assert(pinshot_screen_width(h0) == 4u && pinshot_screen_height(h0) == 3u);
    assert(pinshot_screen_x(h0) == 0 && pinshot_screen_y(h0) == 0);
    assert(pinshot_screen_point_width(h0) == 4 && pinshot_screen_point_height(h0) == 3);
    assert(pinshot_screen_width(h1) == 2u && pinshot_screen_height(h1) == 2u);
    assert(pinshot_screen_window_count(h1) == 2u);
    int64_t row[5] = { 0 };
    assert(pinshot_screen_window_get(h1, 1u, row, 5u) == 1);
    assert(row[0] == 3 && row[1] == 1 && row[2] == 9 && row[3] == 8 && row[4] == 3);

    uint8_t crop[16u] = { 0 };
    assert(pinshot_screen_crop_rgba(h0, 1u, 1u, 2u, 2u, crop, sizeof(crop)) == PINSHOT_SCREEN_OK);
    uint8_t expected[16u];
    memcpy(expected, a->pixels + (1u * 4u + 1u) * 4u, 8u);
    memcpy(expected + 8u, a->pixels + (2u * 4u + 1u) * 4u, 8u);
    assert(memcmp(crop, expected, sizeof(crop)) == 0);

    set->status = PINSHOT_SCREEN_ERR_FAILED;
    assert(pinshot_screens_count(sh) == 0u);
    assert(pinshot_screens_display_handle(sh, 0u) == 0u);
    assert(pinshot_screens_display_id(sh, 0u) == 0u);
    set->status = PINSHOT_SCREEN_OK;

    pinshot_screens_free(sh);
    pinshot_screens_free(0u);
}

static void check_screen_set_footprint(void) {
    const size_t w = 2048u, h = 1024u, len = w * h * 4u;
    uint8_t *src = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(src != MAP_FAILED);
    memset(src, 0x7F, len);
    CGImageRef big = make_image(src, w, h);

    PinshotScreenResult *warm = calloc(1u, sizeof(*warm));
    assert(warm);
    assert(pinshot_screen_rasterize_image(warm, big) == PINSHOT_SCREEN_OK);
    pinshot_screen_free((uintptr_t)warm);

    uint64_t before = phys_footprint_bytes();
    PinshotScreenSet *set = calloc(1u, sizeof(PinshotScreenSet));
    assert(set);
    set->displays = calloc(2u, sizeof(PinshotScreenResult *));
    set->display_ids = calloc(2u, sizeof(CGDirectDisplayID));
    assert(set->displays && set->display_ids);
    set->count = 2u;
    set->status = PINSHOT_SCREEN_OK;
    for (uint32_t i = 0u; i < 2u; i++) {
        PinshotScreenResult *res = calloc(1u, sizeof(PinshotScreenResult));
        assert(res);
        assert(pinshot_screen_rasterize_image(res, big) == PINSHOT_SCREEN_OK);
        res->x = (int64_t)i * 2048;
        res->y = 0;
        res->pt_width = 2048;
        res->pt_height = 1024;
        set->displays[i] = res;
        set->display_ids[i] = (CGDirectDisplayID)(i + 1u);
    }
    uint64_t during = phys_footprint_bytes();
    assert(during > before + len);
    pinshot_screens_free((uint64_t)(uintptr_t)set);
    uint64_t after = phys_footprint_bytes();
    assert(after + len < during);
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
        check_underdrawn_detection();
        check_screen_set_accessors();
        check_screen_set_footprint();
        puts("ok: generated screen RGBA, mmap rasterize/crop/snap, underdrawn detection, screen set release and window mapping");
    }
}
