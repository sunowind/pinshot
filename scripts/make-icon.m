// Deterministic Pinshot application icon renderer.
// Usage: make-icon <output.iconset directory>
// Generates the ten PNG assets expected by `iconutil -c icns`.
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>

typedef struct {
    const char *name;
    uint32_t pixels;
} IconEntry;

static const IconEntry kEntries[] = {
    {"icon_16x16.png", 16u},
    {"icon_16x16@2x.png", 32u},
    {"icon_32x32.png", 32u},
    {"icon_32x32@2x.png", 64u},
    {"icon_128x128.png", 128u},
    {"icon_128x128@2x.png", 256u},
    {"icon_256x256.png", 256u},
    {"icon_256x256@2x.png", 512u},
    {"icon_512x512.png", 512u},
    {"icon_512x512@2x.png", 1024u},
};

static CGColorRef create_color(CGColorSpaceRef space, CGFloat r, CGFloat g, CGFloat b, CGFloat a) {
    CGFloat components[4] = {r, g, b, a};
    return CGColorCreate(space, components);
}

static void stroke_corner_mark(CGContextRef ctx, CGPoint corner, CGPoint horizontal, CGPoint vertical) {
    CGContextBeginPath(ctx);
    CGContextMoveToPoint(ctx, horizontal.x, horizontal.y);
    CGContextAddLineToPoint(ctx, corner.x, corner.y);
    CGContextAddLineToPoint(ctx, vertical.x, vertical.y);
    CGContextStrokePath(ctx);
}

static CGImageRef create_icon_image(uint32_t pixels, CGColorSpaceRef space) {
    const size_t width = pixels;
    const size_t height = pixels;
    const CGFloat size = (CGFloat)pixels;

    CGContextRef ctx = CGBitmapContextCreate(NULL, width, height, 8u, width * 4u, space,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    if (ctx == NULL) return NULL;

    // Draw in top-left, y-down coordinates so geometry matches the visual layout.
    CGContextTranslateCTM(ctx, 0.0, size);
    CGContextScaleCTM(ctx, 1.0, -1.0);
    CGContextSetShouldAntialias(ctx, true);
    CGContextSetAllowsAntialiasing(ctx, true);

    const CGFloat margin = size * 0.08;
    const CGRect tile = CGRectInset(CGRectMake(0.0, 0.0, size, size), margin, margin);
    const CGFloat radius = CGRectGetWidth(tile) * 0.225;
    CGPathRef tilePath = CGPathCreateWithRoundedRect(tile, radius, radius, NULL);

    CGColorRef top = create_color(space, 0x1E / 255.0, 0x24 / 255.0, 0x30 / 255.0, 1.0);
    CGColorRef bottom = create_color(space, 0x11 / 255.0, 0x15 / 255.0, 0x1D / 255.0, 1.0);
    CGColorRef border = create_color(space, 1.0, 1.0, 1.0, 0.16);
    CGColorRef white = create_color(space, 1.0, 1.0, 1.0, 0.92);
    CGColorRef coral = create_color(space, 0xFF / 255.0, 0x4D / 255.0, 0x4F / 255.0, 1.0);
    CGColorRef hole = create_color(space, 0x11 / 255.0, 0x15 / 255.0, 0x1D / 255.0, 1.0);

    // Background: rounded dark gradient tile.
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, tilePath);
    CGContextClip(ctx);
    CGFloat gradientComponents[8] = {
        0x1E / 255.0, 0x24 / 255.0, 0x30 / 255.0, 1.0,
        0x11 / 255.0, 0x15 / 255.0, 0x1D / 255.0, 1.0,
    };
    CGFloat locations[2] = {0.0, 1.0};
    CGGradientRef gradient = CGGradientCreateWithColorComponents(space, gradientComponents, locations, 2u);
    if (gradient != NULL) {
        CGContextDrawLinearGradient(ctx, gradient,
            CGPointMake(CGRectGetMinX(tile), CGRectGetMinY(tile)),
            CGPointMake(CGRectGetMaxX(tile), CGRectGetMaxY(tile)),
            0u);
        CGGradientRelease(gradient);
    }
    CGContextRestoreGState(ctx);

    // Soft inset rim.
    const CGFloat borderWidth = fmax(1.0, size * 0.010);
    const CGFloat borderRadius = fmax(0.0, radius - borderWidth * 0.5);
    CGRect borderRect = CGRectInset(tile, borderWidth * 0.5, borderWidth * 0.5);
    CGPathRef borderPath = CGPathCreateWithRoundedRect(borderRect, borderRadius, borderRadius, NULL);
    CGContextAddPath(ctx, borderPath);
    CGContextSetLineWidth(ctx, borderWidth);
    CGContextSetStrokeColorWithColor(ctx, border);
    CGContextStrokePath(ctx);
    CGPathRelease(borderPath);

    // White viewfinder corner marks.
    const CGFloat frameInset = size * 0.27;
    const CGFloat frameMin = frameInset;
    const CGFloat frameMax = size - frameInset;
    const CGFloat arm = fmax(size * 0.10, 2.0);
    const CGFloat markWidth = fmax(size * 0.038, 1.25);
    CGContextSaveGState(ctx);
    CGContextSetLineWidth(ctx, markWidth);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);
    CGContextSetStrokeColorWithColor(ctx, white);
    stroke_corner_mark(ctx, CGPointMake(frameMin, frameMin),
        CGPointMake(frameMin, frameMin + arm), CGPointMake(frameMin + arm, frameMin));
    stroke_corner_mark(ctx, CGPointMake(frameMax, frameMin),
        CGPointMake(frameMax - arm, frameMin), CGPointMake(frameMax, frameMin + arm));
    stroke_corner_mark(ctx, CGPointMake(frameMax, frameMax),
        CGPointMake(frameMax, frameMax - arm), CGPointMake(frameMax - arm, frameMax));
    stroke_corner_mark(ctx, CGPointMake(frameMin, frameMax),
        CGPointMake(frameMin + arm, frameMax), CGPointMake(frameMin, frameMax - arm));
    CGContextRestoreGState(ctx);

    // Coral pin/focus marker, tilted diagonally with a dark eye.
    const CGFloat pinLength = size * 0.27;
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, size * 0.50, size * 0.50);
    CGContextRotateCTM(ctx, -M_PI / 5.0);
    CGContextScaleCTM(ctx, pinLength, pinLength);
    CGContextSetFillColorWithColor(ctx, coral);
    CGContextBeginPath(ctx);
    CGContextMoveToPoint(ctx, 0.0, 0.67);
    CGContextAddLineToPoint(ctx, -0.335, -0.178);
    CGContextAddLineToPoint(ctx, 0.335, -0.178);
    CGContextClosePath(ctx);
    CGContextFillPath(ctx);
    CGContextFillEllipseInRect(ctx, CGRectMake(-0.36, -0.67, 0.72, 0.72));
    CGContextSetFillColorWithColor(ctx, hole);
    CGContextFillEllipseInRect(ctx, CGRectMake(-0.135, -0.445, 0.27, 0.27));
    CGContextRestoreGState(ctx);

    CGImageRef image = CGBitmapContextCreateImage(ctx);
    CGPathRelease(tilePath);
    CGColorRelease(top);
    CGColorRelease(bottom);
    CGColorRelease(border);
    CGColorRelease(white);
    CGColorRelease(coral);
    CGColorRelease(hole);
    CGContextRelease(ctx);
    return image;
}

static BOOL write_png(CGImageRef image, NSString *path) {
    NSURL *url = [NSURL fileURLWithPath:path];
    CGImageDestinationRef destination = CGImageDestinationCreateWithURL(
        (__bridge CFURLRef)url, CFSTR("public.png"), 1u, NULL);
    if (destination == NULL) return NO;
    CGImageDestinationAddImage(destination, image, NULL);
    BOOL ok = CGImageDestinationFinalize(destination) ? YES : NO;
    CFRelease(destination);
    return ok;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc != 2) {
            fprintf(stderr, "usage: make-icon <output.iconset directory>\n");
            return 2;
        }
        NSString *directory = [NSString stringWithUTF8String:argv[1]];
        NSError *error = nil;
        if (![[NSFileManager defaultManager] createDirectoryAtPath:directory
                                       withIntermediateDirectories:YES
                                                        attributes:nil
                                                             error:&error]) {
            fprintf(stderr, "make-icon: cannot create %s: %s\n", argv[1],
                error != nil ? error.localizedDescription.UTF8String : "unknown error");
            return 1;
        }
        CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        if (space == NULL) {
            fprintf(stderr, "make-icon: cannot create sRGB color space\n");
            return 1;
        }
        for (size_t i = 0u; i < sizeof(kEntries) / sizeof(kEntries[0]); i++) {
            CGImageRef image = create_icon_image(kEntries[i].pixels, space);
            if (image == NULL) {
                fprintf(stderr, "make-icon: failed to render %s\n", kEntries[i].name);
                CGColorSpaceRelease(space);
                return 1;
            }
            NSString *path = [directory stringByAppendingPathComponent:
                [NSString stringWithUTF8String:kEntries[i].name]];
            BOOL ok = write_png(image, path);
            CGImageRelease(image);
            if (!ok) {
                fprintf(stderr, "make-icon: failed to write %s\n", path.UTF8String);
                CGColorSpaceRelease(space);
                return 1;
            }
        }
        CGColorSpaceRelease(space);
        return 0;
    }
}
