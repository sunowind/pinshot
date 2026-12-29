#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>

#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

// Rasterize one line of UTF-8 text with the macOS system font (including CJK fallback) into a
// top-left-origin, straight RGBA8 buffer. Glyph coverage comes from a CoreText alpha mask; the
// glyph ink bounds are placed flush with the buffer's upper-left corner and anything outside the
// requested width/height is clipped. Transparent pixels are zeroed RGBA; covered pixels carry the
// exact requested 0xRRGGBB color in RGB and coverage in alpha (never premultiplied).
enum {
    PINSHOT_TEXT_MAX_BYTES = 64u * 1024u,
    PINSHOT_TEXT_MAX_FONT_PX = 1024u,
    // Same raster cap as Blood image.MAX_RASTER_PIXELS and pkg/capture/screen.m (256 MiB RGBA8).
    PINSHOT_TEXT_MAX_PIXELS = 67108864u,
};

static int32_t has_forbidden_control(const uint8_t *utf8, uint64_t len) {
    for (uint64_t i = 0u; i < len; i++) {
        uint8_t byte = utf8[i];
        // Multibyte UTF-8 never uses bytes below 0x80, so these are literal controls.
        if (byte == 0u || byte == (uint8_t)'\n' || byte == (uint8_t)'\r') return 1;
    }
    return 0;
}

int32_t pinshot_text_draw(const uint8_t *utf8, uint64_t len, uint32_t font_px, uint32_t rgb,
    uint8_t *out, uint64_t capacity, uint32_t width, uint32_t height) {
    if (!utf8 || !out) return 0;
    if (len == 0u || len > (uint64_t)PINSHOT_TEXT_MAX_BYTES) return 0;
    if (font_px == 0u || font_px > (uint32_t)PINSHOT_TEXT_MAX_FONT_PX) return 0;
    if ((rgb & 0xFF000000u) != 0u) return 0;
    if (width == 0u || height == 0u) return 0;
    if ((uint64_t)width > (uint64_t)PINSHOT_TEXT_MAX_PIXELS / (uint64_t)height) return 0;
    uint64_t pixel_count = (uint64_t)width * (uint64_t)height;
    uint64_t needed = pixel_count * 4u;
    if (needed > (uint64_t)SIZE_MAX || capacity < needed) return 0;
    if (has_forbidden_control(utf8, len)) return 0;

    int32_t ok = 0;
    @autoreleasepool {
        CFStringRef string = CFStringCreateWithBytes(kCFAllocatorDefault, utf8, (CFIndex)len,
            kCFStringEncodingUTF8, false);
        if (!string) return 0;

        CTFontRef font = CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, (CGFloat)font_px, NULL);
        if (!font) {
            CFRelease(string);
            return 0;
        }

        CFMutableAttributedStringRef attributed =
            CFAttributedStringCreateMutable(kCFAllocatorDefault, 0);
        if (!attributed) {
            CFRelease(font);
            CFRelease(string);
            return 0;
        }
        CFAttributedStringReplaceString(attributed, CFRangeMake(0, 0), string);
        CFAttributedStringSetAttribute(attributed,
            CFRangeMake(0, CFAttributedStringGetLength(attributed)), kCTFontAttributeName, font);

        CTLineRef line = CTLineCreateWithAttributedString(attributed);
        CFRelease(attributed);
        CFRelease(font);
        CFRelease(string);
        if (!line) return 0;

        CGFloat ascent = 0.0;
        CGFloat descent = 0.0;
        CGFloat leading = 0.0;
        double advance = CTLineGetTypographicBounds(line, &ascent, &descent, &leading);
        CGRect ink = CTLineGetBoundsWithOptions(line, kCTLineBoundsUseGlyphPathBounds);
        if (!isfinite(advance) || !isfinite((double)ascent) || !isfinite((double)descent)
            || !isfinite((double)leading) || !isfinite((double)ink.origin.x)
            || !isfinite((double)ink.origin.y) || !isfinite((double)ink.size.width)
            || !isfinite((double)ink.size.height) || ink.size.width < 0.0 || ink.size.height < 0.0) {
            CFRelease(line);
            return 0;
        }

        uint8_t *mask = (uint8_t *)calloc((size_t)pixel_count, sizeof(uint8_t));
        if (!mask) {
            CFRelease(line);
            return 0;
        }
        CGContextRef context = CGBitmapContextCreate(mask, (size_t)width, (size_t)height, 8u,
            (size_t)width, NULL, (CGBitmapInfo)kCGImageAlphaOnly);
        if (!context) {
            free(mask);
            CFRelease(line);
            return 0;
        }

        CGContextSetShouldAntialias(context, true);
        CGContextSetTextMatrix(context, CGAffineTransformIdentity);
        CGContextSetRGBFillColor(context, 1.0, 1.0, 1.0, 1.0);
        // Core Graphics is y-up while the mask's first memory row is the top row. Place the
        // line's ink top on the context's top edge and its ink left edge at x = 0.
        CGContextSetTextPosition(context, -CGRectGetMinX(ink),
            (CGFloat)height - CGRectGetMaxY(ink));
        CTLineDraw(line, context);
        CGContextRelease(context);
        CFRelease(line);

        memset(out, 0, (size_t)needed);
        uint8_t red = (uint8_t)((rgb >> 16) & 0xFFu);
        uint8_t green = (uint8_t)((rgb >> 8) & 0xFFu);
        uint8_t blue = (uint8_t)(rgb & 0xFFu);
        uint8_t *pixels = out;
        for (size_t i = 0u; i < (size_t)pixel_count; i++) {
            uint8_t alpha = mask[i];
            if (alpha == 0u) continue;
            uint8_t *px = pixels + i * 4u;
            px[0] = red;
            px[1] = green;
            px[2] = blue;
            px[3] = alpha;
        }
        free(mask);
        ok = 1;
    }
    return ok;
}
