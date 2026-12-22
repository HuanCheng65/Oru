// Designs the Finder window of Oru's disk image: its size, its background
// and where the two icons sit. Written straight into the image's .DS_Store,
// so that packing needs neither Finder nor permission to control it.
//
// Usage: dmg-window <mounted volume> <background.svg>
//
// The positions match background.svg, whose arrow points from one icon to
// the other.
#import <AppKit/AppKit.h>
#import <CoreServices/CoreServices.h>

static const CGFloat kTitleBar = 28;

static void fail(NSString *what) {
    fprintf(stderr, "dmg-window: %s\n", what.UTF8String);
    exit(1);
}

static void put32(NSMutableData *d, uint32_t v) {
    v = CFSwapInt32HostToBig(v);
    [d appendBytes:&v length:4];
}

/// The picture at its own size and at twice that, for Retina screens.
static NSData *render(NSImage *svg) {
    NSMutableArray *reps = [NSMutableArray array];
    for (int scale = 1; scale <= 2; scale++) {
        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
            pixelsWide:svg.size.width * scale pixelsHigh:svg.size.height * scale bitsPerSample:8 samplesPerPixel:4
            hasAlpha:YES isPlanar:NO colorSpaceName:NSCalibratedRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
        rep = [rep bitmapImageRepByRetaggingWithColorSpace:NSColorSpace.sRGBColorSpace];
        rep.size = svg.size;
        NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
        [svg drawInRect:(NSRect){NSZeroPoint, svg.size}];
        [NSGraphicsContext.currentContext flushGraphics];
        [reps addObject:rep];
    }
    return [NSBitmapImageRep TIFFRepresentationOfImageRepsInArray:reps usingCompression:NSTIFFCompressionLZW factor:0];
}

/// The classic alias record Finder finds the background by.
static NSData *aliasTo(NSString *path) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    AliasHandle alias = NULL;
    Boolean isFolder;
    OSErr e = FSNewAliasFromPath(NULL, path.fileSystemRepresentation, 0, &alias, &isFolder);
    if (e != noErr) fail([NSString stringWithFormat:@"no alias to %@: %d", path, e]);
    return [NSData dataWithBytes:*alias length:GetAliasSize(alias)];
#pragma clang diagnostic pop
}

static NSData *plist(NSDictionary *d) {
    NSError *e;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:d format:NSPropertyListBinaryFormat_v1_0 options:0 error:&e];
    if (!data) fail(e.description);
    return data;
}

/// One record: a file's name ("." is the folder), a code, a type and its value.
static NSData *record(NSString *name, const char *code, const char *type, NSData *value) {
    NSMutableData *d = [NSMutableData data];
    put32(d, (uint32_t)name.length);
    [d appendData:[name dataUsingEncoding:NSUTF16BigEndianStringEncoding]];
    [d appendBytes:code length:4];
    [d appendBytes:type length:4];
    if (!strcmp(type, "blob")) put32(d, (uint32_t)value.length);
    [d appendData:value];
    return d;
}

static NSData *place(CGFloat x, CGFloat y) {
    NSMutableData *d = [NSMutableData data];
    put32(d, x);
    put32(d, y);
    put32(d, 0xffffffff);
    put32(d, 0xffff0000);
    return d;
}

/// A .DS_Store is a "Bud1" file: blocks handed out by a buddy allocator,
/// addressed as offset | log2(size). Here there are three: the allocator's
/// own, the head of the tree "DSDB", and the one leaf holding every record.
static NSData *store(NSArray<NSData *> *records) {
    const uint32_t head = 0x20 | 5, leaf = 0x1000 | 12, root = 0x2000 | 11;
    NSMutableData *page = [NSMutableData data];
    put32(page, 0);
    put32(page, (uint32_t)records.count);
    for (NSData *r in records) [page appendData:r];
    if (page.length > 0x1000) fail(@"the records need more than one page");

    NSMutableData *tree = [NSMutableData data];
    for (NSNumber *n in @[@2, @0, @(records.count), @1, @0x1000]) put32(tree, n.unsignedIntValue);

    NSMutableData *blocks = [NSMutableData data];
    put32(blocks, 3);
    put32(blocks, 0);
    put32(blocks, root);
    put32(blocks, head);
    put32(blocks, leaf);
    [blocks increaseLengthBy:4 * (256 - 3)];
    put32(blocks, 1);
    [blocks appendBytes:"\4DSDB" length:5];
    put32(blocks, 1);
    // What is free, by size: the gaps between the blocks, then everything after.
    for (int bits = 0; bits < 32; bits++) {
        NSMutableArray *free = [NSMutableArray array];
        if (bits >= 6 && bits <= 11) [free addObject:@(1u << bits)];
        if (bits == 11) [free addObject:@0x2800];
        if (bits == 12) [free addObject:@0x3000];
        if (bits >= 14 && bits <= 30) [free addObject:@(1u << bits)];
        put32(blocks, (uint32_t)free.count);
        for (NSNumber *n in free) put32(blocks, n.unsignedIntValue);
    }

    NSMutableData *file = [NSMutableData data];
    put32(file, 1);
    [file appendBytes:"Bud1" length:4];
    for (NSNumber *n in @[@0x2000, @0x800, @0x2000, @0x100c, @0x87, @0x200b, @0]) put32(file, n.unsignedIntValue);
    // Offsets count from after the first four bytes.
    file.length = 4 + 0x2800;
    [file replaceBytesInRange:NSMakeRange(4 + 0x20, tree.length) withBytes:tree.bytes];
    [file replaceBytesInRange:NSMakeRange(4 + 0x1000, page.length) withBytes:page.bytes];
    [file replaceBytesInRange:NSMakeRange(4 + 0x2000, blocks.length) withBytes:blocks.bytes];
    return file;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 3) fail(@"usage: dmg-window <mounted volume> <background.svg>");
        NSString *volume = @(argv[1]);
        NSImage *svg = [[NSImage alloc] initWithContentsOfFile:@(argv[2])];
        if (!svg) fail(@"the background cannot be read");
        NSError *e;

        NSString *folder = [volume stringByAppendingPathComponent:@".background"];
        NSString *picture = [folder stringByAppendingPathComponent:@"background.tiff"];
        if (![NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:NO attributes:nil error:&e]
            || ![render(svg) writeToFile:picture options:0 error:&e]) fail(e.description);
        NSData *bookmark = [[NSURL fileURLWithPath:picture] bookmarkDataWithOptions:0 includingResourceValuesForKeys:nil relativeToURL:nil error:&e];
        if (!bookmark) fail(e.description);

        NSSize size = svg.size;
        NSDictionary *window = @{
            @"WindowBounds": [NSString stringWithFormat:@"{{240, 240}, {%g, %g}}", size.width, size.height + kTitleBar],
            @"ContainerShowSidebar": @NO, @"ShowSidebar": @NO, @"ShowToolbar": @NO, @"ShowTabView": @NO,
            @"ShowStatusBar": @NO, @"ShowPathbar": @NO,
        };
        NSDictionary *icons = @{
            @"viewOptionsVersion": @1, @"arrangeBy": @"none", @"iconSize": @128.0, @"textSize": @13.0, @"labelOnBottom": @YES,
            @"gridSpacing": @100.0, @"gridOffsetX": @0.0, @"gridOffsetY": @0.0, @"showIconPreview": @NO, @"showItemInfo": @NO,
            @"backgroundType": @2, @"backgroundImageAlias": aliasTo(picture),
            @"backgroundColorRed": @1.0, @"backgroundColorGreen": @1.0, @"backgroundColorBlue": @1.0,
        };
        NSMutableData *one = [NSMutableData data];
        put32(one, 1);
        // In the tree's order: by name, then by code.
        NSData *file = store(@[
            record(@".", "bwsp", "blob", plist(window)),
            record(@".", "icvl", "type", [NSData dataWithBytes:"icnv" length:4]),
            record(@".", "icvp", "blob", plist(icons)),
            record(@".", "pBBk", "blob", bookmark),
            record(@".", "vSrn", "long", one),
            record(@"Applications", "Iloc", "blob", place(515, 186)),
            record(@"Oru.app", "Iloc", "blob", place(145, 186)),
        ]);
        if (![file writeToFile:[volume stringByAppendingPathComponent:@".DS_Store"] options:0 error:&e]) fail(e.description);
    }
    return 0;
}
