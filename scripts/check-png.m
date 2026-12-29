// Offline native checks for pkg/pinclip/png_native.m. Uses only generated images.
#import "../pkg/pinclip/png_native.m"
#include <assert.h>
#include <stdio.h>
#include <string.h>

#define CHECK_PNG_MAX_BYTES (64u * 1024u * 1024u)
static const uint8_t PNG_SIG[8] = {0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a};

static uint8_t *encode_png(const uint8_t *rgba, size_t rgba_len, uint32_t w, uint32_t h, size_t *out_len) {
    uint64_t handle = pinshot_png_encode_rgba(rgba, rgba_len, w, h, CHECK_PNG_MAX_BYTES);
    assert(handle != 0u);
    uint64_t len = pinshot_png_len(handle);
    assert(len > 8u && len <= CHECK_PNG_MAX_BYTES);
    uint8_t *png = (uint8_t *)malloc((size_t)len);
    assert(png != NULL);
    assert(pinshot_png_copy(handle, png, (size_t)len) == 1);
    assert(pinshot_png_copy(handle, png, (size_t)len - 1u) == 0);
    assert(pinshot_png_copy(handle, png, (size_t)len + 1u) == 0);
    assert(pinshot_png_copy(handle, NULL, (size_t)len) == 0);
    pinshot_png_free(handle);
    *out_len = (size_t)len;
    return png;
}

static void assert_png_roundtrip(const uint8_t *rgba, uint32_t w, uint32_t h, const char *name) {
    size_t rgba_len = (size_t)w * (size_t)h * 4u;
    size_t png_len = 0;
    uint8_t *png = encode_png(rgba, rgba_len, w, h, &png_len);
    assert(memcmp(png, PNG_SIG, sizeof(PNG_SIG)) == 0);

    CFDataRef data = CFDataCreate(kCFAllocatorDefault, png, (CFIndex)png_len);
    assert(data != NULL);
    CGImageSourceRef src = CGImageSourceCreateWithData(data, NULL);
    assert(src != NULL);
    CGImageRef img = CGImageSourceCreateImageAtIndex(src, 0u, NULL);
    assert(img != NULL);
    assert(CGImageGetWidth(img) == (size_t)w);
    assert(CGImageGetHeight(img) == (size_t)h);

    CGDataProviderRef provider = CGImageGetDataProvider(img);
    assert(provider != NULL);
    CFDataRef raw = CGDataProviderCopyData(provider);
    assert(raw != NULL);
    size_t row_bytes = (size_t)w * 4u;
    size_t bpr = CGImageGetBytesPerRow(img);
    assert(bpr >= row_bytes);
    const uint8_t *raw_bytes = CFDataGetBytePtr(raw);
    assert(raw_bytes != NULL);
    assert((size_t)CFDataGetLength(raw) >= bpr * (size_t)h);

    CGImageAlphaInfo alpha_info = CGImageGetAlphaInfo(img);
    bool skip_last = alpha_info == kCGImageAlphaNoneSkipLast;
    for (uint32_t y = 0u; y < h; y++) {
        const uint8_t *row = raw_bytes + (size_t)y * bpr;
        const uint8_t *expected = rgba + (size_t)y * row_bytes;
        if (skip_last) {
            for (uint32_t x = 0u; x < w; x++) {
                size_t i = (size_t)x * 4u;
                assert(row[i] == expected[i]);
                assert(row[i + 1u] == expected[i + 1u]);
                assert(row[i + 2u] == expected[i + 2u]);
                assert(expected[i + 3u] == 0xffu);
            }
        } else {
            assert(memcmp(row, expected, row_bytes) == 0);
        }
    }

    CFRelease(raw);
    CGImageRelease(img);
    CFRelease(src);
    CFRelease(data);
    free(png);
    printf("ok: %s (%ux%u, %zu bytes)\n", name, w, h, png_len);
}

static void fill_pattern(uint8_t *rgba, uint32_t w, uint32_t h, bool opaque) {
    for (uint32_t y = 0u; y < h; y++) {
        for (uint32_t x = 0u; x < w; x++) {
            size_t i = ((size_t)y * (size_t)w + (size_t)x) * 4u;
            rgba[i] = (uint8_t)((x * 7u + y * 3u) & 0xffu);
            rgba[i + 1u] = (uint8_t)((x * 2u + y * 11u) & 0xffu);
            rgba[i + 2u] = (uint8_t)((x * 13u + y * 5u) & 0xffu);
            rgba[i + 3u] = opaque ? 0xffu : (uint8_t)((x * 17u + y * 29u) & 0xffu);
        }
    }
}

int main(void) {
    @autoreleasepool {
        // Opaque 4x4 exercises the RGBX (alpha-none-skip-last) fast path.
        uint8_t opaque4[4u * 4u * 4u];
        fill_pattern(opaque4, 4u, 4u, true);
        assert_png_roundtrip(opaque4, 4u, 4u, "opaque 4x4");

        // Straight-alpha semi-transparent and fully transparent pixels.
        uint8_t mixed[2u * 2u * 4u] = {
            255u, 0u, 128u, 128u,
            0u, 0u, 0u, 0u,
            10u, 200u, 50u, 255u,
            1u, 2u, 3u, 4u,
        };
        assert_png_roundtrip(mixed, 2u, 2u, "mixed straight RGBA");

        // 1x1 opaque and 1x1 translucent.
        uint8_t one_opaque[4] = {17u, 34u, 51u, 255u};
        assert_png_roundtrip(one_opaque, 1u, 1u, "1x1 opaque");
        uint8_t one_semi[4] = {255u, 0u, 128u, 128u};
        assert_png_roundtrip(one_semi, 1u, 1u, "1x1 semi-transparent");

        // Odd dimensions with varying alpha.
        uint8_t odd[37u * 23u * 4u];
        fill_pattern(odd, 37u, 23u, false);
        assert_png_roundtrip(odd, 37u, 23u, "odd 37x23 RGBA");

        // Invalid inputs and overflow/failure paths.
        uint8_t small_px[16] = {
            255u, 0u, 0u, 255u,
            0u, 255u, 0u, 255u,
            0u, 0u, 255u, 255u,
            255u, 255u, 255u, 255u,
        };
        assert(pinshot_png_encode_rgba(NULL, sizeof(small_px), 2u, 2u, CHECK_PNG_MAX_BYTES) == 0u);
        assert(pinshot_png_encode_rgba(small_px, sizeof(small_px), 0u, 2u, CHECK_PNG_MAX_BYTES) == 0u);
        assert(pinshot_png_encode_rgba(small_px, sizeof(small_px), 2u, 0u, CHECK_PNG_MAX_BYTES) == 0u);
        assert(pinshot_png_encode_rgba(small_px, sizeof(small_px) - 1u, 2u, 2u, CHECK_PNG_MAX_BYTES) == 0u);
        assert(pinshot_png_encode_rgba(small_px, sizeof(small_px), 2u, 2u, 0u) == 0u);
        assert(pinshot_png_len(0u) == 0u);
        assert(pinshot_png_copy(0u, small_px, sizeof(small_px)) == 0);
        pinshot_png_free(0u);

        size_t exact_len = 0;
        uint8_t *png = encode_png(small_px, sizeof(small_px), 2u, 2u, &exact_len);
        assert(exact_len > 8u);
        assert(pinshot_png_encode_rgba(small_px, sizeof(small_px), 2u, 2u, (uint64_t)exact_len - 1u) == 0u);
        free(png);

        // Large 1600x900 encode + free completes cleanly.
        uint32_t lw = 1600u, lh = 900u;
        size_t large_len = (size_t)lw * (size_t)lh * 4u;
        uint8_t *large = (uint8_t *)malloc(large_len);
        assert(large != NULL);
        fill_pattern(large, lw, lh, false);
        assert_png_roundtrip(large, lw, lh, "large 1600x900 RGBA");
        free(large);
        puts("ok: native ImageIO PNG encoder checks");
    }
    return 0;
}
