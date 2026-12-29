#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <CoreGraphics/CoreGraphics.h>

#include <dispatch/dispatch.h>
#include <errno.h>
#include <limits.h>
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>

#include <unistd.h>

// In-memory macOS 14+ single-display capture for Pinshot.
// Nothing here requests authorization at load time; the permission check and prompt run only
// inside pinshot_screen_capture(), when the Blood caller explicitly asks for a frame.

enum {
    PINSHOT_SCREEN_OK = 0,
    PINSHOT_SCREEN_ERR_PERMISSION = 1,
    PINSHOT_SCREEN_ERR_NO_DISPLAY = 2,
    PINSHOT_SCREEN_ERR_TIMEOUT = 3,
    PINSHOT_SCREEN_ERR_UNSUPPORTED = 4,
    PINSHOT_SCREEN_ERR_FAILED = 5,
    PINSHOT_SCREEN_ERR_CONVERT = 6,
    PINSHOT_SCREEN_ERR_ALLOC = 7,
    PINSHOT_SCREEN_ERR_SIZE = 8,
};

#define PINSHOT_SCREEN_TIMEOUT_NS (5LL * NSEC_PER_SEC)
// Same limit as Blood image.MAX_RASTER_PIXELS (256 MiB of RGBA8).
#define PINSHOT_MAX_PIXELS (67108864u)

#define PINSHOT_MAX_WINDOWS (128u)
#define PINSHOT_SCREENS_TIMEOUT_NS (8LL * NSEC_PER_SEC)
#define PINSHOT_SCREEN_RETRY_DELAY_US (40u * 1000u)

// Must match pkg/capture/multiscreen.blood constants.
#define UNDERDRAW_SAMPLE_GRID (32u)
#define UNDERDRAW_MAX_SPREAD (6u)
#define UNDERDRAW_BLACK_MAX (8u)

// Must match pkg/capture/snap.blood constants.
#define PINSHOT_SNAP_MIN_MEAN_DIFF (28.0)
#define PINSHOT_SNAP_MIN_SUPPORT_FRAC (0.55)
#define PINSHOT_SNAP_MAX_EDGE_SAMPLES (128)

typedef struct PinshotWindowRect {
    int64_t x0;
    int64_t y0;
    int64_t x1;
    int64_t y1;
    int32_t layer;
} PinshotWindowRect;

typedef struct PinshotScreenResult {
    CGImageRef image;
    uint8_t *pixels;
    size_t mapped_len;
    uint32_t width;
    uint32_t height;
    int64_t x;
    int64_t y;
    int64_t pt_width;
    int64_t pt_height;
    int32_t status;
    PinshotWindowRect *windows;
    uint32_t window_count;
} PinshotScreenResult;

// Owns a batch of successful per-display results plus their borrowed handles.
typedef struct PinshotScreenSet {
    PinshotScreenResult **displays;
    CGDirectDisplayID *display_ids;
    uint32_t count;
    int32_t status;
} PinshotScreenSet;

@interface PinshotScreenBox : NSObject
@property (nonatomic, strong) SCShareableContent *content;
@property (nonatomic, strong) NSError *error;
@property (nonatomic) CGImageRef image;
@end

@implementation PinshotScreenBox
@synthesize image = _image;

- (void)dealloc {
    if (_image) {
        CGImageRelease(_image);
        _image = NULL;
    }
}

- (void)setImage:(CGImageRef)image {
    if (image) {
        CGImageRetain(image);
    }
    if (_image) {
        CGImageRelease(_image);
    }
    _image = image;
}

- (CGImageRef)image {
    return _image;
}
@end

static PinshotScreenResult *result_of(uint64_t handle) {
    return (PinshotScreenResult *)(uintptr_t)handle;
}

static void pinshot_screen_release_buffers(PinshotScreenResult *res) {
    if (!res) {
        return;
    }
    if (res->pixels && res->mapped_len > 0u) {
        munmap(res->pixels, res->mapped_len);
    }
    res->pixels = NULL;
    res->mapped_len = 0u;
    if (res->image) {
        CGImageRelease(res->image);
        res->image = NULL;
    }
    if (res->windows) {
        free(res->windows);
        res->windows = NULL;
    }
    res->window_count = 0u;
}

// Matches pkg/capture/multiscreen.blood underdraw_report exactly: 32x32 fixed
// sample grid, near-black max RGB <= 8 and per-channel spread <= 6 are underdrawn.
int32_t pinshot_screen_is_underdrawn(uint64_t handle) {
    PinshotScreenResult *res = result_of(handle);
    if (!res || !res->pixels || res->width == 0u || res->height == 0u) {
        return 1;
    }
    size_t width = (size_t)res->width;
    size_t height = (size_t)res->height;
    if (width > (size_t)PINSHOT_MAX_PIXELS / height
        || width > SIZE_MAX / 4u / height) {
        return 1;
    }
    size_t step_x = (width + (size_t)UNDERDRAW_SAMPLE_GRID - 1u) / (size_t)UNDERDRAW_SAMPLE_GRID;
    size_t step_y = (height + (size_t)UNDERDRAW_SAMPLE_GRID - 1u) / (size_t)UNDERDRAW_SAMPLE_GRID;
    if (step_x == 0u) step_x = 1u;
    if (step_y == 0u) step_y = 1u;

    const uint8_t *pixels = res->pixels;
    uint64_t sampled = 0u;
    uint64_t transparent = 0u;
    uint8_t min_r = 255u, max_r = 0u;
    uint8_t min_g = 255u, max_g = 0u;
    uint8_t min_b = 255u, max_b = 0u;
    for (size_t y = 0u; y < height; y += step_y) {
        for (size_t x = 0u; x < width; x += step_x) {
            size_t off = (y * width + x) * 4u;
            uint8_t r = pixels[off];
            uint8_t g = pixels[off + 1u];
            uint8_t b = pixels[off + 2u];
            uint8_t a = pixels[off + 3u];
            if (a == 0u) {
                transparent += 1u;
            }
            if (r < min_r) min_r = r;
            if (r > max_r) max_r = r;
            if (g < min_g) min_g = g;
            if (g > max_g) max_g = g;
            if (b < min_b) min_b = b;
            if (b > max_b) max_b = b;
            sampled += 1u;
        }
    }
    uint8_t spread_r = (uint8_t)(max_r - min_r);
    uint8_t spread_g = (uint8_t)(max_g - min_g);
    uint8_t spread_b = (uint8_t)(max_b - min_b);
    uint8_t spread = spread_r > spread_g ? spread_r : spread_g;
    if (spread_b > spread) spread = spread_b;
    int all_transparent = sampled > 0u && transparent == sampled;
    int all_black = max_r <= UNDERDRAW_BLACK_MAX && max_g <= UNDERDRAW_BLACK_MAX && max_b <= UNDERDRAW_BLACK_MAX;
    int flat = spread <= UNDERDRAW_MAX_SPREAD;
    int underdrawn = sampled == 0u || all_transparent || all_black || flat;
    return underdrawn ? 1 : 0;
}

// Rasterizes `image` directly into an anonymous mmap region held by `res`, releasing the
// CGImage immediately so no full-screen malloc-backed Blood buffer or CGImage stays live.
static int32_t pinshot_screen_rasterize_image(PinshotScreenResult *res, CGImageRef image) {
    if (!res) {
        return PINSHOT_SCREEN_ERR_FAILED;
    }
    if (!image) {
        res->status = PINSHOT_SCREEN_ERR_CONVERT;
        return res->status;
    }
    size_t width = CGImageGetWidth(image);
    size_t height = CGImageGetHeight(image);
    if (width == 0u || height == 0u
        || width > (size_t)UINT32_MAX || height > (size_t)UINT32_MAX) {
        res->status = PINSHOT_SCREEN_ERR_CONVERT;
        return res->status;
    }
    if (width > (size_t)PINSHOT_MAX_PIXELS / height) {
        res->status = PINSHOT_SCREEN_ERR_SIZE;
        return res->status;
    }
    if (width > SIZE_MAX / 4u / height) {
        res->status = PINSHOT_SCREEN_ERR_CONVERT;
        return res->status;
    }
    size_t byte_len = width * height * 4u;
    if (byte_len == 0u) {
        res->status = PINSHOT_SCREEN_ERR_CONVERT;
        return res->status;
    }
    void *mapped = mmap(NULL, byte_len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (mapped == MAP_FAILED) {
        res->status = PINSHOT_SCREEN_ERR_ALLOC;
        return res->status;
    }
    uint8_t *pixels = (uint8_t *)mapped;

    CGColorSpaceRef colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (!colorSpace) {
        munmap(mapped, byte_len);
        res->status = PINSHOT_SCREEN_ERR_CONVERT;
        return res->status;
    }
    CGContextRef context = CGBitmapContextCreate(pixels, width, height, 8u, width * 4u,
        colorSpace, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(colorSpace);
    if (!context) {
        munmap(mapped, byte_len);
        res->status = PINSHOT_SCREEN_ERR_CONVERT;
        return res->status;
    }
    CGContextSetBlendMode(context, kCGBlendModeCopy);
    CGContextSetInterpolationQuality(context, kCGInterpolationNone);
    CGContextDrawImage(context, CGRectMake(0.0, 0.0, (CGFloat)width, (CGFloat)height), image);
    CGContextRelease(context);

    // CoreGraphics rendered premultiplied RGBA8; expose tightly packed straight RGBA8.
    size_t count = width * height;
    for (size_t i = 0u; i < count; i++) {
        uint8_t *px = pixels + i * 4u;
        uint32_t alpha = px[3];
        if (alpha == 0u) {
            px[0] = 0u;
            px[1] = 0u;
            px[2] = 0u;
        } else if (alpha != 255u) {
            uint32_t r = ((uint32_t)px[0] * 255u + alpha / 2u) / alpha;
            uint32_t g = ((uint32_t)px[1] * 255u + alpha / 2u) / alpha;
            uint32_t b = ((uint32_t)px[2] * 255u + alpha / 2u) / alpha;
            px[0] = (uint8_t)(r > 255u ? 255u : r);
            px[1] = (uint8_t)(g > 255u ? 255u : g);
            px[2] = (uint8_t)(b > 255u ? 255u : b);
        }
    }

    if (res->pixels && res->mapped_len > 0u) {
        munmap(res->pixels, res->mapped_len);
    }
    res->pixels = pixels;
    res->mapped_len = byte_len;
    res->width = (uint32_t)width;
    res->height = (uint32_t)height;
    if (res->image) {
        CGImageRelease(res->image);
        res->image = NULL;
    }
    res->status = PINSHOT_SCREEN_OK;
    return PINSHOT_SCREEN_OK;
}

static int32_t screen_failure_status(NSError *error) {
    if (!CGPreflightScreenCaptureAccess()) {
        return PINSHOT_SCREEN_ERR_PERMISSION;
    }
    if (error && [error.domain isEqualToString:SCStreamErrorDomain]
        && (error.code == SCStreamErrorUserDeclined || error.code == SCStreamErrorMissingEntitlements)) {
        return PINSHOT_SCREEN_ERR_PERMISSION;
    }
    return PINSHOT_SCREEN_ERR_FAILED;
}

// Pure coordinate conversion and candidate filtering from CG top-left global window
// bounds into screen-local top-left logical points `[x0, x1) x [y0, y1)`.
static int pinshot_map_cg_window_to_screen(
    double cg_x, double cg_y, double cg_w, double cg_h,
    int32_t layer, double alpha, int32_t owner_pid, int32_t self_pid,
    int64_t screen_x, int64_t screen_y, int64_t screen_w, int64_t screen_h,
    int64_t main_h, PinshotWindowRect *out) {
    if (!out || screen_w <= 0 || screen_h <= 0 || main_h <= 0) {
        return 0;
    }
    if (owner_pid == self_pid || alpha <= 0.0) {
        return 0;
    }
    int32_t floating_layer = (int32_t)CGWindowLevelForKey(kCGFloatingWindowLevelKey);
    if (layer != 0 && layer != floating_layer) {
        return 0;
    }
    if (!isfinite(cg_x) || !isfinite(cg_y) || !isfinite(cg_w) || !isfinite(cg_h)) {
        return 0;
    }
    if (cg_w <= 10.0 || cg_h <= 10.0) {
        return 0;
    }
    int64_t lx0 = (int64_t)llround(cg_x) - screen_x;
    int64_t ly0 = (int64_t)llround(cg_y) + screen_y + screen_h - main_h;
    int64_t lx1 = lx0 + (int64_t)llround(cg_w);
    int64_t ly1 = ly0 + (int64_t)llround(cg_h);
    if (lx0 < 0) lx0 = 0;
    if (ly0 < 0) ly0 = 0;
    if (lx1 > screen_w) lx1 = screen_w;
    if (ly1 > screen_h) ly1 = screen_h;
    if (lx1 - lx0 <= 10 || ly1 - ly0 <= 10) {
        return 0;
    }
    // Skip full-screen click-through floating overlays.
    if (layer != 0 && lx0 == 0 && ly0 == 0 && lx1 == screen_w && ly1 == screen_h) {
        return 0;
    }
    out->x0 = lx0;
    out->y0 = ly0;
    out->x1 = lx1;
    out->y1 = ly1;
    out->layer = layer;
    return 1;
}

static void collect_screen_windows_from_list(PinshotScreenResult *res, NSArray *list, int64_t main_h) {
    if (!res || !list || list.count == 0 || res->pt_width <= 0 || res->pt_height <= 0) {
        return;
    }
    PinshotWindowRect *buf = (PinshotWindowRect *)calloc(PINSHOT_MAX_WINDOWS, sizeof(PinshotWindowRect));
    if (!buf) {
        return;
    }
    int32_t self_pid = (int32_t)getpid();
    uint32_t count = 0u;
    for (id item in list) {
        if (count >= PINSHOT_MAX_WINDOWS) {
            break;
        }
        if (![item isKindOfClass:[NSDictionary class]]) {
            continue;
        }
        NSDictionary *dict = (NSDictionary *)item;
        NSNumber *pidNum = dict[(id)kCGWindowOwnerPID];
        NSNumber *layerNum = dict[(id)kCGWindowLayer];
        NSNumber *alphaNum = dict[(id)kCGWindowAlpha];
        NSDictionary *boundsDict = dict[(id)kCGWindowBounds];
        if (!pidNum || !layerNum || !boundsDict) {
            continue;
        }
        CGRect bounds = CGRectZero;
        if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)boundsDict, &bounds)) {
            continue;
        }
        double alpha = alphaNum ? [alphaNum doubleValue] : 1.0;
        PinshotWindowRect mapped;
        if (pinshot_map_cg_window_to_screen(
                (double)bounds.origin.x, (double)bounds.origin.y,
                (double)bounds.size.width, (double)bounds.size.height,
                [layerNum intValue], alpha, [pidNum intValue], self_pid,
                res->x, res->y, res->pt_width, res->pt_height, main_h, &mapped)) {
            buf[count++] = mapped;
        }
    }
    if (count == 0u) {
        free(buf);
        return;
    }
    if (res->windows) {
        free(res->windows);
    }
    res->windows = buf;
    res->window_count = count;
}

static void collect_screen_windows(PinshotScreenResult *res) {
    NSArray<NSScreen *> *screens = NSScreen.screens;
    int64_t main_h = (screens.count > 0)
        ? (int64_t)llround((double)NSHeight(screens[0].frame))
        : res->pt_height;
    CFArrayRef raw = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID);
    if (!raw) {
        return;
    }
    NSArray *list = (__bridge_transfer NSArray *)raw;
    collect_screen_windows_from_list(res, list, main_h);
}

static NSScreen *screen_under_mouse(NSPoint mouse) {
    for (NSScreen *candidate in NSScreen.screens) {
        if (NSPointInRect(mouse, candidate.frame)) return candidate;
    }
    return nil;
}

static void capture_into_result(PinshotScreenResult *res) {
    if (@available(macOS 14.0, *)) {
        if (![SCScreenshotManager respondsToSelector:@selector(captureImageWithFilter:configuration:completionHandler:)]) {
            res->status = PINSHOT_SCREEN_ERR_UNSUPPORTED;
            return;
        }
    } else {
        res->status = PINSHOT_SCREEN_ERR_UNSUPPORTED;
        return;
    }

    NSPoint mouse = [NSEvent mouseLocation];
    NSScreen *mouseScreen = screen_under_mouse(mouse);
    if (!mouseScreen) {
        res->status = PINSHOT_SCREEN_ERR_NO_DISPLAY;
        return;
    }
    NSRect frame = mouseScreen.frame;
    res->x = (int64_t)llround((double)NSMinX(frame));
    res->y = (int64_t)llround((double)NSMinY(frame));
    res->pt_width = (int64_t)llround((double)NSWidth(frame));
    res->pt_height = (int64_t)llround((double)NSHeight(frame));
    if (res->pt_width <= 0 || res->pt_height <= 0) {
        res->status = PINSHOT_SCREEN_ERR_NO_DISPLAY;
        return;
    }

    id number = mouseScreen.deviceDescription[@"NSScreenNumber"];
    if (![number isKindOfClass:[NSNumber class]]) {
        res->status = PINSHOT_SCREEN_ERR_NO_DISPLAY;
        return;
    }
    CGDirectDisplayID displayID = (CGDirectDisplayID)[(NSNumber *)number unsignedIntValue];

    // Use the AppKit backing size, including Retina scaled display modes.
    CGFloat scale = mouseScreen.backingScaleFactor;
    size_t pixelWidth = (size_t)llround(NSWidth(frame) * scale);
    size_t pixelHeight = (size_t)llround(NSHeight(frame) * scale);
    if (scale != 1.0 && scale != 2.0) {
        res->status = PINSHOT_SCREEN_ERR_SIZE;
        return;
    }
    if (pixelWidth == 0u || pixelHeight == 0u
        || pixelWidth > (size_t)UINT32_MAX || pixelHeight > (size_t)UINT32_MAX
        || pixelWidth > PINSHOT_MAX_PIXELS / pixelHeight) {
        res->status = PINSHOT_SCREEN_ERR_SIZE;
        return;
    }

    if (!CGPreflightScreenCaptureAccess()) {
        if (!CGRequestScreenCaptureAccess()) {
            res->status = PINSHOT_SCREEN_ERR_PERMISSION;
            return;
        }
    }

    dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, PINSHOT_SCREEN_TIMEOUT_NS);
    PinshotScreenBox *contentBox = [[PinshotScreenBox alloc] init];
    dispatch_semaphore_t contentSem = dispatch_semaphore_create(0);
    [SCShareableContent getShareableContentExcludingDesktopWindows:YES
                                               onScreenWindowsOnly:YES
                                             completionHandler:^(SCShareableContent * _Nullable content,
                                                                 NSError * _Nullable error) {
        @autoreleasepool {
            contentBox.content = content;
            contentBox.error = error;
            dispatch_semaphore_signal(contentSem);
        }
    }];
    if (dispatch_semaphore_wait(contentSem, deadline) != 0) {
        res->status = PINSHOT_SCREEN_ERR_TIMEOUT;
        return;
    }
    if (contentBox.error || !contentBox.content) {
        res->status = screen_failure_status(contentBox.error);
        return;
    }

    SCDisplay *selectedDisplay = nil;
    for (SCDisplay *display in contentBox.content.displays) {
        if (display.displayID == displayID) {
            selectedDisplay = display;
            break;
        }
    }
    if (!selectedDisplay) {
        res->status = PINSHOT_SCREEN_ERR_NO_DISPLAY;
        return;
    }

    NSMutableArray<SCWindow *> *excludedWindows = [NSMutableArray array];
    pid_t selfPID = getpid();
    for (SCWindow *window in contentBox.content.windows) {
        SCRunningApplication *owner = window.owningApplication;
        if (owner && owner.processID == selfPID) {
            [excludedWindows addObject:window];
        }
    }

    SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:selectedDisplay
                                                     excludingWindows:excludedWindows];
    if (!filter) {
        res->status = PINSHOT_SCREEN_ERR_FAILED;
        return;
    }

    SCStreamConfiguration *config = [[SCStreamConfiguration alloc] init];
    config.width = pixelWidth;
    config.height = pixelHeight;
    config.capturesAudio = NO;
    config.showsCursor = NO;
    if (@available(macOS 14.0, *)) {
        config.captureResolution = SCCaptureResolutionBest;
    }

    PinshotScreenBox *shotBox = [[PinshotScreenBox alloc] init];
    dispatch_semaphore_t shotSem = dispatch_semaphore_create(0);
    [SCScreenshotManager captureImageWithFilter:filter
                                  configuration:config
                              completionHandler:^(CGImageRef _Nullable image, NSError * _Nullable error) {
        @autoreleasepool {
            shotBox.error = error;
            if (image) {
                shotBox.image = image;
            }
            dispatch_semaphore_signal(shotSem);
        }
    }];
    if (dispatch_semaphore_wait(shotSem, deadline) != 0) {
        res->status = PINSHOT_SCREEN_ERR_TIMEOUT;
        return;
    }
    if (shotBox.error || !shotBox.image) {
        res->status = screen_failure_status(shotBox.error);
        return;
    }

    size_t width = CGImageGetWidth(shotBox.image);
    size_t height = CGImageGetHeight(shotBox.image);
    if (width != pixelWidth || height != pixelHeight || width == 0u || height == 0u
        || width > (size_t)UINT32_MAX || height > (size_t)UINT32_MAX
        || width > SIZE_MAX / 4u / height) {
        res->status = PINSHOT_SCREEN_ERR_CONVERT;
        return;
    }
    int32_t raster = pinshot_screen_rasterize_image(res, shotBox.image);
    if (raster != PINSHOT_SCREEN_OK) {
        res->status = raster;
        return;
    }
    collect_screen_windows(res);
    res->status = PINSHOT_SCREEN_OK;
}

uint64_t pinshot_screen_capture(void) {
    PinshotScreenResult *res = (PinshotScreenResult *)calloc(1u, sizeof(PinshotScreenResult));
    if (!res) {
        return 0u;
    }
    res->status = PINSHOT_SCREEN_ERR_FAILED;
    @autoreleasepool {
        capture_into_result(res);
    }
    return (uint64_t)(uintptr_t)res;
}

void pinshot_screen_free(uint64_t handle) {
    PinshotScreenResult *res = result_of(handle);
    if (!res) {
        return;
    }
    pinshot_screen_release_buffers(res);
    free(res);
}

typedef struct PinshotScreenCandidate {
    __unsafe_unretained NSScreen *screen;
    CGDirectDisplayID display_id;
    int64_t x;
    int64_t y;
    int64_t pt_width;
    int64_t pt_height;
    uint32_t pixel_width;
    uint32_t pixel_height;
} PinshotScreenCandidate;

static int pinshot_candidate_from_screen(NSScreen *screen, PinshotScreenCandidate *out) {
    if (!screen || !out) {
        return 0;
    }
    NSRect frame = screen.frame;
    double fx = (double)NSMinX(frame);
    double fy = (double)NSMinY(frame);
    double fw = (double)NSWidth(frame);
    double fh = (double)NSHeight(frame);
    if (!isfinite(fx) || !isfinite(fy) || !isfinite(fw) || !isfinite(fh)
        || fw <= 0.0 || fh <= 0.0) {
        return 0;
    }
    if (fx <= -9.0e18 || fx >= 9.0e18 || fy <= -9.0e18 || fy >= 9.0e18
        || fw >= 9.0e18 || fh >= 9.0e18) {
        return 0;
    }
    CGFloat scale = screen.backingScaleFactor;
    if (scale != 1.0 && scale != 2.0) {
        return 0;
    }
    double pixel_w = fw * (double)scale;
    double pixel_h = fh * (double)scale;
    if (!isfinite(pixel_w) || !isfinite(pixel_h) || pixel_w <= 0.0 || pixel_h <= 0.0) {
        return 0;
    }
    if (pixel_w > (double)UINT32_MAX || pixel_h > (double)UINT32_MAX) {
        return 0;
    }
    int64_t x = (int64_t)llround(fx);
    int64_t y = (int64_t)llround(fy);
    int64_t pt_w = (int64_t)llround(fw);
    int64_t pt_h = (int64_t)llround(fh);
    if (pt_w <= 0 || pt_h <= 0
        || x > INT64_MAX - pt_w || y > INT64_MAX - pt_h) {
        return 0;
    }
    size_t pw = (size_t)llround(pixel_w);
    size_t ph = (size_t)llround(pixel_h);
    if (pw == 0u || ph == 0u || pw > (size_t)UINT32_MAX || ph > (size_t)UINT32_MAX) {
        return 0;
    }
    if (pw > (size_t)PINSHOT_MAX_PIXELS / ph) {
        return 0;
    }
    double ratio_x = (double)pw / (double)pt_w;
    double ratio_y = (double)ph / (double)pt_h;
    double max_ratio = ratio_x > ratio_y ? ratio_x : ratio_y;
    double min_ratio = ratio_x > ratio_y ? ratio_y : ratio_x;
    if (!isfinite(ratio_x) || !isfinite(ratio_y) || min_ratio <= 0.0
        || max_ratio - min_ratio > max_ratio * 0.000000001) {
        return 0;
    }
    NSDictionary *desc = screen.deviceDescription;
    id number = desc[@"NSScreenNumber"];
    if (![number isKindOfClass:[NSNumber class]]) {
        return 0;
    }
    CGDirectDisplayID display_id = (CGDirectDisplayID)[(NSNumber *)number unsignedIntValue];
    out->screen = screen;
    out->display_id = display_id;
    out->x = x;
    out->y = y;
    out->pt_width = pt_w;
    out->pt_height = pt_h;
    out->pixel_width = (uint32_t)pw;
    out->pixel_height = (uint32_t)ph;
    return 1;
}

static double pinshot_axis_distance_d(double value, double lo, double hi_exclusive) {
    if (value < lo) {
        return lo - value;
    }
    if (value >= hi_exclusive) {
        return value - hi_exclusive;
    }
    return 0.0;
}

static double pinshot_candidate_distance_d(const PinshotScreenCandidate *c, double mx, double my) {
    double right = (double)c->x + (double)c->pt_width;
    double top = (double)c->y + (double)c->pt_height;
    return pinshot_axis_distance_d(mx, (double)c->x, right)
        + pinshot_axis_distance_d(my, (double)c->y, top);
}

// Mirrors capture.multiscreen.order_displays_pointer_first: pointer hit first,
// otherwise nearest Manhattan distance with stable ties preserving input order.
static void pinshot_order_candidates(PinshotScreenCandidate *items, uint32_t count, double mouse_x, double mouse_y) {
    if (!items || count == 0u) {
        return;
    }
    uint32_t first = 0u;
    int hit = 0;
    for (uint32_t i = 0u; i < count; i++) {
        double right = (double)items[i].x + (double)items[i].pt_width;
        double top = (double)items[i].y + (double)items[i].pt_height;
        if (mouse_x >= (double)items[i].x && mouse_x < right
            && mouse_y >= (double)items[i].y && mouse_y < top) {
            first = i;
            hit = 1;
            break;
        }
    }
    if (!hit) {
        double best = INFINITY;
        int any = 0;
        for (uint32_t i = 0u; i < count; i++) {
            double dist = pinshot_candidate_distance_d(&items[i], mouse_x, mouse_y);
            if (!any || dist < best) {
                best = dist;
                first = i;
                any = 1;
            }
        }
    }
    if (first == 0u) {
        return;
    }
    PinshotScreenCandidate chosen = items[first];
    for (uint32_t i = first; i > 0u; i--) {
        items[i] = items[i - 1u];
    }
    items[0] = chosen;
}

static void pinshot_screen_sleep_us(uint32_t usec) {
    struct timespec req;
    req.tv_sec = (time_t)(usec / 1000000u);
    req.tv_nsec = (long)(usec % 1000000u) * 1000L;
    while (nanosleep(&req, &req) != 0 && errno == EINTR) {
    }
}

static NSArray<SCWindow *> *pinshot_excluded_self_windows(SCShareableContent *content) {
    NSMutableArray<SCWindow *> *excluded = [NSMutableArray array];
    if (!content) {
        return excluded;
    }
    pid_t self_pid = getpid();
    for (SCWindow *window in content.windows) {
        SCRunningApplication *owner = window.owningApplication;
        if (owner && owner.processID == self_pid) {
            [excluded addObject:window];
        }
    }
    return excluded;
}

static int32_t pinshot_capture_display_once(PinshotScreenResult *out, SCDisplay *display,
    NSArray<SCWindow *> *excluded, uint32_t pixel_width, uint32_t pixel_height,
    dispatch_time_t deadline) {
    if (!out || !display) {
        return PINSHOT_SCREEN_ERR_NO_DISPLAY;
    }
    SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:display
                                                      excludingWindows:excluded];
    if (!filter) {
        return PINSHOT_SCREEN_ERR_FAILED;
    }
    SCStreamConfiguration *config = [[SCStreamConfiguration alloc] init];
    config.width = (size_t)pixel_width;
    config.height = (size_t)pixel_height;
    config.capturesAudio = NO;
    config.showsCursor = NO;
    PinshotScreenBox *shotBox = [[PinshotScreenBox alloc] init];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    if (@available(macOS 14.0, *)) {
        config.captureResolution = SCCaptureResolutionBest;
        [SCScreenshotManager captureImageWithFilter:filter
                                      configuration:config
                                  completionHandler:^(CGImageRef _Nullable image, NSError * _Nullable error) {
            @autoreleasepool {
                shotBox.error = error;
                if (image) {
                    shotBox.image = image;
                }
                dispatch_semaphore_signal(sem);
            }
        }];
    } else {
        return PINSHOT_SCREEN_ERR_UNSUPPORTED;
    }
    if (dispatch_semaphore_wait(sem, deadline) != 0) {
        return PINSHOT_SCREEN_ERR_TIMEOUT;
    }
    if (shotBox.error || !shotBox.image) {
        return screen_failure_status(shotBox.error);
    }
    size_t width = CGImageGetWidth(shotBox.image);
    size_t height = CGImageGetHeight(shotBox.image);
    if (width != (size_t)pixel_width || height != (size_t)pixel_height
        || width == 0u || height == 0u
        || width > (size_t)UINT32_MAX || height > (size_t)UINT32_MAX
        || width > SIZE_MAX / 4u / height) {
        shotBox.image = NULL;
        return PINSHOT_SCREEN_ERR_CONVERT;
    }
    int32_t raster = pinshot_screen_rasterize_image(out, shotBox.image);
    shotBox.image = NULL;
    return raster;
}

static void pinshot_capture_ordered_screens(PinshotScreenSet *set,
    const PinshotScreenCandidate *candidates, uint32_t count) {
    if (!set || !candidates || count == 0u) {
        return;
    }
    set->displays = (PinshotScreenResult **)calloc((size_t)count, sizeof(PinshotScreenResult *));
    set->display_ids = (CGDirectDisplayID *)calloc((size_t)count, sizeof(CGDirectDisplayID));
    if (!set->displays || !set->display_ids) {
        set->status = PINSHOT_SCREEN_ERR_ALLOC;
        return;
    }
    dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, PINSHOT_SCREENS_TIMEOUT_NS);
    PinshotScreenBox *contentBox = [[PinshotScreenBox alloc] init];
    dispatch_semaphore_t contentSem = dispatch_semaphore_create(0);
    [SCShareableContent getShareableContentExcludingDesktopWindows:YES
                                               onScreenWindowsOnly:YES
                                             completionHandler:^(SCShareableContent * _Nullable content,
                                                                 NSError * _Nullable error) {
        @autoreleasepool {
            contentBox.content = content;
            contentBox.error = error;
            dispatch_semaphore_signal(contentSem);
        }
    }];
    if (dispatch_semaphore_wait(contentSem, deadline) != 0) {
        set->status = PINSHOT_SCREEN_ERR_TIMEOUT;
        return;
    }
    if (contentBox.error || !contentBox.content) {
        set->status = screen_failure_status(contentBox.error);
        return;
    }

    NSArray<SCWindow *> *excluded = pinshot_excluded_self_windows(contentBox.content);
    int32_t ordered_error = PINSHOT_SCREEN_ERR_FAILED;
    int has_ordered_error = 0;
    int permission_seen = 0;
    for (uint32_t i = 0u; i < count; i++) {
        const PinshotScreenCandidate *c = &candidates[i];
        SCDisplay *matched = nil;
        for (SCDisplay *display in contentBox.content.displays) {
            if (display.displayID == c->display_id) {
                matched = display;
                break;
            }
        }
        int32_t st = PINSHOT_SCREEN_ERR_FAILED;
        PinshotScreenResult first = {0};
        first.x = c->x;
        first.y = c->y;
        first.pt_width = c->pt_width;
        first.pt_height = c->pt_height;
        first.status = PINSHOT_SCREEN_ERR_FAILED;
        if (!matched) {
            st = PINSHOT_SCREEN_ERR_NO_DISPLAY;
        } else if (dispatch_time(DISPATCH_TIME_NOW, 0) >= deadline) {
            st = PINSHOT_SCREEN_ERR_TIMEOUT;
        } else {
            st = pinshot_capture_display_once(&first, matched, excluded,
                c->pixel_width, c->pixel_height, deadline);
            if (st == PINSHOT_SCREEN_OK) {
                uint64_t first_handle = (uint64_t)(uintptr_t)&first;
                if (pinshot_screen_is_underdrawn(first_handle) != 0
                    && dispatch_time(DISPATCH_TIME_NOW, 0) < deadline) {
                    pinshot_screen_sleep_us(PINSHOT_SCREEN_RETRY_DELAY_US);
                    if (dispatch_time(DISPATCH_TIME_NOW, 0) < deadline) {
                        PinshotScreenResult second = {0};
                        second.x = c->x;
                        second.y = c->y;
                        second.pt_width = c->pt_width;
                        second.pt_height = c->pt_height;
                        second.status = PINSHOT_SCREEN_ERR_FAILED;
                        int32_t retry = pinshot_capture_display_once(&second, matched, excluded,
                            c->pixel_width, c->pixel_height, deadline);
                        if (retry == PINSHOT_SCREEN_OK) {
                            pinshot_screen_release_buffers(&first);
                            first = second;
                        } else {
                            pinshot_screen_release_buffers(&second);
                        }
                    }
                }
                PinshotScreenResult *child = (PinshotScreenResult *)calloc(1u, sizeof(PinshotScreenResult));
                if (child) {
                    *child = first;
                    set->displays[set->count] = child;
                    set->display_ids[set->count] = c->display_id;
                    set->count += 1u;
                    continue;
                }
                pinshot_screen_release_buffers(&first);
                st = PINSHOT_SCREEN_ERR_ALLOC;
            } else {
                pinshot_screen_release_buffers(&first);
            }
        }
        if (!has_ordered_error) {
            ordered_error = st;
            has_ordered_error = 1;
        }
        if (st == PINSHOT_SCREEN_ERR_PERMISSION) {
            permission_seen = 1;
        }
    }
    if (set->count == 0u) {
        if (permission_seen) {
            set->status = PINSHOT_SCREEN_ERR_PERMISSION;
        } else if (has_ordered_error) {
            set->status = ordered_error;
        } else {
            set->status = PINSHOT_SCREEN_ERR_NO_DISPLAY;
        }
        return;
    }

    CFArrayRef raw = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID);
    if (raw) {
        NSArray *window_list = (__bridge_transfer NSArray *)raw;
        NSArray<NSScreen *> *screens = NSScreen.screens;
        int64_t main_h = 0;
        if (screens.count > 0u) {
            NSRect frame = screens[0].frame;
            double h = (double)NSHeight(frame);
            if (isfinite(h) && h > 0.0 && h < 9.0e18) {
                main_h = (int64_t)llround(h);
            }
        }
        for (uint32_t i = 0u; i < set->count; i++) {
            PinshotScreenResult *child = set->displays[i];
            int64_t effective_h = main_h > 0 ? main_h : child->pt_height;
            collect_screen_windows_from_list(child, window_list, effective_h);
        }
    }
    set->status = PINSHOT_SCREEN_OK;
}

static void pinshot_screens_capture_into(PinshotScreenSet *set) {
    if (!set) {
        return;
    }
    if (@available(macOS 14.0, *)) {
        if (![SCScreenshotManager respondsToSelector:@selector(captureImageWithFilter:configuration:completionHandler:)]) {
            set->status = PINSHOT_SCREEN_ERR_UNSUPPORTED;
            return;
        }
    } else {
        set->status = PINSHOT_SCREEN_ERR_UNSUPPORTED;
        return;
    }
    if (!CGPreflightScreenCaptureAccess()) {
        if (!CGRequestScreenCaptureAccess()) {
            set->status = PINSHOT_SCREEN_ERR_PERMISSION;
            return;
        }
    }
    NSArray<NSScreen *> *screens = NSScreen.screens;
    NSUInteger raw_count = screens.count;
    if (raw_count == 0u || raw_count > (NSUInteger)UINT32_MAX
        || raw_count > (NSUInteger)(SIZE_MAX / sizeof(PinshotScreenCandidate))) {
        set->status = PINSHOT_SCREEN_ERR_NO_DISPLAY;
        return;
    }
    PinshotScreenCandidate *candidates = (PinshotScreenCandidate *)calloc(
        (size_t)raw_count, sizeof(PinshotScreenCandidate));
    if (!candidates) {
        set->status = PINSHOT_SCREEN_ERR_ALLOC;
        return;
    }
    uint32_t count = 0u;
    for (NSScreen *screen in screens) {
        if (count >= (uint32_t)raw_count) {
            break;
        }
        if (pinshot_candidate_from_screen(screen, &candidates[count])) {
            count += 1u;
        }
    }
    if (count == 0u) {
        free(candidates);
        set->status = PINSHOT_SCREEN_ERR_NO_DISPLAY;
        return;
    }
    NSPoint mouse = [NSEvent mouseLocation];
    pinshot_order_candidates(candidates, count, (double)mouse.x, (double)mouse.y);
    pinshot_capture_ordered_screens(set, candidates, count);
    free(candidates);
}

uint64_t pinshot_screens_capture(void) {
    PinshotScreenSet *set = (PinshotScreenSet *)calloc(1u, sizeof(PinshotScreenSet));
    if (!set) {
        return 0u;
    }
    set->status = PINSHOT_SCREEN_ERR_FAILED;
    @autoreleasepool {
        pinshot_screens_capture_into(set);
    }
    return (uint64_t)(uintptr_t)set;
}

void pinshot_screens_free(uint64_t set_handle) {
    PinshotScreenSet *set = (PinshotScreenSet *)(uintptr_t)set_handle;
    if (!set) {
        return;
    }
    if (set->displays) {
        for (uint32_t i = 0u; i < set->count; i++) {
            PinshotScreenResult *child = set->displays[i];
            if (child) {
                pinshot_screen_release_buffers(child);
                free(child);
            }
        }
        free(set->displays);
        set->displays = NULL;
    }
    if (set->display_ids) {
        free(set->display_ids);
        set->display_ids = NULL;
    }
    set->count = 0u;
    free(set);
}

int32_t pinshot_screens_status(uint64_t set_handle) {
    PinshotScreenSet *set = (PinshotScreenSet *)(uintptr_t)set_handle;
    if (!set) {
        return PINSHOT_SCREEN_ERR_FAILED;
    }
    return set->status;
}

uint32_t pinshot_screens_count(uint64_t set_handle) {
    PinshotScreenSet *set = (PinshotScreenSet *)(uintptr_t)set_handle;
    if (!set || set->status != PINSHOT_SCREEN_OK) {
        return 0u;
    }
    return set->count;
}

// Returns a borrowed single-frame handle owned by the set. Never call
// pinshot_screen_free() on it; pinshot_screens_free() releases every child.
uint64_t pinshot_screens_display_handle(uint64_t set_handle, uint32_t index) {
    PinshotScreenSet *set = (PinshotScreenSet *)(uintptr_t)set_handle;
    if (!set || set->status != PINSHOT_SCREEN_OK || !set->displays || index >= set->count) {
        return 0u;
    }
    PinshotScreenResult *child = set->displays[index];
    return child ? (uint64_t)(uintptr_t)child : 0u;
}

uint32_t pinshot_screens_display_id(uint64_t set_handle, uint32_t index) {
    PinshotScreenSet *set = (PinshotScreenSet *)(uintptr_t)set_handle;
    if (!set || set->status != PINSHOT_SCREEN_OK || !set->display_ids || index >= set->count) {
        return 0u;
    }
    return (uint32_t)set->display_ids[index];
}

uint32_t pinshot_screen_window_count(uint64_t handle) {
    PinshotScreenResult *res = result_of(handle);
    if (!res || res->status != PINSHOT_SCREEN_OK) {
        return 0u;
    }
    return res->window_count;
}

int32_t pinshot_screen_window_get(uint64_t handle, uint32_t index, int64_t *out, size_t out_len) {
    PinshotScreenResult *res = result_of(handle);
    if (!res || !out || out_len < 5u || index >= res->window_count || !res->windows) {
        return 0;
    }
    PinshotWindowRect w = res->windows[index];
    out[0] = w.x0;
    out[1] = w.y0;
    out[2] = w.x1;
    out[3] = w.y1;
    out[4] = (int64_t)w.layer;
    return 1;
}

int32_t pinshot_screen_status(uint64_t handle) {
    PinshotScreenResult *res = result_of(handle);
    if (!res) {
        return PINSHOT_SCREEN_ERR_FAILED;
    }
    return res->status;
}

uint32_t pinshot_screen_width(uint64_t handle) {
    PinshotScreenResult *res = result_of(handle);
    return res ? res->width : 0u;
}

uint32_t pinshot_screen_height(uint64_t handle) {
    PinshotScreenResult *res = result_of(handle);
    return res ? res->height : 0u;
}

int64_t pinshot_screen_x(uint64_t handle) {
    PinshotScreenResult *res = result_of(handle);
    return res ? res->x : 0;
}

int64_t pinshot_screen_y(uint64_t handle) {
    PinshotScreenResult *res = result_of(handle);
    return res ? res->y : 0;
}

int64_t pinshot_screen_point_width(uint64_t handle) {
    PinshotScreenResult *res = result_of(handle);
    return res ? res->pt_width : 0;
}

int64_t pinshot_screen_point_height(uint64_t handle) {
    PinshotScreenResult *res = result_of(handle);
    return res ? res->pt_height : 0;
}

uint64_t pinshot_screen_byte_len(uint64_t handle) {
    PinshotScreenResult *res = result_of(handle);
    if (!res || res->status != PINSHOT_SCREEN_OK) {
        return 0u;
    }
    return (uint64_t)res->width * (uint64_t)res->height * 4u;
}

int32_t pinshot_screen_copy_pixels(uint64_t handle, uint8_t *out, size_t out_len) {
    PinshotScreenResult *res = result_of(handle);
    if (!res) {
        return PINSHOT_SCREEN_ERR_FAILED;
    }
    if (res->status != PINSHOT_SCREEN_OK) {
        return res->status;
    }
    @autoreleasepool {
        size_t width = (size_t)res->width;
        size_t height = (size_t)res->height;
        if (width == 0u || height == 0u || width > SIZE_MAX / 4u / height) {
            res->status = PINSHOT_SCREEN_ERR_CONVERT;
            return res->status;
        }
        size_t expected = width * height * 4u;
        if (!out || out_len != expected) {
            return PINSHOT_SCREEN_ERR_CONVERT;
        }
        if (res->pixels) {
            memcpy(out, res->pixels, expected);
            return PINSHOT_SCREEN_OK;
        }
        if (!res->image) {
            res->status = PINSHOT_SCREEN_ERR_CONVERT;
            return res->status;
        }

        CGColorSpaceRef colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        if (!colorSpace) {
            res->status = PINSHOT_SCREEN_ERR_CONVERT;
            return res->status;
        }
        CGContextRef context = CGBitmapContextCreate(out, width, height, 8u, width * 4u,
            colorSpace, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
        CGColorSpaceRelease(colorSpace);
        if (!context) {
            res->status = PINSHOT_SCREEN_ERR_CONVERT;
            return res->status;
        }
        CGContextSetBlendMode(context, kCGBlendModeCopy);
        CGContextSetInterpolationQuality(context, kCGInterpolationNone);
        CGContextDrawImage(context, CGRectMake(0.0, 0.0, (CGFloat)width, (CGFloat)height), res->image);
        CGContextRelease(context);

        // CoreGraphics rendered premultiplied RGBA8; expose tightly packed straight RGBA8.
        size_t count = width * height;
        uint8_t *pixels = out;
        for (size_t i = 0u; i < count; i++) {
            uint8_t *px = pixels + i * 4u;
            uint32_t alpha = px[3];
            if (alpha == 0u) {
                px[0] = 0u;
                px[1] = 0u;
                px[2] = 0u;
            } else if (alpha != 255u) {
                uint32_t r = ((uint32_t)px[0] * 255u + alpha / 2u) / alpha;
                uint32_t g = ((uint32_t)px[1] * 255u + alpha / 2u) / alpha;
                uint32_t b = ((uint32_t)px[2] * 255u + alpha / 2u) / alpha;
                px[0] = (uint8_t)(r > 255u ? 255u : r);
                px[1] = (uint8_t)(g > 255u ? 255u : g);
                px[2] = (uint8_t)(b > 255u ? 255u : b);
            }
        }
        return PINSHOT_SCREEN_OK;
    }
}

extern uint64_t blood_ui_upload_external_pixels(uint64_t host, uint64_t slot,
    const uint8_t *pixels, uint64_t pixels_len, uint64_t w, uint64_t h,
    uint64_t row_bytes, uint64_t order) __attribute__((weak));

// Offline tests and check-screen link without the Blood UI runtime; a strong definition
// from pkg/ui's macOS shell overrides this weak fallback in the packaged app.
__attribute__((weak)) uint64_t blood_ui_upload_external_pixels(uint64_t host, uint64_t slot,
    const uint8_t *pixels, uint64_t pixels_len, uint64_t w, uint64_t h,
    uint64_t row_bytes, uint64_t order) {
    (void)host;
    (void)slot;
    (void)pixels;
    (void)pixels_len;
    (void)w;
    (void)h;
    (void)row_bytes;
    (void)order;
    return 0u;
}

int32_t pinshot_screen_upload_external(uint64_t handle, uint64_t host, uint64_t slot) {
    PinshotScreenResult *res = result_of(handle);
    if (!blood_ui_upload_external_pixels || !res
        || res->status != PINSHOT_SCREEN_OK || !res->pixels
        || host == 0u || slot == 0u) {
        return 0;
    }
    uint64_t w = (uint64_t)res->width;
    uint64_t h = (uint64_t)res->height;
    uint64_t pixels_len = w * h * 4u;
    uint64_t row_bytes = w * 4u;
    uint64_t uploaded = blood_ui_upload_external_pixels(host, slot, res->pixels,
        pixels_len, w, h, row_bytes, 0u);
    return uploaded != 0u ? 1 : 0;
}

int32_t pinshot_screen_crop_rgba(uint64_t handle, uint32_t px_x, uint32_t px_y,
    uint32_t px_w, uint32_t px_h, uint8_t *out, size_t out_len) {
    PinshotScreenResult *res = result_of(handle);
    if (!res) {
        return PINSHOT_SCREEN_ERR_FAILED;
    }
    if (res->status != PINSHOT_SCREEN_OK) {
        return res->status;
    }
    if (!res->pixels || !out || px_w == 0u || px_h == 0u) {
        return PINSHOT_SCREEN_ERR_CONVERT;
    }
    if ((uint64_t)px_x > (uint64_t)res->width
        || (uint64_t)px_w > (uint64_t)res->width - (uint64_t)px_x
        || (uint64_t)px_y > (uint64_t)res->height
        || (uint64_t)px_h > (uint64_t)res->height - (uint64_t)px_y) {
        return PINSHOT_SCREEN_ERR_CONVERT;
    }
    uint64_t row_bytes64 = (uint64_t)px_w * 4u;
    if (row_bytes64 == 0u || (uint64_t)px_h > (uint64_t)SIZE_MAX / row_bytes64) {
        return PINSHOT_SCREEN_ERR_CONVERT;
    }
    size_t total = (size_t)(row_bytes64 * (uint64_t)px_h);
    if (out_len != total) {
        return PINSHOT_SCREEN_ERR_CONVERT;
    }
    size_t row_bytes = (size_t)row_bytes64;
    for (uint32_t row = 0u; row < px_h; row++) {
        size_t src_off = (((size_t)px_y + (size_t)row) * (size_t)res->width
            + (size_t)px_x) * 4u;
        memcpy(out + (size_t)row * row_bytes, res->pixels + src_off, row_bytes);
    }
    return PINSHOT_SCREEN_OK;
}

static int64_t pinshot_clamp_i64(int64_t value, int64_t lo, int64_t hi) {
    if (value < lo) return lo;
    if (value > hi) return hi;
    return value;
}

static int64_t pinshot_round_i64(double value) {
    if (isnan(value)) return 0;
    if (value >= 9000000000000000000.0) return INT64_MAX;
    if (value <= -9000000000000000000.0) return INT64_MIN;
    return (int64_t)llround(value);
}

static double pinshot_rgb_diff(const uint8_t *pixels, uint64_t off_a, uint64_t off_b) {
    double dr = (double)pixels[off_a] - (double)pixels[off_b];
    double dg = (double)pixels[off_a + 1u] - (double)pixels[off_b + 1u];
    double db = (double)pixels[off_a + 2u] - (double)pixels[off_b + 2u];
    return hypot(hypot(dr, dg), db);
}

static int64_t pinshot_snap_vertical_pixels(const PinshotScreenResult *res,
    int64_t logical_w, int64_t logical_h, int64_t edge_x, int64_t y0, int64_t y1,
    int64_t radius_pt) {
    int64_t fw = (int64_t)res->width;
    int64_t fh = (int64_t)res->height;
    double sx = (double)fw / (double)logical_w;
    double sy = (double)fh / (double)logical_h;

    int64_t min_y = y0 < y1 ? y0 : y1;
    int64_t max_y = y0 < y1 ? y1 : y0;
    int64_t py0 = pinshot_clamp_i64(pinshot_round_i64((double)min_y * sy), 0, fh);
    int64_t py1 = pinshot_clamp_i64(pinshot_round_i64((double)max_y * sy), 0, fh);
    int64_t span = py1 - py0;
    if (span < 4) {
        return -1;
    }

    int64_t center_b = pinshot_clamp_i64(pinshot_round_i64((double)edge_x * sx), 1, fw - 1);
    int64_t rad_px = pinshot_round_i64((double)radius_pt * sx);
    if (rad_px < 1) rad_px = 1;
    if (rad_px > fw) rad_px = fw;
    int64_t lo_b = center_b - rad_px;
    if (lo_b < 1) lo_b = 1;
    int64_t hi_b = center_b + rad_px;
    if (hi_b > fw - 1) hi_b = fw - 1;
    int64_t step_y = span > PINSHOT_SNAP_MAX_EDGE_SAMPLES ? span / PINSHOT_SNAP_MAX_EDGE_SAMPLES : 1;
    uint64_t stride = (uint64_t)res->width;
    const uint8_t *pixels = res->pixels;

    int64_t best_b = -1;
    int64_t best_dist = rad_px + 1;
    double best_mean = 0.0;
    for (int64_t b = lo_b; b <= hi_b; b++) {
        double sum = 0.0;
        int64_t support = 0;
        int64_t samples = 0;
        for (int64_t py = py0; py < py1; py += step_y) {
            uint64_t row = (uint64_t)py * stride;
            uint64_t off_l = (row + (uint64_t)(b - 1)) * 4u;
            uint64_t off_r = (row + (uint64_t)b) * 4u;
            double d = pinshot_rgb_diff(pixels, off_l, off_r);
            sum += d;
            if (d >= PINSHOT_SNAP_MIN_MEAN_DIFF) support += 1;
            samples += 1;
        }
        if (samples > 0) {
            double mean = sum / (double)samples;
            double frac = (double)support / (double)samples;
            if (mean >= PINSHOT_SNAP_MIN_MEAN_DIFF && frac >= PINSHOT_SNAP_MIN_SUPPORT_FRAC) {
                int64_t dist = b >= center_b ? b - center_b : center_b - b;
                if (dist < best_dist || (dist == best_dist && mean > best_mean)) {
                    best_b = b;
                    best_dist = dist;
                    best_mean = mean;
                }
            }
        }
    }
    if (best_b < 0) {
        return -1;
    }
    return pinshot_clamp_i64(pinshot_round_i64((double)best_b / sx), 0, logical_w);
}

static int64_t pinshot_snap_horizontal_pixels(const PinshotScreenResult *res,
    int64_t logical_w, int64_t logical_h, int64_t edge_y, int64_t x0, int64_t x1,
    int64_t radius_pt) {
    int64_t fw = (int64_t)res->width;
    int64_t fh = (int64_t)res->height;
    double sx = (double)fw / (double)logical_w;
    double sy = (double)fh / (double)logical_h;

    int64_t min_x = x0 < x1 ? x0 : x1;
    int64_t max_x = x0 < x1 ? x1 : x0;
    int64_t px0 = pinshot_clamp_i64(pinshot_round_i64((double)min_x * sx), 0, fw);
    int64_t px1 = pinshot_clamp_i64(pinshot_round_i64((double)max_x * sx), 0, fw);
    int64_t span = px1 - px0;
    if (span < 4) {
        return -1;
    }

    int64_t center_b = pinshot_clamp_i64(pinshot_round_i64((double)edge_y * sy), 1, fh - 1);
    int64_t rad_px = pinshot_round_i64((double)radius_pt * sy);
    if (rad_px < 1) rad_px = 1;
    if (rad_px > fh) rad_px = fh;
    int64_t lo_b = center_b - rad_px;
    if (lo_b < 1) lo_b = 1;
    int64_t hi_b = center_b + rad_px;
    if (hi_b > fh - 1) hi_b = fh - 1;
    int64_t step_x = span > PINSHOT_SNAP_MAX_EDGE_SAMPLES ? span / PINSHOT_SNAP_MAX_EDGE_SAMPLES : 1;
    uint64_t stride = (uint64_t)res->width;
    const uint8_t *pixels = res->pixels;

    int64_t best_b = -1;
    int64_t best_dist = rad_px + 1;
    double best_mean = 0.0;
    for (int64_t b = lo_b; b <= hi_b; b++) {
        double sum = 0.0;
        int64_t support = 0;
        int64_t samples = 0;
        uint64_t row_t = (uint64_t)(b - 1) * stride;
        uint64_t row_b = (uint64_t)b * stride;
        for (int64_t px = px0; px < px1; px += step_x) {
            uint64_t off_t = (row_t + (uint64_t)px) * 4u;
            uint64_t off_b = (row_b + (uint64_t)px) * 4u;
            double d = pinshot_rgb_diff(pixels, off_t, off_b);
            sum += d;
            if (d >= PINSHOT_SNAP_MIN_MEAN_DIFF) support += 1;
            samples += 1;
        }
        if (samples > 0) {
            double mean = sum / (double)samples;
            double frac = (double)support / (double)samples;
            if (mean >= PINSHOT_SNAP_MIN_MEAN_DIFF && frac >= PINSHOT_SNAP_MIN_SUPPORT_FRAC) {
                int64_t dist = b >= center_b ? b - center_b : center_b - b;
                if (dist < best_dist || (dist == best_dist && mean > best_mean)) {
                    best_b = b;
                    best_dist = dist;
                    best_mean = mean;
                }
            }
        }
    }
    if (best_b < 0) {
        return -1;
    }
    return pinshot_clamp_i64(pinshot_round_i64((double)best_b / sy), 0, logical_h);
}

int64_t pinshot_screen_snap_edge(uint64_t handle, int32_t vertical, int64_t logical_w,
    int64_t logical_h, int64_t edge, int64_t span0, int64_t span1, int64_t radius_pt) {
    PinshotScreenResult *res = result_of(handle);
    if (!res || res->status != PINSHOT_SCREEN_OK || !res->pixels) {
        return -1;
    }
    if (logical_w <= 0 || logical_h <= 0 || radius_pt <= 0) {
        return -1;
    }
    if (res->width < 2u || res->height < 2u) {
        return -1;
    }
    if (vertical != 0) {
        return pinshot_snap_vertical_pixels(res, logical_w, logical_h, edge, span0, span1, radius_pt);
    }
    return pinshot_snap_horizontal_pixels(res, logical_w, logical_h, edge, span0, span1, radius_pt);
}
