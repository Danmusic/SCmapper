#import <Cocoa/Cocoa.h>

int main(int argc, const char* argv[]) {
    @autoreleasepool {
        const int S = 1024;
        NSBitmapImageRep* rep = [[NSBitmapImageRep alloc]
            initWithBitmapDataPlanes:NULL pixelsWide:S pixelsHigh:S bitsPerSample:8
                     samplesPerPixel:4 hasAlpha:YES isPlanar:NO
                      colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
        NSGraphicsContext* ctx = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
        [NSGraphicsContext saveGraphicsState];
        [NSGraphicsContext setCurrentContext:ctx];

        NSRectFillUsingOperation(NSMakeRect(0, 0, S, S), NSCompositingOperationClear);

        // Rounded body with soft shadow (824 x 824, centered)
        NSBezierPath* body = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(100, 100, 824, 824)
                                                             xRadius:185 yRadius:185];
        [NSGraphicsContext saveGraphicsState];
        NSShadow* sh = [NSShadow new];
        sh.shadowOffset = NSMakeSize(0, -12);
        sh.shadowBlurRadius = 24;
        sh.shadowColor = [NSColor colorWithCalibratedWhite:0 alpha:0.45];
        [sh set];
        NSGradient* bg = [[NSGradient alloc]
            initWithStartingColor:[NSColor colorWithCalibratedRed:0.20 green:0.22 blue:0.29 alpha:1]
                      endingColor:[NSColor colorWithCalibratedRed:0.06 green:0.07 blue:0.10 alpha:1]];
        [bg drawInBezierPath:body angle:270];
        [NSGraphicsContext restoreGraphicsState];

        // Seven LED meter bars, 12 segments each
        int lit[7] = {4, 7, 10, 8, 11, 6, 9};
        NSColor* green  = [NSColor colorWithCalibratedRed:0.25 green:0.85 blue:0.45 alpha:1];
        NSColor* yellow = [NSColor colorWithCalibratedRed:1.00 green:0.80 blue:0.20 alpha:1];
        NSColor* red    = [NSColor colorWithCalibratedRed:1.00 green:0.30 blue:0.25 alpha:1];
        NSColor* unlit  = [NSColor colorWithCalibratedWhite:1 alpha:0.09];

        const CGFloat barW = 56, gapX = 28, segH = 34, gapY = 7;
        const CGFloat startX = 232, baseY = 270;
        for (int b = 0; b < 7; ++b) {
            for (int j = 0; j < 12; ++j) {
                NSColor* c = unlit;
                if (j < lit[b]) c = (j < 8) ? green : (j < 10 ? yellow : red);
                NSRect r = NSMakeRect(startX + b * (barW + gapX), baseY + j * (segH + gapY), barW, segH);
                [c setFill];
                [[NSBezierPath bezierPathWithRoundedRect:r xRadius:9 yRadius:9] fill];
            }
        }

        [NSGraphicsContext restoreGraphicsState];

        NSData* png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        [png writeToFile:[NSString stringWithUTF8String:argv[1]] atomically:YES];
    }
    return 0;
}
