#include "recstore.h"

#include <errno.h>
#include <string.h>

#include <zephyr/sys/byteorder.h>
#include <zephyr/sys/util.h>

#include <mbedtls/platform_util.h>

#include "aead.h"

/* "<dir>/<16 hex digits><ext>" without printf: %llx isn't in every libc
 * configuration Zephyr builds with. */
static int rec_path(char *out, const char *dir, uint64_t rec_id, const char *ext)
{
    static const char hex[] = "0123456789abcdef";
    const size_t dir_len = strlen(dir);
    const size_t ext_len = strlen(ext);

    if (dir_len + 1 + 16 + ext_len + 1 > MN_RECSTORE_PATH_MAX) {
        return -ENAMETOOLONG;
    }
    memcpy(out, dir, dir_len);
    out[dir_len] = '/';
    for (int i = 0; i < 16; i++) {
        out[dir_len + 1 + i] = hex[(rec_id >> (60 - 4 * i)) & 0xF];
    }
    memcpy(&out[dir_len + 17], ext, ext_len + 1);
    return 0;
}

int mn_recstore_init(const char *dir)
{
    struct fs_dirent entry;
    int ret = fs_stat(dir, &entry);

    if (ret == -ENOENT) {
        return fs_mkdir(dir);
    }
    if (ret == 0 && entry.type != FS_DIR_ENTRY_DIR) {
        return -ENOTDIR;
    }
    return ret;
}

int mn_rec_secrets_random(struct mn_rec_secrets *s)
{
    return psa_generate_random((uint8_t *)s, sizeof(*s)) == PSA_SUCCESS ? 0 : -EIO;
}

static void wipe(struct mn_rec *r)
{
    psa_destroy_key(r->cek);
    r->cek = PSA_KEY_ID_NULL;
    mbedtls_platform_zeroize(r->pt, sizeof(r->pt));
    mbedtls_platform_zeroize(r->record, sizeof(r->record));
    r->open = false;
}

/* Seals the plaintext chunk and appends it as one record, then syncs. */
static int write_chunk(struct mn_rec *r)
{
    const struct mn_mnr_chunk_hdr ch = {.seq = r->seq, .ct_len = (uint16_t)r->pt_len};
    int ret =
        mn_chunk_seal(r->cek, r->rec_id, r->seq, r->core_hash, r->pt, r->pt_len,
                      &r->record[MN_MNR_CHUNK_HDR_SIZE], sizeof(r->record) - MN_MNR_CHUNK_HDR_SIZE);

    if (ret < 0) {
        return ret;
    }
    mn_mnr_chunk_hdr_write(&ch, r->record);

    const size_t len = MN_MNR_CHUNK_HDR_SIZE + (size_t)ret;
    const ssize_t written = fs_write(&r->file, r->record, len);

    if (written < 0) {
        return (int)written;
    }
    if ((size_t)written != len) {
        return -ENOSPC;
    }
    ret = fs_sync(&r->file);
    if (ret < 0) {
        return ret;
    }
    r->seq++;
    return 0;
}

/* Writes the audio chunk being filled, if it holds anything. */
static int flush_audio(struct mn_rec *r)
{
    if (r->pt_len <= 1) {
        return 0;
    }
    const int ret = write_chunk(r);

    if (ret == 0) {
        r->pt[0] = MN_CHUNK_AUDIO;
        r->pt_len = 1;
    }
    return ret;
}

/* Makes room for n more plaintext bytes in the current audio chunk. */
static int reserve(struct mn_rec *r, size_t n)
{
    if (r->pt_len + n > sizeof(r->pt)) {
        return flush_audio(r);
    }
    return 0;
}

int mn_rec_open(struct mn_rec *r, const char *dir, const struct mn_rec_params *p,
                struct mn_rec_secrets *s)
{
    static struct mn_mnr_header h;
    static uint8_t header[MN_MNR_HEADER_SIZE];
    struct fs_dirent entry;
    int ret;

    memset(r, 0, sizeof(*r));
    fs_file_t_init(&r->file);

    if (p->n_recipients == 0 || p->n_recipients > MN_MNR_MAX_WRAPS || p->frame_ms == 0) {
        ret = -EINVAL;
        goto out;
    }
    ret = rec_path(r->path, dir, p->rec_id, ".part");
    if (ret < 0) {
        goto out;
    }
    /* A recording is never overwritten, finished or not. */
    char done[MN_RECSTORE_PATH_MAX];

    /* Shorter than the .part path just made, so it fits too. */
    ret = rec_path(done, dir, p->rec_id, ".mnr");
    if (ret < 0) { /* GCOVR_EXCL_BR_LINE */
        goto out;  /* GCOVR_EXCL_LINE */
    }
    if (fs_stat(r->path, &entry) == 0 || fs_stat(done, &entry) == 0) {
        ret = -EEXIST;
        goto out;
    }

    memset(&h, 0, sizeof(h));
    h.flags = p->flags;
    h.rec_id = p->rec_id;
    h.codec = MN_MNR_CODEC_OPUS;
    h.rate_hz = 16000;
    h.frame_ms = p->frame_ms;
    h.start_boot = p->start_boot;
    h.start_uptime_ms = p->start_uptime_ms;
    h.start_unix_ms = p->start_unix_ms;
    h.n_wraps = p->n_recipients;
    for (uint8_t i = 0; i < p->n_recipients; i++) {
        ret = mn_wrap_cek(s->eph_priv[i], p->recipients[i].pub, p->recipients[i].host_id, p->rec_id,
                          s->cek, &h.wraps[i]);
        if (ret < 0) {
            goto out;
        }
    }

    /* The buffer is the header's size and the fields were checked above. */
    ret = mn_mnr_header_write(&h, header, sizeof(header));
    if (ret < 0) { /* GCOVR_EXCL_BR_LINE */
        goto out;  /* GCOVR_EXCL_LINE */
    }
    ret = mn_header_core_hash(header, r->core_hash);
    if (ret < 0) {
        goto out;
    }
    ret = mn_cek_import(s->cek, &r->cek);
    if (ret < 0) {
        goto out;
    }

    ret = fs_open(&r->file, r->path, FS_O_CREATE | FS_O_RDWR);
    if (ret < 0) {
        goto out;
    }
    const ssize_t written = fs_write(&r->file, header, sizeof(header));

    if (written != (ssize_t)sizeof(header)) {
        ret = written < 0 ? (int)written : -ENOSPC;
        fs_close(&r->file);
        fs_unlink(r->path);
        goto out;
    }
    ret = fs_sync(&r->file);
    if (ret < 0) {
        fs_close(&r->file);
        fs_unlink(r->path);
        goto out;
    }

    r->rec_id = p->rec_id;
    r->frame_ms = p->frame_ms;
    r->pt[0] = MN_CHUNK_AUDIO;
    r->pt_len = 1;
    r->open = true;

out:
    /* The raw CEK and ephemeral keys are needed only for the wraps above. */
    mbedtls_platform_zeroize(s, sizeof(*s));
    if (ret < 0) {
        wipe(r);
    }
    return ret;
}

int mn_rec_append(struct mn_rec *r, const uint8_t *packet, size_t len)
{
    if (!r->open) {
        return -EBADF;
    }
    if (len == 0 || len >= MN_CHUNK_MARKER_SENTINEL) {
        return -EINVAL;
    }
    int ret = reserve(r, 2 + len);

    if (ret < 0) {
        return ret;
    }
    if (r->pt_len + 2 + len > sizeof(r->pt)) {
        /* Even an empty chunk can't hold it. */
        return -EMSGSIZE;
    }
    sys_put_le16((uint16_t)len, &r->pt[r->pt_len]);
    memcpy(&r->pt[r->pt_len + 2], packet, len);
    r->pt_len += 2 + len;
    r->duration_ms += r->frame_ms;
    return 0;
}

int mn_rec_marker(struct mn_rec *r, uint8_t type, uint32_t offset_ms)
{
    if (!r->open) {
        return -EBADF;
    }
    const int ret = reserve(r, MN_CHUNK_MARKER_SIZE);

    if (ret < 0) {
        return ret;
    }
    sys_put_le16(MN_CHUNK_MARKER_SENTINEL, &r->pt[r->pt_len]);
    r->pt[r->pt_len + 2] = type;
    sys_put_le32(offset_ms, &r->pt[r->pt_len + 3]);
    r->pt_len += MN_CHUNK_MARKER_SIZE;
    r->marker_count++;
    return 0;
}

int mn_rec_close(struct mn_rec *r)
{
    char done[MN_RECSTORE_PATH_MAX];

    if (!r->open) {
        return -EBADF;
    }
    int ret = flush_audio(r);

    if (ret == 0) {
        r->pt[0] = MN_CHUNK_TRAILER;
        sys_put_le32(r->duration_ms, &r->pt[1]);
        sys_put_le32(r->marker_count, &r->pt[5]);
        r->pt_len = MN_CHUNK_TRAILER_SIZE;
        ret = write_chunk(r);
    }
    const int close_ret = fs_close(&r->file);

    if (ret == 0) {
        ret = close_ret;
    }
    if (ret == 0) {
        /* The path ends in ".part": swap the extension. */
        const size_t base = strlen(r->path) - strlen(".part");

        memcpy(done, r->path, base);
        memcpy(&done[base], ".mnr", sizeof(".mnr"));
        ret = fs_rename(r->path, done);
    }
    wipe(r);
    return ret;
}

/* ---- recovery ---------------------------------------------------------- */

static bool ends_with(const char *s, const char *suffix)
{
    const size_t n = strlen(s);
    const size_t m = strlen(suffix);

    return n >= m && strcmp(&s[n - m], suffix) == 0;
}

/* The first .part file name in dir, or "" if none. */
static int find_part(const char *dir, char *name, size_t cap)
{
    struct fs_dir_t d;
    struct fs_dirent entry;
    int ret;

    fs_dir_t_init(&d);
    ret = fs_opendir(&d, dir);
    if (ret < 0) {
        return ret;
    }
    name[0] = '\0';
    for (;;) {
        ret = fs_readdir(&d, &entry);
        if (ret < 0 || entry.name[0] == '\0') {
            break;
        }
        if (entry.type == FS_DIR_ENTRY_FILE && ends_with(entry.name, ".part") &&
            strlen(entry.name) < cap) {
            strcpy(name, entry.name);
            break;
        }
    }
    fs_closedir(&d);
    return ret < 0 ? ret : 0;
}

/* The length of the valid prefix of an open .part file: its header plus every
 * complete, in-sequence chunk record. -EBADMSG if the header itself is
 * incomplete or invalid. */
static int valid_length(struct fs_file_t *f, size_t size, off_t *out)
{
    static uint8_t header[MN_MNR_HEADER_MAX];
    static struct mn_mnr_header h;
    uint8_t ch_bytes[MN_MNR_CHUNK_HDR_SIZE];
    struct mn_mnr_chunk_hdr ch;

    ssize_t n = fs_read(f, header, sizeof(header));

    if (n < 0) {
        return (int)n;
    }
    const int hdr_len = mn_mnr_header_parse(header, (size_t)n, &h);

    if (hdr_len < 0) {
        return -EBADMSG;
    }

    off_t off = hdr_len;

    for (uint32_t seq = 0;; seq++) {
        int ret = fs_seek(f, off, FS_SEEK_SET);

        if (ret < 0) {
            return ret;
        }
        n = fs_read(f, ch_bytes, sizeof(ch_bytes));
        if (n < 0) {
            return (int)n;
        }
        if (n != sizeof(ch_bytes) || mn_mnr_chunk_hdr_parse(ch_bytes, &ch) < 0 || ch.seq != seq) {
            break;
        }
        const off_t end = off + MN_MNR_CHUNK_HDR_SIZE + ch.ct_len + MN_MNR_TAG_SIZE;

        if ((size_t)end > size) {
            break;
        }
        off = end;
    }
    *out = off;
    return 0;
}

static int recover_one(const char *dir, const char *name)
{
    char path[MN_RECSTORE_PATH_MAX];
    char done[MN_RECSTORE_PATH_MAX];
    struct fs_dirent entry;
    struct fs_file_t f;
    off_t keep = 0;

    const size_t dir_len = strlen(dir);
    const size_t name_len = strlen(name);

    if (dir_len + 1 + name_len + 1 > sizeof(path)) {
        return -ENAMETOOLONG;
    }
    memcpy(path, dir, dir_len);
    path[dir_len] = '/';
    memcpy(&path[dir_len + 1], name, name_len + 1);

    int ret = fs_stat(path, &entry);

    if (ret < 0) {
        return ret;
    }
    fs_file_t_init(&f);
    ret = fs_open(&f, path, FS_O_RDWR);
    if (ret < 0) {
        return ret;
    }
    ret = valid_length(&f, entry.size, &keep);
    if (ret == -EBADMSG) {
        /* No complete header means no key wraps: nothing here can ever be
         * decrypted. The one case where the puck deletes a recording
         * without an Ack. */
        fs_close(&f);
        return fs_unlink(path);
    }
    if (ret == 0 && (size_t)keep < entry.size) {
        ret = fs_truncate(&f, keep);
    }
    const int close_ret = fs_close(&f);

    if (ret < 0) {
        return ret;
    }
    if (close_ret < 0) {
        return close_ret;
    }
    const size_t base = strlen(path) - strlen(".part");

    memcpy(done, path, base);
    memcpy(&done[base], ".mnr", sizeof(".mnr"));
    ret = fs_rename(path, done);
    return ret < 0 ? ret : 1;
}

int mn_recstore_recover(const char *dir)
{
    char name[MN_RECSTORE_PATH_MAX];
    int recovered = 0;

    /* Rescan after each file instead of renaming while a directory is open. */
    for (;;) {
        int ret = find_part(dir, name, sizeof(name));

        if (ret < 0) {
            return ret;
        }
        if (name[0] == '\0') {
            return recovered;
        }
        ret = recover_one(dir, name);
        if (ret < 0) {
            return ret;
        }
        recovered += ret;
    }
}

/* ---- reading ------------------------------------------------------------- */

/* Parses "<16 hex digits><ext>"; returns false for any other name. */
static bool parse_name(const char *name, const char *ext, uint64_t *rec_id)
{
    if (strlen(name) != 16 + strlen(ext) || strcmp(&name[16], ext) != 0) {
        return false;
    }
    uint64_t id = 0;

    for (int i = 0; i < 16; i++) {
        const char c = name[i];
        unsigned int digit;

        /* Each range check compiles (-Os) to one comparison, leaving gcov a
         * second branch no character reaches; tests feed '!', 'A' and 'g'. */
        if (c >= '0' && c <= '9') { /* GCOVR_EXCL_BR_LINE */
            digit = (unsigned int)(c - '0');
        } else if (c >= 'a' && c <= 'f') { /* GCOVR_EXCL_BR_LINE */
            digit = (unsigned int)(c - 'a' + 10);
        } else {
            return false;
        }
        id = (id << 4) | digit;
    }
    *rec_id = id;
    return true;
}

/* The path of rec_id, finished (.mnr) or not (.part). */
static int existing_path(const char *dir, uint64_t rec_id, char *path, bool *complete)
{
    struct fs_dirent entry;
    int ret = rec_path(path, dir, rec_id, ".mnr");

    if (ret < 0) {
        return ret;
    }
    if (fs_stat(path, &entry) == 0) {
        *complete = true;
        return 0;
    }
    ret = rec_path(path, dir, rec_id, ".part");
    if (ret < 0) {
        return ret;
    }
    *complete = false;
    return fs_stat(path, &entry) == 0 ? 0 : -ENOENT;
}

/* Header fields and the number of complete chunk records. */
static int describe(const char *dir, uint64_t rec_id, struct mn_recstore_info *info)
{
    static uint8_t header[MN_MNR_HEADER_MAX];
    static struct mn_mnr_header h;
    char path[MN_RECSTORE_PATH_MAX];
    struct fs_dirent entry;
    struct mn_rec_reader r;
    uint32_t seq;
    bool complete;
    int ret = existing_path(dir, rec_id, path, &complete);

    if (ret < 0) {
        return ret;
    }
    ret = fs_stat(path, &entry);
    if (ret < 0) {
        return ret;
    }
    ret = mn_rec_reader_open(&r, dir, rec_id, header, sizeof(header));
    if (ret < 0) {
        return ret;
    }
    ret = mn_mnr_header_parse(header, (size_t)ret, &h);
    if (ret < 0) {
        mn_rec_reader_close(&r);
        return ret;
    }
    memset(info, 0, sizeof(*info));
    info->rec_id = rec_id;
    info->start_boot = h.start_boot;
    info->start_uptime_ms = h.start_uptime_ms;
    info->start_unix_ms = h.start_unix_ms;
    info->size_bytes = (uint32_t)entry.size;
    info->complete = complete;
    /* Count records without reading their payloads. */
    while ((ret = mn_rec_reader_next(&r, 0, &seq, NULL, 0)) > 0) {
        info->chunks++;
    }
    mn_rec_reader_close(&r);
    return ret;
}

int mn_recstore_list(const char *dir, uint64_t after_id, struct mn_recstore_info *out, size_t max,
                     bool *more)
{
    /* Collect the smallest ids > after_id, kept sorted (insertion sort; a
     * puck holds a few hundred recordings at most). */
    static uint64_t ids[16];
    struct fs_dir_t d;
    struct fs_dirent entry;
    size_t n = 0;
    int ret;

    if (max > ARRAY_SIZE(ids)) {
        return -EINVAL;
    }
    *more = false;
    fs_dir_t_init(&d);
    ret = fs_opendir(&d, dir);
    if (ret < 0) {
        return ret;
    }
    for (;;) {
        uint64_t id;

        ret = fs_readdir(&d, &entry);
        if (ret < 0 || entry.name[0] == '\0') {
            break;
        }
        if (entry.type != FS_DIR_ENTRY_FILE ||
            !(parse_name(entry.name, ".mnr", &id) || parse_name(entry.name, ".part", &id)) ||
            id <= after_id) {
            continue;
        }
        size_t at = n;

        /* GCOVR_EXCL_START: LittleFS lists names sorted, so ids come in
         * order and each goes at the end; this keeps a file system that
         * doesn't sort correct too. */
        while (at > 0 && ids[at - 1] > id) {
            at--;
        }
        /* GCOVR_EXCL_STOP */
        if (at == max) {
            *more = true;
            continue;
        }
        /* GCOVR_EXCL_START: as above, only out of order. */
        if (n == max) {
            *more = true; /* the largest one drops off the end */
            n--;
        }
        /* GCOVR_EXCL_STOP */
        memmove(&ids[at + 1], &ids[at], (n - at) * sizeof(ids[0]));
        ids[at] = id;
        n++;
    }
    fs_closedir(&d);
    if (ret < 0) {
        return ret;
    }
    for (size_t i = 0; i < n; i++) {
        ret = describe(dir, ids[i], &out[i]);
        if (ret < 0) {
            return ret;
        }
    }
    return (int)n;
}

int mn_rec_reader_open(struct mn_rec_reader *r, const char *dir, uint64_t rec_id, uint8_t *header,
                       size_t cap)
{
    char path[MN_RECSTORE_PATH_MAX];
    bool complete;
    int ret = existing_path(dir, rec_id, path, &complete);

    memset(r, 0, sizeof(*r));
    fs_file_t_init(&r->file);
    if (ret < 0) {
        return ret;
    }
    ret = fs_open(&r->file, path, FS_O_READ);
    if (ret < 0) {
        return ret;
    }
    r->open = true;

    /* Read the fixed part, then the rest of whatever hdr_len says. */
    ssize_t n = fs_read(&r->file, header, MIN(cap, (size_t)MN_MNR_HEADER_SIZE));

    if (n < MN_MNR_CORE_SIZE) {
        mn_rec_reader_close(r);
        return n < 0 ? (int)n : -EBADMSG;
    }
    const uint16_t hdr_len = sys_get_le16(&header[5]);

    if (hdr_len < MN_MNR_HEADER_SIZE || hdr_len > cap) {
        mn_rec_reader_close(r);
        return -EBADMSG;
    }
    if (hdr_len > n) {
        const ssize_t rest = fs_read(&r->file, &header[n], hdr_len - (size_t)n);

        if (rest != hdr_len - n) {
            mn_rec_reader_close(r);
            return rest < 0 ? (int)rest : -EBADMSG;
        }
    }
    r->off = hdr_len;
    return hdr_len;
}

int mn_rec_reader_next(struct mn_rec_reader *r, uint32_t from_seq, uint32_t *seq, uint8_t *payload,
                       size_t cap)
{
    uint8_t ch_bytes[MN_MNR_CHUNK_HDR_SIZE];
    struct mn_mnr_chunk_hdr ch;

    for (;;) {
        int ret = fs_seek(&r->file, r->off, FS_SEEK_SET);

        if (ret < 0) {
            return ret;
        }
        const ssize_t n = fs_read(&r->file, ch_bytes, sizeof(ch_bytes));

        if (n < 0) {
            return (int)n;
        }
        /* A short or malformed record header is the end: a finished file
         * ends exactly on a record, and a .part may be mid-write. */
        if (n != sizeof(ch_bytes) || mn_mnr_chunk_hdr_parse(ch_bytes, &ch) < 0 ||
            ch.seq != r->next_seq) {
            return 0;
        }
        const size_t len = ch.ct_len + MN_MNR_TAG_SIZE;

        if (ch.seq < from_seq || payload == NULL) {
            /* Skip it, but only count it if it's all there. */
            const off_t end = r->off + MN_MNR_CHUNK_HDR_SIZE + (off_t)len;

            ret = fs_seek(&r->file, end - 1, FS_SEEK_SET);
            if (ret < 0 || fs_read(&r->file, ch_bytes, 1) != 1) {
                return 0;
            }
            r->off = end;
            r->next_seq++;
            if (payload == NULL) {
                *seq = ch.seq;
                return (int)len;
            }
            continue;
        }
        if (len > cap) {
            return -ENOSPC;
        }
        if (fs_read(&r->file, payload, len) != (ssize_t)len) {
            return 0;
        }
        r->off += MN_MNR_CHUNK_HDR_SIZE + (off_t)len;
        r->next_seq++;
        *seq = ch.seq;
        return (int)len;
    }
}

void mn_rec_reader_close(struct mn_rec_reader *r)
{
    if (r->open) {
        fs_close(&r->file);
        r->open = false;
    }
}

int mn_recstore_ack(const char *dir, uint64_t rec_id, const uint8_t sha256[32])
{
    static uint8_t buf[512];
    char path[MN_RECSTORE_PATH_MAX];
    struct fs_file_t f;
    psa_hash_operation_t op = PSA_HASH_OPERATION_INIT;
    uint8_t digest[32];
    size_t len = 0;
    bool complete;
    int ret = existing_path(dir, rec_id, path, &complete);

    if (ret < 0) {
        return ret;
    }
    if (!complete) {
        return -EBUSY;
    }
    fs_file_t_init(&f);
    ret = fs_open(&f, path, FS_O_READ);
    if (ret < 0) {
        return ret;
    }
    if (psa_hash_setup(&op, PSA_ALG_SHA_256) != PSA_SUCCESS) {
        fs_close(&f);
        return -EIO;
    }
    for (;;) {
        const ssize_t n = fs_read(&f, buf, sizeof(buf));

        if (n <= 0) {
            ret = (int)n;
            break;
        }
        psa_hash_update(&op, buf, (size_t)n);
    }
    fs_close(&f);
    if (ret < 0 || psa_hash_finish(&op, digest, sizeof(digest), &len) != PSA_SUCCESS) {
        psa_hash_abort(&op);
        return ret < 0 ? ret : -EIO;
    }
    if (memcmp(digest, sha256, sizeof(digest)) != 0) {
        return -EBADMSG;
    }
    /* The one place a recording is deleted: the host proved it has every
     * byte (stage 1 section 4.9). */
    return fs_unlink(path);
}

/* ---- first pairing ----------------------------------------------------- */

int mn_recstore_rewrap(const char *dir, uint64_t rec_id, psa_key_id_t fallback_key,
                       const uint8_t fallback_id[8], const struct mn_rec_recipient *to,
                       const uint8_t eph_priv[MN_X25519_KEY_SIZE])
{
    /* Room for the longest header a reader accepts. */
    static uint8_t buf[MN_MNR_HEADER_MAX];
    static struct mn_mnr_header h;
    char path[MN_RECSTORE_PATH_MAX];
    uint8_t cek[MN_CEK_SIZE];
    struct fs_file_t f;
    bool complete;
    int slot = -1;
    int ret = existing_path(dir, rec_id, path, &complete);

    if (ret < 0) {
        return ret;
    }
    if (!complete) {
        return -EBUSY;
    }
    fs_file_t_init(&f);
    ret = fs_open(&f, path, FS_O_RDWR);
    if (ret < 0) {
        return ret;
    }
    const ssize_t n = fs_read(&f, buf, sizeof(buf));

    ret = n < 0 ? (int)n : mn_mnr_header_parse(buf, (size_t)n, &h);
    for (int i = 0; ret >= 0 && i < h.n_wraps; i++) {
        if (memcmp(h.wraps[i].host_id, fallback_id, 8) == 0) {
            slot = i;
        }
    }
    if (ret >= 0 && slot < 0) {
        ret = -EALREADY;
    }
    if (ret >= 0) {
        ret = mn_unwrap_cek(fallback_key, h.rec_id, &h.wraps[slot], cek);
    }
    if (ret >= 0) {
        ret = mn_wrap_cek(eph_priv, to->pub, to->host_id, h.rec_id, cek, &h.wraps[slot]);
        mbedtls_platform_zeroize(cek, sizeof(cek));
    }
    if (ret >= 0) {
        /* Serialize the whole header, but write back only this slot: a later
         * writer's header may be longer than this one's. */
        ret = mn_mnr_header_write(&h, buf, sizeof(buf));
    }
    if (ret >= 0) {
        const off_t at = MN_MNR_CORE_SIZE + 1 + (off_t)slot * MN_MNR_WRAP_SIZE;

        ret = fs_seek(&f, at, FS_SEEK_SET);
        if (ret == 0) {
            const ssize_t w = fs_write(&f, &buf[at], MN_MNR_WRAP_SIZE);

            ret = w == MN_MNR_WRAP_SIZE ? fs_sync(&f) : (w < 0 ? (int)w : -EIO);
        }
    }
    fs_close(&f);
    return ret < 0 ? ret : 0;
}

int mn_recstore_rewrap_all(const char *dir, psa_key_id_t fallback_key, const uint8_t fallback_id[8],
                           const struct mn_rec_recipient *to)
{
    static struct mn_recstore_info page[8];
    uint8_t eph[MN_X25519_KEY_SIZE];
    uint64_t after = 0;
    int moved = 0;
    bool more = true;

    while (more) {
        const int n = mn_recstore_list(dir, after, page, ARRAY_SIZE(page), &more);

        if (n < 0) {
            return n;
        }
        for (int i = 0; i < n; i++) {
            after = page[i].rec_id;
            if (!page[i].complete) {
                continue;
            }
            if (psa_generate_random(eph, sizeof(eph)) != PSA_SUCCESS) {
                return -EIO;
            }
            const int ret =
                mn_recstore_rewrap(dir, page[i].rec_id, fallback_key, fallback_id, to, eph);

            mbedtls_platform_zeroize(eph, sizeof(eph));
            if (ret == 0) {
                moved++;
            } else if (ret != -EALREADY) {
                return ret;
            }
        }
    }
    return moved;
}
