/*
 * libarchive probe.
 *
 *   la_probe names   <archive> [read-options]   print each pathname as hex + text
 *   la_probe null    <archive> [read-options]   decode every entry into a null sink
 *   la_probe one     <archive> <entry-index>    decode only entry N (counts scan cost)
 *
 * <archive> may be a comma-separated list of volumes in order.
 *
 * read-options is passed verbatim to archive_read_set_options, e.g.
 * "hdrcharset=GBK" or "passphrase handled via LA_PASS env".
 * Any libarchive error other than ARCHIVE_WARN aborts with exit 2.
 */
#include <archive.h>
#include <archive_entry.h>
#include <locale.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static void die(struct archive *a, const char *what) {
    fprintf(stderr, "FAIL %s: %s\n", what, archive_error_string(a));
    exit(2);
}

static double now(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec / 1e9;
}

static void check(struct archive *a, int r, const char *what) {
    if (r == ARCHIVE_WARN) {
        fprintf(stderr, "WARN %s: %s\n", what, archive_error_string(a));
        return;
    }
    if (r != ARCHIVE_OK) die(a, what);
}

int main(int argc, char **argv) {
    if (argc < 3) {
        fprintf(stderr, "usage: la_probe names|null|one <archive> [opts|index]\n");
        return 64;
    }
    /* libarchive converts names to the current locale; without this it is "C". */
    setlocale(LC_ALL, "");
    const char *mode = argv[1], *path = argv[2];
    long target = -1;
    const char *opts = NULL;
    if (strcmp(mode, "one") == 0) {
        if (argc < 4) { fprintf(stderr, "one needs an index\n"); return 64; }
        target = strtol(argv[3], NULL, 10);
    } else if (argc > 3) {
        opts = argv[3];
    }

    struct archive *a = archive_read_new();
    archive_read_support_filter_all(a);
    archive_read_support_format_all(a);
    if (opts) check(a, archive_read_set_options(a, opts), "set_options");
    const char *pass = getenv("LA_PASS");
    if (pass) check(a, archive_read_add_passphrase(a, pass), "add_passphrase");
    /* A comma-separated path list is a multi-volume set (RAR parts, split
     * files): libarchive only joins volumes handed to it together. */
    char *list = strdup(path);
    const char *vols[256];
    int nv = 0;
    for (char *tok = strtok(list, ","); tok && nv < 255; tok = strtok(NULL, ",")) vols[nv++] = tok;
    vols[nv] = NULL;
    check(a, archive_read_open_filenames(a, vols, 1 << 20), "open");

    struct archive_entry *e;
    long idx = 0;
    unsigned long long total = 0;
    double t0 = now();
    for (;;) {
        int r = archive_read_next_header(a, &e);
        if (r == ARCHIVE_EOF) break;
        check(a, r, "next_header");
        if (strcmp(mode, "names") == 0) {
            const char *p = archive_entry_pathname(e);
            const char *u = archive_entry_pathname_utf8(e);
            printf("%ld\thex=", idx);
            if (p == NULL) printf("(null)");
            else for (const unsigned char *c = (const unsigned char *)p; *c; c++) printf("%02x", *c);
            printf("\tutf8=%s\tenc=%d/%d\n", u ? u : "(null)",
                   archive_entry_is_data_encrypted(e), archive_entry_is_metadata_encrypted(e));
        } else if ((strcmp(mode, "null") == 0 || idx == target) &&
                   archive_entry_filetype(e) == AE_IFREG) {
            /* Only regular files carry data; the RAR5 reader rejects a data
             * read on a directory entry instead of returning EOF. */
            const void *buf;
            size_t sz;
            la_int64_t off;
            for (;;) {
                r = archive_read_data_block(a, &buf, &sz, &off);
                if (r == ARCHIVE_EOF) break;
                check(a, r, archive_entry_pathname(e));
                total += sz;
            }
            if (idx == target) break;
        }
        idx++;
    }
    double t1 = now();
    if (strcmp(mode, "names") != 0)
        printf("entries=%ld bytes=%llu seconds=%.3f format=%s\n", idx, total, t1 - t0,
               archive_format_name(a));
    check(a, archive_read_free(a), "free");
    return 0;
}
