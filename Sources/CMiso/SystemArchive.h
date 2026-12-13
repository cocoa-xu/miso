#ifndef MISO_SYSTEM_ARCHIVE_H
#define MISO_SYSTEM_ARCHIVE_H

#include <stdint.h>
#include <sys/types.h>

// macOS exposes this system-library ABI without SDK headers.
struct archive;
struct archive_entry;
enum { ARCHIVE_OK = 0, ARCHIVE_EOF = 1 };
int archive_version_number(void);
const char *archive_error_string(struct archive *);
struct archive *archive_read_new(void);
int archive_read_free(struct archive *);
int archive_read_close(struct archive *);
int archive_read_support_filter_gzip(struct archive *);
int archive_read_support_filter_none(struct archive *);
int archive_read_support_format_tar(struct archive *);
int archive_read_open_fd(struct archive *, int, size_t);
int archive_read_next_header(struct archive *, struct archive_entry **);
ssize_t archive_read_data(struct archive *, void *, size_t);
int archive_read_data_skip(struct archive *);
const char *archive_entry_pathname(struct archive_entry *);
const char *archive_entry_hardlink(struct archive_entry *);
const char *archive_entry_symlink(struct archive_entry *);
mode_t archive_entry_filetype(struct archive_entry *);
mode_t archive_entry_perm(struct archive_entry *);
int64_t archive_entry_size(struct archive_entry *);
int64_t archive_entry_uid(struct archive_entry *);
int64_t archive_entry_gid(struct archive_entry *);
time_t archive_entry_mtime(struct archive_entry *);
long archive_entry_mtime_nsec(struct archive_entry *);
int archive_entry_xattr_count(struct archive_entry *);
int archive_entry_acl_types(struct archive_entry *);
void archive_entry_fflags(struct archive_entry *, unsigned long *, unsigned long *);
const void *archive_entry_mac_metadata(struct archive_entry *, size_t *);

#endif
