#include <CoreFoundation/CoreFoundation.h>
// Before CoreServices, whose importer interface is declared only after it.
#include <CoreFoundation/CFPlugInCOM.h>
#import <CoreServices/CoreServices.h>
#import <Foundation/Foundation.h>
#import <os/log.h>
#include "arccore.h"

// Lets Spotlight find an archive by the names of what it holds. A classic
// importer, as Spotlight's file import extensions do nothing on macOS.
// macOS reads ZIP, tar and cpio itself, and prefers its own importer for
// them, so Info.plist claims only formats it does not know. Spotlight takes
// this up from any registered copy of the app, a local build included.

/// The factory in Info.plist.
#define FACTORY_ID CFSTR("A2B0D1C3-5E0B-4C39-9A62-0F6B7C1D8E54")

typedef struct {
    MDImporterInterfaceStruct *interface;
    CFUUIDRef factory;
    UInt32 references;
} Importer;

/// Ends the process on a broken build: Spotlight only skips the file.
static void stop(NSString *reason) {
    os_log_fault(OS_LOG_DEFAULT, "Oru Spotlight importer: %{public}@", reason);
    abort();
}

/// The value of an engine reply; nil, with why, when the call failed.
static id take(char *raw, NSString **error) {
    NSData *data = [NSData dataWithBytesNoCopy:raw length:strlen(raw) freeWhenDone:NO];
    NSDictionary *reply = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (!reply) stop(@"arccore returned no JSON");
    if (reply[@"err"]) *error = [reply[@"err"] description];
    arc_string_free(raw);
    return reply[@"ok"];
}

static void loadSevenZip(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSBundle *bundle = [NSBundle bundleWithIdentifier:@"moe.rion.oru.spotlight"];
        NSString *path = [bundle.privateFrameworksPath stringByAppendingPathComponent:@"lib7zarc.dylib"];
        NSString *error = nil;
        take(arc_load_sevenzip(path.fileSystemRepresentation), &error);
        if (error) stop([NSString stringWithFormat:@"loading %@: %@", path, error]);
    });
}

static Boolean importFile(void *this, CFMutableDictionaryRef attributes, CFStringRef type, CFStringRef path) {
    @autoreleasepool {
        loadSevenZip();
        ArcHandle *archive = NULL;
        NSString *error = nil;
        NSDictionary *info = take(arc_open(((__bridge NSString *)path).fileSystemRepresentation, NULL, &archive), &error);
        if (archive) arc_close(archive);
        if (error) {
            // Damaged, or its names are encrypted: there are none to give.
            os_log_info(OS_LOG_DEFAULT, "Oru Spotlight importer: %{private}@: %{public}@", (__bridge NSString *)path, error);
            return FALSE;
        }
        // Each file and folder name once, however many paths it is part of.
        NSMutableOrderedSet<NSString *> *names = [NSMutableOrderedSet orderedSet];
        for (NSDictionary *entry in info[@"entries"]) {
            [names addObjectsFromArray:[entry[@"path"] componentsSeparatedByString:@"/"]];
        }
        ((__bridge NSMutableDictionary *)attributes)[(__bridge NSString *)kMDItemTextContent] = [names.array componentsJoinedByString:@"\n"];
        return TRUE;
    }
}

// MARK: - CFPlugIn

static ULONG retainImporter(void *this) {
    return ++((Importer *)this)->references;
}

static ULONG releaseImporter(void *this) {
    Importer *importer = this;
    if (--importer->references > 0) return importer->references;
    CFPlugInRemoveInstanceForFactory(importer->factory);
    CFRelease(importer->factory);
    free(importer);
    return 0;
}

static HRESULT queryInterface(void *this, REFIID iid, LPVOID *out) {
    CFUUIDRef wanted = CFUUIDCreateFromUUIDBytes(kCFAllocatorDefault, iid);
    BOOL known = CFEqual(wanted, kMDImporterInterfaceID) || CFEqual(wanted, IUnknownUUID);
    CFRelease(wanted);
    *out = known ? this : NULL;
    if (!known) return E_NOINTERFACE;
    retainImporter(this);
    return S_OK;
}

static MDImporterInterfaceStruct interface = {NULL, queryInterface, retainImporter, releaseImporter, importFile};

/// Named in Info.plist.
void *OruImporterFactory(CFAllocatorRef allocator, CFUUIDRef type) {
    if (!CFEqual(type, kMDImporterTypeID)) return NULL;
    Importer *importer = malloc(sizeof(Importer));
    *importer = (Importer){&interface, CFUUIDCreateFromString(kCFAllocatorDefault, FACTORY_ID), 1};
    CFPlugInAddInstanceForFactory(importer->factory);
    return importer;
}
