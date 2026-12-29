/* Draws the app's icon. To change it:
 *   clang -fobjc-arc -framework AppKit mac/icon.m -o /tmp/icon && /tmp/icon /tmp/Hyprblood.iconset
 *   iconutil -c icns /tmp/Hyprblood.iconset -o mac/Hyprblood.icns */
#import <AppKit/AppKit.h>

static void tile(double x, double y, double w, double h, bool lit) {
    NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(x, y, w, h) xRadius:44 yRadius:44];
    if (!lit) { [[NSColor colorWithWhite:1 alpha:0.16] setFill]; [p fill]; return; }
    NSColor *a = [NSColor colorWithSRGBRed:0.20 green:0.80 blue:1 alpha:1], *b = [NSColor colorWithSRGBRed:0 green:1 blue:0.6 alpha:1];
    [[[NSGradient alloc] initWithStartingColor:a endingColor:b] drawInBezierPath:p angle:-45];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2) return 2;
        NSString *dir = @(argv[1]);
        [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        for (int size = 16; size <= 512; size *= 2) for (int scale = 1; scale <= 2; scale++) {
            int px = size * scale;
            NSBitmapImageRep *r = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:px pixelsHigh:px bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSCalibratedRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
            NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:r];
            NSAffineTransform *t = [NSAffineTransform transform];
            [t scaleBy:px / 1024.0];
            [t concat];
            NSBezierPath *back = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(100, 100, 824, 824) xRadius:186 yRadius:186];
            [[[NSGradient alloc] initWithStartingColor:[NSColor colorWithSRGBRed:0.17 green:0.19 blue:0.27 alpha:1] endingColor:[NSColor colorWithSRGBRed:0.07 green:0.08 blue:0.13 alpha:1]] drawInBezierPath:back angle:-90];
            tile(212, 212, 280, 600, true);
            tile(532, 532, 280, 280, false);
            tile(532, 212, 280, 280, false);
            NSString *name = [NSString stringWithFormat:@"icon_%dx%d%s.png", size, size, scale == 2 ? "@2x" : ""];
            [[r representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:[dir stringByAppendingPathComponent:name] atomically:YES];
        }
    }
}
