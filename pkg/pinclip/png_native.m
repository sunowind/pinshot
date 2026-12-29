// Native macOS ImageIO PNG encoder for Pinshot.
// Straight RGBA8 pixels are read directly from the caller buffer (no copy), encoded
// into an mmap-backed growable buffer (no large malloc retention), and returned as
// an opaque handle that the Blood wrapper copies once into an exact-sized Vec.

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>

#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

// Same ceiling as Blood image.MAX_RASTER_PIXELS (64 Mi pixels of RGBA8).
#define PINSHOT_PNG_MAX_PIXELS (67108864u)
#define PINSHOT_PNG_INITIAL_CAP (64u * 1024u)

typedef struct PinshotPngBuf {
    uint8_t *bytes;
    size_t len;
    size_t cap;
    size_t map_len;
    uint64_t max_bytes;
} PinshotPngBuf;

static void png_buf_dispose(PinshotPngBuf *buf) {
    if (!buf) {
        return;
    }
    if (buf->bytes && buf->map_len > 0) {
        munmap(buf->bytes, buf->map_len);
    }
    free(buf);
}

static bool png_buf_reserve(PinshotPngBuf *buf, size_t extra) {
    if (extra > SIZE_MAX - buf->len) {
        return false;
    }
    size_t need = buf->len + extra;
    if (need <= buf->cap) {
        return true;
    }
    if ((uint64_t)need > buf->max_bytes) {
        return false;
    }

    size_t new_cap = buf->cap > 0 ? buf->cap : (size_t)PINSHOT_PNG_INITIAL_CAP;
    if ((uint64_t)new_cap > buf->max_bytes) {
        new_cap = (size_t)buf->max_bytes;
    }
    while (new_cap < need) {
        if (new_cap > SIZE_MAX / 2) {
            new_cap = need;
            break;
        }
        new_cap *= 2;
    }
    if (new_cap > need && (uint64_t)new_cap > buf->max_bytes) {
        new_cap = (size_t)buf->max_bytes;
    }
    if (new_cap < need) {
        new_cap = need;
    }

    long page_long = sysconf(_SC_PAGESIZE);
    if (page_long <= 0) {
        return false;
    }
    size_t page = (size_t)page_long;
    if (new_cap > SIZE_MAX - (page - 1)) {
        return false;
    }
    size_t map_len = (new_cap + page - 1) & ~(page - 1);
    void *mem = mmap(NULL, map_len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (mem == MAP_FAILED) {
        return false;
    }
    if (buf->bytes && buf->len > 0) {
        memcpy(mem, buf->bytes, buf->len);
    }
    if (buf->bytes && buf->map_len > 0) {
        munmap(buf->bytes, buf->map_len);
    }
    buf->bytes = (uint8_t *)mem;
    buf->cap = new_cap;
    buf->map_len = map_len;
    return true;
}

static size_t png_put_bytes(void *info, const void *buffer, size_t count) {
    PinshotPngBuf *buf = (PinshotPngBuf *)info;
    if (!buf || (!buffer && count > 0)) {
        return 0;
    }
    if (!png_buf_reserve(buf, count)) {
        return 0;
    }
    if (count > 0) {
        memcpy(buf->bytes + buf->len, buffer, count);
        buf->len += count;
    }
    return count;
}

static void png_release_consumer(void *info) {
    (void)info;
}

uint64_t pinshot_png_encode_rgba(const uint8_t *rgba, size_t rgba_len, uint32_t width, uint32_t height, uint64_t max_bytes) {
    if (!rgba || width == 0u || height == 0u || max_bytes == 0u || max_bytes > (uint64_t)SIZE_MAX) {
        return 0u;
    }
    uint64_t pixels = (uint64_t)width * (uint64_t)height;
    if (pixels == 0u || pixels > (uint64_t)PINSHOT_PNG_MAX_PIXELS) {
        return 0u;
    }
    uint64_t expected = pixels * 4u;
    if ((uint64_t)rgba_len != expected) {
        return 0u;
    }

    @autoreleasepool {
        bool opaque = true;
        for (uint64_t i = 3u; i < expected; i += 4u) {
            if (rgba[i] != 0xffu) {
                opaque = false;
                break;
            }
        }

        CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        if (!space) {
            return 0u;
        }
        CGBitmapInfo bitmap_info = (CGBitmapInfo)(
            opaque ? (uint32_t)(kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big)
                   : (uint32_t)(kCGImageAlphaLast | kCGBitmapByteOrder32Big));
        CGDataProviderRef provider = CGDataProviderCreateWithData(NULL, rgba, rgba_len, NULL);
        if (!provider) {
            CGColorSpaceRelease(space);
            return 0u;
        }
        CGImageRef image = CGImageCreate((size_t)width, (size_t)height, 8u, 32u, (size_t)width * 4u,
                                         space, bitmap_info, provider, NULL, false,
                                         kCGRenderingIntentDefault);
        CGDataProviderRelease(provider);
        CGColorSpaceRelease(space);
        if (!image) {
            return 0u;
        }

        PinshotPngBuf *buf = (PinshotPngBuf *)calloc(1u, sizeof(PinshotPngBuf));
        if (!buf) {
            CGImageRelease(image);
            return 0u;
        }
        buf->max_bytes = max_bytes;

        CGDataConsumerCallbacks callbacks = {
            .putBytes = png_put_bytes,
            .releaseConsumer = png_release_consumer,
        };
        CGDataConsumerRef consumer = CGDataConsumerCreate(buf, &callbacks);
        if (!consumer) {
            CGImageRelease(image);
            png_buf_dispose(buf);
            return 0u;
        }
        CGImageDestinationRef dest = CGImageDestinationCreateWithDataConsumer(consumer, CFSTR("public.png"), 1u, NULL);
        CFRelease(consumer);
        if (!dest) {
            CGImageRelease(image);
            png_buf_dispose(buf);
            return 0u;
        }

        CGImageDestinationAddImage(dest, image, NULL);
        bool ok = CGImageDestinationFinalize(dest);
        CFRelease(dest);
        CGImageRelease(image);

        if (!ok || buf->len == 0u || (uint64_t)buf->len > max_bytes) {
            png_buf_dispose(buf);
            return 0u;
        }
        return (uint64_t)(uintptr_t)buf;
    }
}

uint64_t pinshot_png_len(uint64_t handle) {
    if (handle == 0u) {
        return 0u;
    }
    PinshotPngBuf *buf = (PinshotPngBuf *)(uintptr_t)handle;
    return (uint64_t)buf->len;
}

int32_t pinshot_png_copy(uint64_t handle, uint8_t *out, size_t out_len) {
    if (handle == 0u || !out) {
        return 0;
    }
    PinshotPngBuf *buf = (PinshotPngBuf *)(uintptr_t)handle;
    if (out_len != buf->len || buf->len == 0u) {
        return 0;
    }
    memcpy(out, buf->bytes, buf->len);
    return 1;
}

void pinshot_png_free(uint64_t handle) {
    if (handle == 0u) {
        return;
    }
    PinshotPngBuf *buf = (PinshotPngBuf *)(uintptr_t)handle;
    png_buf_dispose(buf);
}
