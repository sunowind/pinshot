#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <CoreGraphics/CoreGraphics.h>

#include <dispatch/dispatch.h>
#include <math.h>
#include <stdint.h>
#include <stdlib.h>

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

typedef struct PinshotWindowRect {
    int64_t x0;
    int64_t y0;
    int64_t x1;
    int64_t y1;
    int32_t layer;
} PinshotWindowRect;

typedef struct PinshotScreenResult {
    CGImageRef image;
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
    if (list.count == 0) {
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
    res->windows = buf;
    res->window_count = count;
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
    res->image = CGImageRetain(shotBox.image);
    if (!res->image) {
        res->status = PINSHOT_SCREEN_ERR_ALLOC;
        return;
    }
    res->width = (uint32_t)width;
    res->height = (uint32_t)height;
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
    if (res->image) {
        CGImageRelease(res->image);
        res->image = NULL;
    }
    if (res->windows) {
        free(res->windows);
        res->windows = NULL;
        res->window_count = 0u;
    }
    free(res);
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
        if (!res->image) {
            res->status = PINSHOT_SCREEN_ERR_CONVERT;
            return res->status;
        }
        size_t width = (size_t)res->width;
        size_t height = (size_t)res->height;
        size_t expected = width * height * 4u;
        if (!out || out_len != expected) {
            return PINSHOT_SCREEN_ERR_CONVERT;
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
