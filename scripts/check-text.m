// Standalone generated-image checks for pinshot/text.m. No screen capture, clipboard, or
// external assets are accessed.
#include "../pinshot/text.m"

#include <assert.h>
#include <stdio.h>
#include <string.h>

typedef struct {
    size_t lit;
    size_t partial;
    size_t opaque;
    size_t min_x;
    size_t min_y;
    size_t max_x;
    size_t max_y;
} Ink;

static Ink inspect(const uint8_t *rgba, uint32_t width, uint32_t height) {
    Ink ink = {0};
    ink.min_x = width;
    ink.min_y = height;
    for (uint32_t y = 0u; y < height; y++) {
        for (uint32_t x = 0u; x < width; x++) {
            const uint8_t *px = rgba + ((size_t)y * width + x) * 4u;
            uint8_t alpha = px[3];
            if (alpha == 0u) continue;
            ink.lit++;
            if (alpha == 255u) ink.opaque++;
            else ink.partial++;
            if (x < ink.min_x) ink.min_x = x;
            if (y < ink.min_y) ink.min_y = y;
            if (x > ink.max_x) ink.max_x = x;
            if (y > ink.max_y) ink.max_y = y;
        }
    }
    return ink;
}

static void assert_straight(const uint8_t *rgba, uint32_t width, uint32_t height, uint32_t rgb) {
    uint8_t red = (uint8_t)((rgb >> 16) & 0xFFu);
    uint8_t green = (uint8_t)((rgb >> 8) & 0xFFu);
    uint8_t blue = (uint8_t)(rgb & 0xFFu);
    size_t count = (size_t)width * height;
    for (size_t i = 0u; i < count; i++) {
        const uint8_t *px = rgba + i * 4u;
        if (px[3] == 0u) {
            assert(px[0] == 0u && px[1] == 0u && px[2] == 0u);
        } else {
            assert(px[0] == red && px[1] == green && px[2] == blue);
        }
    }
}

static void assert_guard(const uint8_t *buffer, size_t offset, size_t total, uint8_t value) {
    for (size_t i = offset; i < total; i++) assert(buffer[i] == value);
}

static void draw_ok(const char *text, uint32_t font_px, uint32_t rgb, uint8_t *out,
    uint64_t capacity, uint32_t width, uint32_t height) {
    assert(pinshot_text_draw((const uint8_t *)text, (uint64_t)strlen(text), font_px, rgb, out,
        capacity, width, height) == 1);
}

static void test_validation(void) {
    uint8_t buffer[64];
    memset(buffer, 0xA7, sizeof(buffer));
    const uint8_t a = (uint8_t)'A';
    const uint8_t invalid[] = {0xFFu, 0xFEu};
    const uint8_t truncated[] = {0xE4u, 0xB8u};
    const uint8_t newline[] = {'a', '\n', 'b'};
    const uint8_t carriage[] = {'a', '\r', 'b'};
    const uint8_t nul[] = {'a', 0u, 'b'};
    const uint8_t spaces[] = {' ', ' ', ' '};

    // Valid baseline for comparisons.
    assert(pinshot_text_draw(&a, 1u, 16u, 0xFF0000u, buffer, sizeof(buffer), 4u, 4u) == 1);
    memset(buffer, 0xA7, sizeof(buffer));

    assert(pinshot_text_draw(NULL, 1u, 16u, 0xFF0000u, buffer, sizeof(buffer), 4u, 4u) == 0);
    assert(pinshot_text_draw(&a, 1u, 16u, 0xFF0000u, NULL, sizeof(buffer), 4u, 4u) == 0);
    assert(pinshot_text_draw(&a, 0u, 16u, 0xFF0000u, buffer, sizeof(buffer), 4u, 4u) == 0);
    assert(pinshot_text_draw(&a, PINSHOT_TEXT_MAX_BYTES + 1u, 16u, 0xFF0000u, buffer,
        sizeof(buffer), 4u, 4u) == 0);
    assert(pinshot_text_draw(invalid, sizeof(invalid), 16u, 0xFF0000u, buffer, sizeof(buffer),
        4u, 4u) == 0);
    assert(pinshot_text_draw(truncated, sizeof(truncated), 16u, 0xFF0000u, buffer, sizeof(buffer),
        4u, 4u) == 0);
    assert(pinshot_text_draw(newline, sizeof(newline), 16u, 0xFF0000u, buffer, sizeof(buffer),
        4u, 4u) == 0);
    assert(pinshot_text_draw(carriage, sizeof(carriage), 16u, 0xFF0000u, buffer, sizeof(buffer),
        4u, 4u) == 0);
    assert(pinshot_text_draw(nul, sizeof(nul), 16u, 0xFF0000u, buffer, sizeof(buffer), 4u, 4u)
        == 0);
    assert(pinshot_text_draw(&a, 1u, 0u, 0xFF0000u, buffer, sizeof(buffer), 4u, 4u) == 0);
    assert(pinshot_text_draw(&a, 1u, PINSHOT_TEXT_MAX_FONT_PX + 1u, 0xFF0000u, buffer,
        sizeof(buffer), 4u, 4u) == 0);
    assert(pinshot_text_draw(&a, 1u, 16u, 0x1000000u, buffer, sizeof(buffer), 4u, 4u) == 0);
    assert(pinshot_text_draw(&a, 1u, 16u, 0xFF0000u, buffer, sizeof(buffer), 0u, 4u) == 0);
    assert(pinshot_text_draw(&a, 1u, 16u, 0xFF0000u, buffer, sizeof(buffer), 4u, 0u) == 0);
    // Pixel cap and overflow checks happen before touching the output.
    assert(pinshot_text_draw(&a, 1u, 16u, 0xFF0000u, buffer, UINT64_MAX, UINT32_MAX, UINT32_MAX)
        == 0);
    // One byte short (4x4x4 - 1), and every failure leaves the buffer untouched.
    assert(pinshot_text_draw(&a, 1u, 16u, 0xFF0000u, buffer, 63u, 4u, 4u) == 0);
    assert_guard(buffer, 0u, sizeof(buffer), 0xA7u);
    // Malformed color leaves the buffer untouched too.
    assert(pinshot_text_draw(&a, 1u, 16u, 0xFF112233u, buffer, sizeof(buffer), 4u, 4u) == 0);
    assert_guard(buffer, 0u, sizeof(buffer), 0xA7u);
    // Space-only content is still a valid single line: succeeds and produces no ink.
    assert(pinshot_text_draw(spaces, sizeof(spaces), 16u, 0xFF0000u, buffer, sizeof(buffer), 4u,
        4u) == 1);
    for (size_t i = 0u; i < sizeof(buffer); i++) assert(buffer[i] == 0u);
    puts("ok: input validation, untouched failures, space-only clear");
}

static void test_latin_and_color(void) {
    const uint32_t width = 160u;
    const uint32_t height = 96u;
    const size_t needed = (size_t)width * height * 4u;
    uint8_t buffer[160u * 96u * 4u + 16u];
    uint8_t other[160u * 96u * 4u];
    const char *text = "Hello";
    uint32_t rgb = 0x1E90FFu;

    memset(buffer, 0xCD, sizeof(buffer));
    draw_ok(text, 32u, rgb, buffer, sizeof(buffer), width, height);
    assert_guard(buffer, needed, sizeof(buffer), 0xCDu);
    assert_straight(buffer, width, height, rgb);
    Ink ink = inspect(buffer, width, height);
    assert(ink.lit > 0u && ink.opaque > 0u && ink.partial > 0u);
    // Tight upper-left anchoring, leaving empty space right and below.
    assert(ink.min_x <= 1u && ink.min_y <= 1u);
    assert(ink.max_x < width / 2u && ink.max_y < height / 2u);
    assert(ink.max_x >= 55u && ink.max_y >= 18u);

    // Different color changes RGB only; the alpha mask is identical.
    memset(other, 0xEE, sizeof(other));
    uint32_t rgb2 = 0xA1B2C3u;
    draw_ok(text, 32u, rgb2, other, sizeof(other), width, height);
    assert_straight(other, width, height, rgb2);
    for (size_t i = 0u; i < (size_t)width * height; i++) {
        assert(buffer[i * 4u + 3u] == other[i * 4u + 3u]);
    }
    puts("ok: Latin ink anchored upper-left, alpha mask, straight RGBA, colorization");
}

static void test_chinese_and_mixed(void) {
    const uint32_t width = 260u;
    const uint32_t height = 72u;
    const size_t needed = (size_t)width * height * 4u;
    uint8_t buffer[260u * 72u * 4u + 24u];
    uint8_t mixed[340u * 72u * 4u];
    const char *chinese = "中文测试";
    uint32_t rgb = 0xCC5522u;

    memset(buffer, 0x5A, sizeof(buffer));
    draw_ok(chinese, 32u, rgb, buffer, sizeof(buffer), width, height);
    assert_guard(buffer, needed, sizeof(buffer), 0x5Au);
    assert_straight(buffer, width, height, rgb);
    Ink ink = inspect(buffer, width, height);
    assert(ink.lit > 0u && ink.opaque > 0u && ink.partial > 0u);
    assert(ink.min_x <= 1u && ink.min_y <= 1u);
    assert(ink.max_x < width / 2u && ink.max_y < height / 2u);
    // Four CJK glyphs are roughly one em wide each; missing-glyph boxes would not be this wide.
    assert(ink.max_x - ink.min_x + 1u > 80u);

    const char *text = "Pinshot 标注123";
    draw_ok(text, 32u, 0x33AA77u, mixed, sizeof(mixed), 340u, 72u);
    assert_straight(mixed, 340u, 72u, 0x33AA77u);
    Ink mix_ink = inspect(mixed, 340u, 72u);
    assert(mix_ink.lit > 0u && mix_ink.min_x <= 1u && mix_ink.min_y <= 1u);
    // Mixed string must be wider than the four-character Chinese string.
    assert(mix_ink.max_x - mix_ink.min_x + 1u > 180u);
    puts("ok: Chinese fallback and mixed Chinese/Latin line rendering");
}

static void test_orientation(void) {
    const uint32_t width = 96u;
    const uint32_t height = 96u;
    uint8_t buffer[96u * 96u * 4u];
    draw_ok("L", 64u, 0xFFFFFFu, buffer, sizeof(buffer), width, height);
    Ink ink = inspect(buffer, width, height);
    assert(ink.lit > 0u);
    assert(ink.min_x <= 1u && ink.min_y <= 1u);
    const uint8_t *pixels = buffer;
    size_t top_max_x = 0u;
    size_t bottom_max_x = 0u;
    size_t top_span = 0u;
    size_t bottom_span = 0u;
    size_t quarter = (ink.max_y - ink.min_y + 1u) / 4u;
    if (quarter == 0u) quarter = 1u;
    for (size_t y = ink.min_y; y < ink.min_y + quarter; y++) {
        size_t row_min = width;
        size_t row_max = 0u;
        for (size_t x = 0u; x < width; x++) {
            if (pixels[(y * width + x) * 4u + 3u] == 0u) continue;
            if (x < row_min) row_min = x;
            if (x > row_max) row_max = x;
        }
        if (row_min <= row_max) {
            if (row_max > top_max_x) top_max_x = row_max;
            if (row_max - row_min + 1u > top_span) top_span = row_max - row_min + 1u;
        }
    }
    size_t bottom_start = ink.max_y >= quarter ? ink.max_y + 1u - quarter : 0u;
    for (size_t y = bottom_start; y <= ink.max_y; y++) {
        size_t row_min = width;
        size_t row_max = 0u;
        for (size_t x = 0u; x < width; x++) {
            if (pixels[(y * width + x) * 4u + 3u] == 0u) continue;
            if (x < row_min) row_min = x;
            if (x > row_max) row_max = x;
        }
        if (row_min <= row_max) {
            if (row_max > bottom_max_x) bottom_max_x = row_max;
            if (row_max - row_min + 1u > bottom_span) bottom_span = row_max - row_min + 1u;
        }
    }
    // Upright "L" has a narrow stem on top and a wide foot at the bottom; a vertical flip swaps
    // these proportions.
    assert(top_span > 0u && bottom_span > top_span * 2u);
    assert(bottom_max_x > top_max_x + 8u);
    puts("ok: upright glyph orientation (L foot at bottom, not flipped)");
}

static void test_clipping(void) {
    const char *text = "裁剪对齐中文English";
    const uint32_t big_w = 360u;
    const uint32_t big_h = 96u;
    const uint32_t small_w = 64u;
    const uint32_t small_h = 24u;
    const size_t small_needed = (size_t)small_w * small_h * 4u;
    uint8_t big[360u * 96u * 4u];
    uint8_t small[64u * 24u * 4u + 16u];
    uint32_t rgb = 0x33AA77u;

    draw_ok(text, 32u, rgb, big, sizeof(big), big_w, big_h);
    memset(small, 0x91, sizeof(small));
    draw_ok(text, 32u, rgb, small, sizeof(small), small_w, small_h);
    assert_guard(small, small_needed, sizeof(small), 0x91u);
    assert_straight(small, small_w, small_h, rgb);
    Ink ink = inspect(small, small_w, small_h);
    assert(ink.lit > 0u && ink.min_x <= 1u && ink.min_y <= 1u);
    // The clipped canvas equals the top-left crop of the unclipped rendering.
    for (uint32_t y = 0u; y < small_h; y++) {
        const uint8_t *big_row = big + (size_t)y * big_w * 4u;
        const uint8_t *small_row = small + (size_t)y * small_w * 4u;
        assert(memcmp(big_row, small_row, (size_t)small_w * 4u) == 0);
    }
    puts("ok: right/bottom clipping matches top-left crop without overwriting guards");
}

static void test_large_string(void) {
    const char *text = "中";
    const uint32_t width = 4096u;
    const uint32_t height = 4096u;
    size_t needed = (size_t)width * height * 4u;
    uint8_t *buffer = (uint8_t *)malloc(needed);
    assert(buffer);
    draw_ok(text, 512u, 0xFFFFFFu, buffer, needed, width, height);
    Ink ink = inspect(buffer, width, height);
    assert(ink.lit > 0u && ink.min_x <= 1u && ink.min_y <= 1u);
    free(buffer);
    puts("ok: large canvas and large font boundary");
}

static void report_size(const char *text, uint32_t font_px) {
    const uint32_t width = 512u;
    const uint32_t height = 192u;
    uint8_t buffer[512u * 192u * 4u];
    draw_ok(text, font_px, 0xFFFFFFu, buffer, sizeof(buffer), width, height);
    Ink ink = inspect(buffer, width, height);
    assert(ink.lit > 0u);
    printf("measure: \"%s\" font=%u ink=%zux%zu origin=(%zu,%zu) recommended=%zux%zu\n",
        text, font_px, ink.max_x - ink.min_x + 1u, ink.max_y - ink.min_y + 1u,
        ink.min_x, ink.min_y, ink.max_x + 2u, ink.max_y + 2u);
}

int main(void) {
    @autoreleasepool {
        test_validation();
        test_latin_and_color();
        test_chinese_and_mixed();
        test_orientation();
        test_clipping();
        test_large_string();
        puts("ok: independent generated text checks passed");
        report_size("Hello", 32u);
        report_size("中文测试", 32u);
        report_size("Pinshot 标注123", 32u);
        report_size("L", 64u);
    }
    return 0;
}
