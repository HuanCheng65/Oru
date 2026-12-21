/* arc7: a flat C interface to 7-Zip's archive handlers, built into the
 * same library as 7-Zip (see makefile.gcc). Licensed under the GNU LGPL
 * v2.1 or later, like the 7-Zip code it is linked with.
 *
 * The shim reports what 7-Zip did; it does not decide what that means.
 * Callers classify failures from arc7_status, because 7-Zip signals most
 * of them outside the HRESULT: per-item results, the archive's error
 * flags, whether a password was asked for, and missing volumes.
 *
 * One archive must not be used from two threads at once. During
 * arc7_extract the progress callback may run on 7-Zip's worker threads.
 */
#ifndef ARC7_H
#define ARC7_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct arc7_archive arc7_archive;

typedef struct {
  /* HRESULT of the call that ended the operation (0 = S_OK, 1 = S_FALSE). */
  int32_t hresult;
  /* 7-Zip asked for a password (and got one if the caller supplied it). */
  int32_t password_asked;
  /* kpidErrorFlags of the archive (kpv_ErrorFlags_*), read even when Open
   * failed, and again after Extract. */
  uint32_t error_flags;
  /* First volume 7-Zip looked for and did not find, or empty. */
  char missing_volume[512];
  /* Name of the handler that opened the archive (or last tried). */
  char format[32];
  /* Inner handler when a .001 split was opened through "Split", or the
   * file system inside a disk image ("Dmg"); empty otherwise. */
  char inner_format[32];
  /* Files the opened archive spans: 1, or its parts (a split, a multi-part
   * RAR) counted as 7-Zip opened them. */
  uint32_t volumes;
  /* Set only for failures inside the shim itself (exception, bad input). */
  char message[256];
} arc7_status;

typedef struct {
  const char *path;     /* UTF-8; empty when the format stores no name */
  const char *symlink;  /* UTF-8 link target from kpidSymLink, or NULL */
  const char *hardlink; /* UTF-8 path of the hard-link target, or NULL */
  uint64_t size;
  uint64_t pack_size;
  int64_t mtime;        /* seconds since the Unix epoch */
  uint32_t posix_mode;  /* st_mode bits, including the file type */
  uint32_t mtime_nsec;  /* nanoseconds past `mtime` (100 ns resolution) */
  uint8_t size_defined;
  uint8_t pack_size_defined;
  uint8_t mtime_defined;
  uint8_t posix_mode_defined;
  uint8_t is_dir;
  uint8_t encrypted;
  uint8_t alt_stream;   /* an extended attribute or fork of another item, as "name:attr" */
} arc7_item;

#define ARC7_NO_DATA 2

/* Return 0 to continue, anything else to stop the operation (E_ABORT). */
typedef struct {
  void *ctx;
  /* Bytes decoded so far of the total 7-Zip will decode for this request.
   * May be called concurrently from several threads. */
  int32_t (*progress)(void *ctx, uint64_t done, uint64_t total);
  /* An item is about to be written. Return 0 to receive its data through
   * write(), ARC7_NO_DATA when the caller creates the item without its
   * data (a hard link to an entry written earlier: 7-Zip then may not
   * call end() for it), anything else to stop. */
  int32_t (*begin)(void *ctx, uint32_t index);
  int32_t (*write)(void *ctx, const uint8_t *data, size_t len);
  /* 7-Zip's NOperationResult for the item, and the mode 7-Zip handled it
   * in (NAskMode: 0 extract, 1 test, 2 skip). Items of a solid block that
   * were not requested but had to be decoded on the way come as skip. */
  int32_t (*end)(void *ctx, uint32_t index, int32_t op_result, int32_t ask_mode);
} arc7_extract_callbacks;

/* Opens `path`, detecting the format from its signature, then its
 * extension. A ".001" file is opened as a byte split and its content as
 * the archive. `password` may be NULL. Returns 0 on success; otherwise
 * *out is NULL and `st` says what happened. */
int32_t arc7_open(const char *path, const char *password, arc7_archive **out, arc7_status *st);

uint32_t arc7_count(const arc7_archive *a);

/* The archive's comment (kpidComment) in UTF-8, valid until arc7_close;
 * NULL when it has none. */
const char *arc7_comment(const arc7_archive *a);

/* Fills `out`; its strings stay valid until arc7_close. */
int32_t arc7_item_info(const arc7_archive *a, uint32_t index, arc7_item *out);

/* Extracts the given items (any order; NULL/0 = all). `password` may be
 * NULL. Returns 0 when 7-Zip's Extract returned S_OK, which does not mean
 * every item succeeded: see the end() callback and st->error_flags. */
int32_t arc7_extract(arc7_archive *a, const uint32_t *indices, uint32_t count, const char *password,
                     const arc7_extract_callbacks *cb, arc7_status *st);

void arc7_close(arc7_archive *a);

/* ---- Writing ---- */

typedef struct {
  const char *path;        /* name in the archive: UTF-8, '/' separators */
  const char *source;      /* file whose data is read; NULL for folders and links */
  const char *link_target; /* a symlink's target, stored as its data; NULL otherwise */
  uint64_t size;           /* bytes of data (the target's length for a link) */
  int64_t mtime;           /* seconds since the Unix epoch */
  uint32_t mtime_nsec;
  uint32_t posix_mode;     /* st_mode: type bits and permissions */
  uint8_t is_dir;
} arc7_new_item;

/* The archive's bytes go to the caller, which owns the file or volumes.
 * Each returns 0 on success, anything else to stop (E_FAIL). */
typedef struct {
  void *ctx;
  int32_t (*progress)(void *ctx, uint64_t done, uint64_t total);
  int32_t (*write)(void *ctx, const uint8_t *data, size_t len);
  /* origin: 0 set, 1 current, 2 end. */
  int32_t (*seek)(void *ctx, int64_t offset, int32_t origin, uint64_t *new_position);
  int32_t (*set_size)(void *ctx, uint64_t size);
} arc7_create_callbacks;

typedef struct {
  int32_t level;          /* 7-Zip's 1..9 */
  int32_t encrypt_names;  /* 7z header encryption; needs a password */
} arc7_create_options;

/* Writes a 7z archive of `items`, in order. `password` may be NULL.
 * Returns 0 when 7-Zip's UpdateItems returned S_OK and every item was
 * stored; otherwise `st` says what happened (a file that could not be read
 * is named in st->message). */
int32_t arc7_create_7z(const arc7_new_item *items, uint32_t count, const char *password,
                       const arc7_create_options *opt, const arc7_create_callbacks *cb, arc7_status *st);

/* One item of an updated archive. */
typedef struct {
  /* Index of an item of the open archive, stored as it is (its data is not
   * recompressed), or -1 for a new item. */
  int64_t keep_index;
  /* A new item as for arc7_create_7z. For a kept item only `path` is
   * read: its new name, or NULL to keep its own; the rest of its
   * properties come from the archive. */
  arc7_new_item item;
} arc7_update_item;

/* Writes `a` (a 7z archive, not a split) with `items`, in order, to the
 * callbacks' output; items of `a` not listed are left out. `a` stays open
 * and unchanged. `password` encrypts new items and decrypts encrypted
 * solid blocks that must be repacked; `opt` applies to new items. Returns
 * as arc7_create_7z does. */
int32_t arc7_update_7z(arc7_archive *a, const arc7_update_item *items, uint32_t count, const char *password,
                       const arc7_create_options *opt, const arc7_create_callbacks *cb, arc7_status *st);

#ifdef __cplusplus
}
#endif

#endif
