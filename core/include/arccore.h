/* C interface of arccore (see core/src/lib.rs).
 *
 * Calls that can fail return a heap JSON string: {"ok": ...} or
 * {"err": {"kind": ..., "detail": ...}}. Free it with arc_string_free.
 * Progress callbacks run on worker threads; return false to cancel. */
#ifndef ARCCORE_H
#define ARCCORE_H

#include <stdbool.h>
#include <stdint.h>

typedef struct ArcHandle ArcHandle;
typedef bool (*ArcProgressFn)(void *ctx, uint64_t done, uint64_t total);
/* Asked whether to go on once free space falls below the request's
 * space_floor; may block until the user answers. */
typedef bool (*ArcLowSpaceFn)(void *ctx, uint64_t free_bytes);

/* Load the bundled lib7zarc.dylib. Call once at startup. Result: null. */
char *arc_load_sevenzip(const char *path);

/* password may be NULL. On failure *out_handle is NULL. Result: ArchiveInfo. */
char *arc_open(const char *path, const char *password, ArcHandle **out_handle);

/* Opens the files still whole in a damaged ZIP, tar, RAR or 7z, which is not changed:
 * they are read as an archive of their own. On failure *out_handle is NULL.
 * Result: SalvageResult. */
char *arc_salvage(const char *path, ArcProgressFn cb, void *ctx, ArcHandle **out_handle);

/* Re-read names with another encoding id. Result: ArchiveInfo. */
char *arc_set_encoding(ArcHandle *h, const char *encoding_id);

/* request_json: ExtractRequest. Result: ExtractResult. */
char *arc_extract(ArcHandle *h, const char *request_json, ArcProgressFn cb, ArcLowSpaceFn low_space, void *ctx);

/* Reads everything the archive holds and writes nothing. password may be
 * NULL. Result: TestResult. */
char *arc_test(ArcHandle *h, const char *password, ArcProgressFn cb, void *ctx);

/* passwords_json: an array of strings, tried in order on an archive opened
 * without one. Result: the index of the first that fits, or null. */
char *arc_fitting(ArcHandle *h, const char *passwords_json);

/* request_json: ScanRequest. Result: ScanResult. */
char *arc_scan(const char *request_json, ArcProgressFn cb, void *ctx);

/* request_json: ScanRequest. Result: an array of Listed. */
char *arc_list(const char *request_json, ArcProgressFn cb, void *ctx);

/* request_json: CompressRequest. Result: CompressResult. */
char *arc_compress(const char *request_json, ArcProgressFn cb, void *ctx);

/* request_json: UpdateRequest. Writes the edited archive to a hidden file
 * beside the original, which is not touched. Result: UpdateResult. */
char *arc_update(ArcHandle *h, const char *request_json, ArcProgressFn cb, void *ctx);

void arc_close(ArcHandle *h);
void arc_string_free(char *s);

#endif
