/* Fault wrappers: the file system (faults.h). Generated from the prototypes in
 * the headers below; one per function, each linked with --wrap=<name>.
 * A len or skip fault reports into the call's output length, or its
 * output key ID, or its return value when that is the length. */
#include <zephyr/fs/fs.h>

#include "faults.h"

int __real_fs_open(struct fs_file_t *zfp, const char *file_name, fs_mode_t flags);
int __wrap_fs_open(struct fs_file_t *zfp, const char *file_name, fs_mode_t flags);

int __wrap_fs_open(struct fs_file_t *zfp, const char *file_name, fs_mode_t flags)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("fs_open", &status, &len);

    if (kind == MN_FAULT_STATUS || kind == MN_FAULT_SKIP) {
        return (int)status;
    }
    return __real_fs_open(zfp, file_name, flags);
}

int __real_fs_close(struct fs_file_t *zfp);
int __wrap_fs_close(struct fs_file_t *zfp);

int __wrap_fs_close(struct fs_file_t *zfp)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("fs_close", &status, &len);

    /* Closed either way, as Zephyr's LittleFS does even when it reports an
     * error: a failed close mustn't leak one of its few handles. */
    const int got = __real_fs_close(zfp);

    return kind == MN_FAULT_STATUS || kind == MN_FAULT_SKIP ? status : got;
}

ssize_t __real_fs_read(struct fs_file_t *zfp, void *ptr, size_t size);
ssize_t __wrap_fs_read(struct fs_file_t *zfp, void *ptr, size_t size);

ssize_t __wrap_fs_read(struct fs_file_t *zfp, void *ptr, size_t size)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("fs_read", &status, &len);

    if (kind == MN_FAULT_STATUS) {
        return (ssize_t)status;
    }
    if (kind == MN_FAULT_SKIP) {
        return (ssize_t)len;
    }
    const ssize_t got = __real_fs_read(zfp, ptr, size);

    return kind == MN_FAULT_LEN ? (ssize_t)len : got;
}

ssize_t __real_fs_write(struct fs_file_t *zfp, const void *ptr, size_t size);
ssize_t __wrap_fs_write(struct fs_file_t *zfp, const void *ptr, size_t size);

ssize_t __wrap_fs_write(struct fs_file_t *zfp, const void *ptr, size_t size)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("fs_write", &status, &len);

    if (kind == MN_FAULT_STATUS) {
        return (ssize_t)status;
    }
    if (kind == MN_FAULT_SKIP) {
        return (ssize_t)len;
    }
    const ssize_t got = __real_fs_write(zfp, ptr, size);

    return kind == MN_FAULT_LEN ? (ssize_t)len : got;
}

int __real_fs_seek(struct fs_file_t *zfp, off_t offset, int whence);
int __wrap_fs_seek(struct fs_file_t *zfp, off_t offset, int whence);

int __wrap_fs_seek(struct fs_file_t *zfp, off_t offset, int whence)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("fs_seek", &status, &len);

    if (kind == MN_FAULT_STATUS || kind == MN_FAULT_SKIP) {
        return (int)status;
    }
    return __real_fs_seek(zfp, offset, whence);
}

int __real_fs_truncate(struct fs_file_t *zfp, off_t length);
int __wrap_fs_truncate(struct fs_file_t *zfp, off_t length);

int __wrap_fs_truncate(struct fs_file_t *zfp, off_t length)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("fs_truncate", &status, &len);

    if (kind == MN_FAULT_STATUS || kind == MN_FAULT_SKIP) {
        return (int)status;
    }
    return __real_fs_truncate(zfp, length);
}

int __real_fs_sync(struct fs_file_t *zfp);
int __wrap_fs_sync(struct fs_file_t *zfp);

int __wrap_fs_sync(struct fs_file_t *zfp)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("fs_sync", &status, &len);

    if (kind == MN_FAULT_STATUS || kind == MN_FAULT_SKIP) {
        return (int)status;
    }
    return __real_fs_sync(zfp);
}

int __real_fs_unlink(const char *path);
int __wrap_fs_unlink(const char *path);

int __wrap_fs_unlink(const char *path)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("fs_unlink", &status, &len);

    if (kind == MN_FAULT_STATUS || kind == MN_FAULT_SKIP) {
        return (int)status;
    }
    return __real_fs_unlink(path);
}

int __real_fs_rename(const char *from, const char *to);
int __wrap_fs_rename(const char *from, const char *to);

int __wrap_fs_rename(const char *from, const char *to)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("fs_rename", &status, &len);

    if (kind == MN_FAULT_STATUS || kind == MN_FAULT_SKIP) {
        return (int)status;
    }
    return __real_fs_rename(from, to);
}

int __real_fs_stat(const char *path, struct fs_dirent *entry);
int __wrap_fs_stat(const char *path, struct fs_dirent *entry);

int __wrap_fs_stat(const char *path, struct fs_dirent *entry)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("fs_stat", &status, &len);

    if (kind == MN_FAULT_STATUS || kind == MN_FAULT_SKIP) {
        return (int)status;
    }
    return __real_fs_stat(path, entry);
}

int __real_fs_opendir(struct fs_dir_t *zdp, const char *path);
int __wrap_fs_opendir(struct fs_dir_t *zdp, const char *path);

int __wrap_fs_opendir(struct fs_dir_t *zdp, const char *path)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("fs_opendir", &status, &len);

    if (kind == MN_FAULT_STATUS || kind == MN_FAULT_SKIP) {
        return (int)status;
    }
    return __real_fs_opendir(zdp, path);
}

int __real_fs_readdir(struct fs_dir_t *zdp, struct fs_dirent *entry);
int __wrap_fs_readdir(struct fs_dir_t *zdp, struct fs_dirent *entry);

int __wrap_fs_readdir(struct fs_dir_t *zdp, struct fs_dirent *entry)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("fs_readdir", &status, &len);

    if (kind == MN_FAULT_STATUS || kind == MN_FAULT_SKIP) {
        return (int)status;
    }
    return __real_fs_readdir(zdp, entry);
}

int __real_fs_closedir(struct fs_dir_t *zdp);
int __wrap_fs_closedir(struct fs_dir_t *zdp);

int __wrap_fs_closedir(struct fs_dir_t *zdp)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("fs_closedir", &status, &len);

    /* Closed either way, as Zephyr's LittleFS does even when it reports an
     * error: a failed close mustn't leak one of its few handles. */
    const int got = __real_fs_closedir(zdp);

    return kind == MN_FAULT_STATUS || kind == MN_FAULT_SKIP ? status : got;
}

int __real_fs_mkdir(const char *path);
int __wrap_fs_mkdir(const char *path);

int __wrap_fs_mkdir(const char *path)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("fs_mkdir", &status, &len);

    if (kind == MN_FAULT_STATUS || kind == MN_FAULT_SKIP) {
        return (int)status;
    }
    return __real_fs_mkdir(path);
}
