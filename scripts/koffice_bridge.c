/* Headless single-threaded C11 JSON-line bridge over libkoffice (koffice.h).
 * Isolates libkoffice's K runtime on one dedicated thread/process and encodes
 * RGBA8 frames to PNG via system zlib for Aster Desktop / ToWork hosts.
 */
#define _POSIX_C_SOURCE 200809L
#include "koffice.h"
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <zlib.h>

#define MAX_LINE_BYTES (2 * 1024 * 1024)
#define MAX_DOC_BYTES (20 * 1024 * 1024)
#define MIN_W 640
#define MAX_W 4096
#define MIN_H 400
#define MAX_H 4096

static const ko_bytes KO_EMPTY = {NULL, 0};

static ko_bytes ko_str(const char *s) {
    return (ko_bytes){(uint8_t *)s, (int64_t)(s ? strlen(s) : 0)};
}

static int64_t clamp_i64(int64_t v, int64_t lo, int64_t hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

/* ---------- Minimal safe JSON string emitter ---------- */
static void print_json_str(const char *s, size_t len) {
    putchar('"');
    for (size_t i = 0; i < len; ++i) {
        unsigned char c = (unsigned char)s[i];
        switch (c) {
            case '"': fputs("\\\"", stdout); break;
            case '\\': fputs("\\\\", stdout); break;
            case '\b': fputs("\\b", stdout); break;
            case '\f': fputs("\\f", stdout); break;
            case '\n': fputs("\\n", stdout); break;
            case '\r': fputs("\\r", stdout); break;
            case '\t': fputs("\\t", stdout); break;
            default:
                if (c < 0x20) printf("\\u%04x", c);
                else putchar(c);
                break;
        }
    }
    putchar('"');
}

static void emit_error(int64_t status, const char *fallback) {
    uint8_t buf[512];
    int64_t n = ko_v1_error_message(status, (ko_bytes){buf, (int64_t)sizeof(buf)});
    fputs("{\"ok\":false,\"status\":", stdout);
    printf("%lld", (long long)status);
    fputs(",\"error\":", stdout);
    if (n > 0 && n <= (int64_t)sizeof(buf)) {
        print_json_str((const char *)buf, (size_t)n);
    } else {
        const char *msg = fallback ? fallback : "koffice_error";
        print_json_str(msg, strlen(msg));
    }
    fputs("}\n", stdout);
    fflush(stdout);
}

/* ---------- Minimal top-level JSON object field extraction ---------- */
static const char *skip_ws(const char *p, const char *end) {
    while (p < end && (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n')) ++p;
    return p;
}

static const char *skip_json_value(const char *p, const char *end);

static const char *skip_json_string(const char *p, const char *end) {
    if (p >= end || *p != '"') return NULL;
    ++p;
    while (p < end) {
        if (*p == '\\') {
            p += 2;
            if (p > end) return NULL;
        } else if (*p == '"') {
            return p + 1;
        } else {
            ++p;
        }
    }
    return NULL;
}

static const char *skip_json_value(const char *p, const char *end) {
    p = skip_ws(p, end);
    if (p >= end) return NULL;
    if (*p == '"') return skip_json_string(p, end);
    if (*p == '{' || *p == '[') {
        char close_ch = (*p == '{') ? '}' : ']';
        int depth = 1;
        ++p;
        while (p < end && depth > 0) {
            if (*p == '"') {
                p = skip_json_string(p, end);
                if (!p) return NULL;
                continue;
            }
            if (*p == '{' || *p == '[') ++depth;
            else if (*p == '}' || *p == ']') --depth;
            if (depth == 0 && *p != close_ch) return NULL;
            ++p;
        }
        return depth == 0 ? p : NULL;
    }
    while (p < end && *p != ',' && *p != '}' && *p != ']' && !isspace((unsigned char)*p)) ++p;
    return p;
}

/* Finds a top-level key in a JSON object and returns raw slice [val_start, val_end). */
static int find_field(const char *json, size_t len, const char *key, const char **val_start, size_t *val_len) {
    const char *end = json + len;
    const char *p = skip_ws(json, end);
    if (p >= end || *p != '{') return 0;
    ++p;
    size_t klen = strlen(key);
    while (p < end) {
        p = skip_ws(p, end);
        if (p >= end || *p == '}') return 0;
        if (*p == ',') { ++p; continue; }
        if (*p != '"') return 0;
        const char *ks = p + 1;
        const char *ke = skip_json_string(p, end);
        if (!ke) return 0;
        size_t cur_klen = (size_t)((ke - 1) - ks);
        p = skip_ws(ke, end);
        if (p >= end || *p != ':') return 0;
        p = skip_ws(p + 1, end);
        const char *ve = skip_json_value(p, end);
        if (!ve) return 0;
        if (cur_klen == klen && memcmp(ks, key, klen) == 0) {
            *val_start = p;
            *val_len = (size_t)(ve - p);
            return 1;
        }
        p = ve;
    }
    return 0;
}

static int hex_val(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static int parse_u16_hex(const char *p, uint32_t *out) {
    uint32_t v = 0;
    for (int i = 0; i < 4; ++i) {
        int h = hex_val(p[i]);
        if (h < 0) return 0;
        v = (v << 4) | (uint32_t)h;
    }
    *out = v;
    return 1;
}

static void push_utf8(char *dst, size_t *pos, size_t cap, uint32_t cp) {
    if (cp <= 0x7F) {
        if (*pos + 1 < cap) dst[(*pos)++] = (char)cp;
    } else if (cp <= 0x7FF) {
        if (*pos + 2 < cap) {
            dst[(*pos)++] = (char)(0xC0 | (cp >> 6));
            dst[(*pos)++] = (char)(0x80 | (cp & 0x3F));
        }
    } else if (cp <= 0xFFFF) {
        if (*pos + 3 < cap) {
            dst[(*pos)++] = (char)(0xE0 | (cp >> 12));
            dst[(*pos)++] = (char)(0x80 | ((cp >> 6) & 0x3F));
            dst[(*pos)++] = (char)(0x80 | (cp & 0x3F));
        }
    } else if (cp <= 0x10FFFF) {
        if (*pos + 4 < cap) {
            dst[(*pos)++] = (char)(0xF0 | (cp >> 18));
            dst[(*pos)++] = (char)(0x80 | ((cp >> 12) & 0x3F));
            dst[(*pos)++] = (char)(0x80 | ((cp >> 6) & 0x3F));
            dst[(*pos)++] = (char)(0x80 | (cp & 0x3F));
        }
    }
}

static int get_str_field(const char *json, size_t len, const char *key, char *out, size_t cap) {
    const char *vs = NULL;
    size_t vl = 0;
    if (!find_field(json, len, key, &vs, &vl) || vl < 2 || vs[0] != '"' || vs[vl - 1] != '"') return 0;
    size_t pos = 0;
    const char *p = vs + 1;
    const char *end = vs + vl - 1;
    while (p < end && pos + 1 < cap) {
        if (*p == '\\' && p + 1 < end) {
            ++p;
            switch (*p) {
                case '"': out[pos++] = '"'; ++p; break;
                case '\\': out[pos++] = '\\'; ++p; break;
                case '/': out[pos++] = '/'; ++p; break;
                case 'b': out[pos++] = '\b'; ++p; break;
                case 'f': out[pos++] = '\f'; ++p; break;
                case 'n': out[pos++] = '\n'; ++p; break;
                case 'r': out[pos++] = '\r'; ++p; break;
                case 't': out[pos++] = '\t'; ++p; break;
                case 'u': {
                    uint32_t u1 = 0;
                    if (p + 5 <= end && parse_u16_hex(p + 1, &u1)) {
                        p += 5;
                        if (u1 >= 0xD800 && u1 <= 0xDBFF && p + 6 <= end && p[0] == '\\' && p[1] == 'u') {
                            uint32_t u2 = 0;
                            if (parse_u16_hex(p + 2, &u2) && u2 >= 0xDC00 && u2 <= 0xDFFF) {
                                uint32_t cp = 0x10000 + (((u1 - 0xD800) << 10) | (u2 - 0xDC00));
                                push_utf8(out, &pos, cap, cp);
                                p += 6;
                                break;
                            }
                        }
                        push_utf8(out, &pos, cap, u1);
                    } else {
                        ++p;
                    }
                    break;
                }
                default: out[pos++] = *p++; break;
            }
        } else {
            out[pos++] = *p++;
        }
    }
    out[pos] = '\0';
    return 1;
}

static int64_t get_i64_field(const char *json, size_t len, const char *key, int64_t fallback) {
    const char *vs = NULL;
    size_t vl = 0;
    if (!find_field(json, len, key, &vs, &vl) || vl == 0 || vl > 32) return fallback;
    char tmp[40];
    memcpy(tmp, vs, vl);
    tmp[vl] = '\0';
    char *ep = NULL;
    long long v = strtoll(tmp, &ep, 10);
    return (ep && ep != tmp) ? (int64_t)v : fallback;
}

static int64_t get_bool_field(const char *json, size_t len, const char *key, int64_t fallback) {
    const char *vs = NULL;
    size_t vl = 0;
    if (!find_field(json, len, key, &vs, &vl)) return fallback;
    if (vl == 4 && memcmp(vs, "true", 4) == 0) return 1;
    if (vl == 5 && memcmp(vs, "false", 5) == 0) return 0;
    if (vl == 1 && vs[0] == '1') return 1;
    if (vl == 1 && vs[0] == '0') return 0;
    return fallback;
}

/* ---------- File I/O & PNG encoding ---------- */
static uint8_t *read_file_bounded(const char *path, size_t *out_len) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) return NULL;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 0 || st.st_size > MAX_DOC_BYTES) {
        close(fd);
        return NULL;
    }
    size_t sz = (size_t)st.st_size;
    uint8_t *buf = malloc(sz > 0 ? sz : 1);
    if (!buf) {
        close(fd);
        return NULL;
    }
    size_t off = 0;
    while (off < sz) {
        ssize_t r = read(fd, buf + off, sz - off);
        if (r <= 0) {
            if (r < 0 && errno == EINTR) continue;
            free(buf);
            close(fd);
            return NULL;
        }
        off += (size_t)r;
    }
    close(fd);
    *out_len = sz;
    return buf;
}

static int write_file_atomic_0600(const char *path, const uint8_t *data, size_t len) {
    size_t plen = strlen(path);
    char *tmp = malloc(plen + 32);
    if (!tmp) return 0;
    snprintf(tmp, plen + 32, "%s.tmp.%ld", path, (long)getpid());
    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (fd < 0) {
        free(tmp);
        return 0;
    }
    size_t off = 0;
    while (off < len) {
        ssize_t w = write(fd, data + off, len - off);
        if (w <= 0) {
            if (w < 0 && errno == EINTR) continue;
            close(fd);
            unlink(tmp);
            free(tmp);
            return 0;
        }
        off += (size_t)w;
    }
    if (close(fd) != 0 || rename(tmp, path) != 0) {
        unlink(tmp);
        free(tmp);
        return 0;
    }
    free(tmp);
    return 1;
}

static void put_be32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v >> 24);
    p[1] = (uint8_t)(v >> 16);
    p[2] = (uint8_t)(v >> 8);
    p[3] = (uint8_t)v;
}

static uint8_t *append_png_chunk(uint8_t *dst, const char type[4], const uint8_t *payload, uint32_t len) {
    put_be32(dst, len);
    memcpy(dst + 4, type, 4);
    if (len > 0) memcpy(dst + 8, payload, len);
    uLong crc = crc32(0L, Z_NULL, 0);
    crc = crc32(crc, dst + 4, 4 + len);
    put_be32(dst + 8 + len, (uint32_t)crc);
    return dst + 12 + len;
}

static int write_rgba_png(const char *out_path, const uint8_t *rgba, int64_t width, int64_t height, size_t *png_size) {
    size_t stride = (size_t)width * 4;
    size_t raw_len = (size_t)height * (stride + 1);
    uint8_t *raw = malloc(raw_len);
    if (!raw) return 0;
    for (int64_t y = 0; y < height; ++y) {
        uint8_t *row = raw + (size_t)y * (stride + 1);
        row[0] = 0; /* PNG filter None */
        memcpy(row + 1, rgba + (size_t)y * stride, stride);
    }
    uLongf comp_cap = compressBound((uLong)raw_len);
    uint8_t *comp = malloc((size_t)comp_cap);
    if (!comp) {
        free(raw);
        return 0;
    }
    int zrc = compress2(comp, &comp_cap, raw, (uLong)raw_len, 1); /* fast level 1 */
    free(raw);
    if (zrc != Z_OK) {
        free(comp);
        return 0;
    }
    size_t total = 8 + (12 + 13) + (12 + (size_t)comp_cap) + 12;
    uint8_t *png = malloc(total);
    if (!png) {
        free(comp);
        return 0;
    }
    static const uint8_t sig[8] = {137, 80, 78, 71, 13, 10, 26, 10};
    memcpy(png, sig, 8);
    uint8_t ihdr[13];
    put_be32(ihdr, (uint32_t)width);
    put_be32(ihdr + 4, (uint32_t)height);
    ihdr[8] = 8;  /* bit depth */
    ihdr[9] = 6;  /* RGBA */
    ihdr[10] = 0; /* deflate */
    ihdr[11] = 0; /* filter */
    ihdr[12] = 0; /* no interlace */
    uint8_t *cursor = png + 8;
    cursor = append_png_chunk(cursor, "IHDR", ihdr, 13);
    cursor = append_png_chunk(cursor, "IDAT", comp, (uint32_t)comp_cap);
    cursor = append_png_chunk(cursor, "IEND", NULL, 0);
    free(comp);
    int ok = write_file_atomic_0600(out_path, png, (size_t)(cursor - png));
    if (ok && png_size) *png_size = (size_t)(cursor - png);
    free(png);
    return ok;
}

/* ---------- KOffice JSON buffer helpers ---------- */
static char *query_json_buf(int64_t (*fn)(int64_t, ko_bytes), int64_t handle, size_t *out_len) {
    int64_t n = fn(handle, KO_EMPTY);
    if (n <= 0 || n > MAX_LINE_BYTES) return NULL;
    char *buf = malloc((size_t)n + 1);
    if (!buf) return NULL;
    int64_t got = fn(handle, (ko_bytes){(uint8_t *)buf, n});
    if (got != n) {
        free(buf);
        return NULL;
    }
    buf[n] = '\0';
    if (out_len) *out_len = (size_t)n;
    return buf;
}

static void emit_session_state(int64_t session, int64_t editor) {
    size_t snap_len = 0, insp_len = 0, sel_len = 0;
    char *snap = query_json_buf(ko_v1_session_snapshot, session, &snap_len);
    char *insp = query_json_buf(ko_v1_session_inspect, session, &insp_len);
    char *sel = editor > 0 ? query_json_buf(ko_v1_editor_selection, editor, &sel_len) : NULL;
    int64_t rev = ko_v1_session_revision(session);
    int64_t dirty = snap ? get_bool_field(snap, snap_len, "dirty", 0) : 0;
    printf("{\"ok\":true,\"session\":%lld,\"editor\":%lld,\"revision\":%lld,\"dirty\":%s,\"snapshot\":%s,\"inspect\":%s,\"selection\":%s}\n",
           (long long)session, (long long)editor, (long long)rev,
           dirty ? "true" : "false",
           snap ? snap : "null",
           insp ? insp : "null",
           sel ? sel : "null");
    fflush(stdout);
    free(snap);
    free(insp);
    free(sel);
}

static void drain_events(int64_t rt) {
    uint8_t buf[2048];
    for (int i = 0; i < 64; ++i) {
        int64_t n = ko_v1_event_poll(rt, (ko_bytes){buf, (int64_t)sizeof(buf)});
        if (n <= 0) break;
    }
}

/* ---------- Main dispatch loop ---------- */
static void handle_line(int64_t rt, const char *line, size_t len) {
    char op[64] = {0};
    if (!get_str_field(line, len, "op", op, sizeof(op))) {
        emit_error(KO_INVALID_ARGUMENT, "missing_op");
        return;
    }
    drain_events(rt);

    if (strcmp(op, "ping") == 0) {
        size_t cap_len = 0;
        char *caps = query_json_buf(ko_v1_runtime_capabilities, rt, &cap_len);
        printf("{\"ok\":true,\"sdkVersion\":\"%s\",\"abiVersion\":%d,\"capabilities\":%s}\n",
               KO_SDK_VERSION, KO_ABI_VERSION, caps ? caps : "null");
        fflush(stdout);
        free(caps);
        return;
    }

    if (strcmp(op, "open") == 0) {
        char kind[32] = {0};
        char file_path[4096] = {0};
        if (!get_str_field(line, len, "kind", kind, sizeof(kind)) ||
            !get_str_field(line, len, "filePath", file_path, sizeof(file_path))) {
            emit_error(KO_INVALID_ARGUMENT, "missing_kind_or_filePath");
            return;
        }
        int64_t ro = get_bool_field(line, len, "readonly", 0);
        int64_t w = clamp_i64(get_i64_field(line, len, "width", 900), MIN_W, MAX_W);
        int64_t h = clamp_i64(get_i64_field(line, len, "height", 640), MIN_H, MAX_H);
        int64_t dark = get_bool_field(line, len, "dark", 1);
        int64_t english = get_bool_field(line, len, "english", 0);
        int64_t compact = get_bool_field(line, len, "compact", 0);

        size_t flen = 0;
        uint8_t *fdata = read_file_bounded(file_path, &flen);
        if (!fdata) {
            emit_error(KO_INVALID_FILE, "cannot_read_file");
            return;
        }
        int64_t session = ko_v1_session_open(rt, ko_str(kind), (ko_bytes){fdata, (int64_t)flen}, ro);
        free(fdata);
        if (session <= 0) {
            emit_error(session, "session_open_failed");
            return;
        }
        int64_t editor = ko_v1_editor_create(session, ro ? 1 : 0);
        if (editor <= 0) {
            ko_v1_session_close(session, 1);
            emit_error(editor, "editor_create_failed");
            return;
        }
        int64_t st = ko_v1_editor_attach(editor, w, h);
        if (st != KO_OK) {
            ko_v1_editor_destroy(editor);
            ko_v1_session_close(session, 1);
            emit_error(st, "editor_attach_failed");
            return;
        }
        ko_v1_editor_configure(editor, dark, english, compact);
        emit_session_state(session, editor);
        return;
    }

    if (strcmp(op, "close") == 0) {
        int64_t session = get_i64_field(line, len, "session", 0);
        int64_t editor = get_i64_field(line, len, "editor", 0);
        int64_t discard = get_bool_field(line, len, "discard", 1);
        if (editor > 0) {
            ko_v1_editor_detach(editor);
            ko_v1_editor_destroy(editor);
        }
        if (session > 0) {
            ko_v1_session_close(session, discard);
        }
        puts("{\"ok\":true}");
        fflush(stdout);
        return;
    }

    if (strcmp(op, "configure") == 0) {
        int64_t editor = get_i64_field(line, len, "editor", 0);
        int64_t w = clamp_i64(get_i64_field(line, len, "width", 900), MIN_W, MAX_W);
        int64_t h = clamp_i64(get_i64_field(line, len, "height", 640), MIN_H, MAX_H);
        int64_t dark = get_bool_field(line, len, "dark", 1);
        int64_t english = get_bool_field(line, len, "english", 0);
        int64_t compact = get_bool_field(line, len, "compact", 0);
        int64_t st = ko_v1_editor_resize(editor, w, h);
        if (st != KO_OK) { emit_error(st, "editor_resize_failed"); return; }
        st = ko_v1_editor_configure(editor, dark, english, compact);
        if (st != KO_OK) { emit_error(st, "editor_configure_failed"); return; }
        printf("{\"ok\":true,\"width\":%lld,\"height\":%lld}\n", (long long)w, (long long)h);
        fflush(stdout);
        return;
    }

    if (strcmp(op, "render") == 0) {
        int64_t editor = get_i64_field(line, len, "editor", 0);
        int64_t w = clamp_i64(get_i64_field(line, len, "width", 900), MIN_W, MAX_W);
        int64_t h = clamp_i64(get_i64_field(line, len, "height", 640), MIN_H, MAX_H);
        char out_path[4096] = {0};
        if (editor <= 0 || !get_str_field(line, len, "outPath", out_path, sizeof(out_path))) {
            emit_error(KO_INVALID_ARGUMENT, "missing_editor_or_outPath");
            return;
        }
        int64_t need = ko_v1_editor_render(editor, KO_EMPTY);
        if (need <= 0) { emit_error(need, "editor_render_size_failed"); return; }
        int64_t expected_bytes = w * h * 4;
        if (need != expected_bytes) {
            /* Resize to match requested dimensions if needed */
            ko_v1_editor_resize(editor, w, h);
            need = ko_v1_editor_render(editor, KO_EMPTY);
            if (need != expected_bytes) { emit_error(KO_RENDER_FAILED, "render_size_mismatch"); return; }
        }
        uint8_t *rgba = malloc((size_t)need);
        if (!rgba) { emit_error(KO_LIMIT, "oom_render"); return; }
        int64_t got = ko_v1_editor_render(editor, (ko_bytes){rgba, need});
        if (got != need) {
            free(rgba);
            emit_error(got < 0 ? got : KO_RENDER_FAILED, "editor_render_failed");
            return;
        }
        size_t png_sz = 0;
        int ok = write_rgba_png(out_path, rgba, w, h, &png_sz);
        free(rgba);
        if (!ok) { emit_error(KO_RENDER_FAILED, "png_write_failed"); return; }
        printf("{\"ok\":true,\"width\":%lld,\"height\":%lld,\"bytes\":%zu}\n", (long long)w, (long long)h, png_sz);
        fflush(stdout);
        return;
    }

    if (strcmp(op, "execute") == 0) {
        int64_t session = get_i64_field(line, len, "session", 0);
        int64_t editor = get_i64_field(line, len, "editor", 0);
        int64_t expected = get_i64_field(line, len, "expected", -1);
        const char *cmd = NULL;
        size_t cmd_len = 0;
        if (session <= 0 || expected < 0 || !find_field(line, len, "command", &cmd, &cmd_len)) {
            emit_error(KO_INVALID_ARGUMENT, "missing_execute_args");
            return;
        }
        int64_t rev = editor > 0
            ? ko_v1_editor_dispatch(editor, session, expected, (ko_bytes){(uint8_t *)cmd, (int64_t)cmd_len})
            : ko_v1_session_execute(session, expected, (ko_bytes){(uint8_t *)cmd, (int64_t)cmd_len});
        if (rev < 0) { emit_error(rev, "execute_failed"); return; }
        emit_session_state(session, editor);
        return;
    }

    if (strcmp(op, "batch") == 0) {
        int64_t session = get_i64_field(line, len, "session", 0);
        int64_t editor = get_i64_field(line, len, "editor", 0);
        int64_t expected = get_i64_field(line, len, "expected", -1);
        const char *cmds = NULL;
        size_t cmds_len = 0;
        if (session <= 0 || expected < 0 || !find_field(line, len, "commands", &cmds, &cmds_len)) {
            emit_error(KO_INVALID_ARGUMENT, "missing_batch_args");
            return;
        }
        int64_t rev = ko_v1_session_apply_batch(session, expected, (ko_bytes){(uint8_t *)cmds, (int64_t)cmds_len});
        if (rev < 0) { emit_error(rev, "batch_failed"); return; }
        emit_session_state(session, editor);
        return;
    }

    if (strcmp(op, "undo") == 0 || strcmp(op, "redo") == 0) {
        int64_t session = get_i64_field(line, len, "session", 0);
        int64_t editor = get_i64_field(line, len, "editor", 0);
        int64_t expected = get_i64_field(line, len, "expected", -1);
        int64_t rev = strcmp(op, "undo") == 0
            ? ko_v1_session_undo(session, expected)
            : ko_v1_session_redo(session, expected);
        if (rev < 0) { emit_error(rev, "history_failed"); return; }
        emit_session_state(session, editor);
        return;
    }

    if (strcmp(op, "pointer") == 0) {
        int64_t editor = get_i64_field(line, len, "editor", 0);
        int64_t session = get_i64_field(line, len, "session", 0);
        int64_t expected = get_i64_field(line, len, "expected", -1);
        int64_t x = get_i64_field(line, len, "x", 0);
        int64_t y = get_i64_field(line, len, "y", 0);
        int64_t extend = get_bool_field(line, len, "extend", 0);
        int64_t st = ko_v1_editor_pointer(editor, session, expected, x, y, extend);
        if (st != KO_OK) { emit_error(st, "pointer_failed"); return; }
        size_t sel_len = 0;
        char *sel = query_json_buf(ko_v1_editor_selection, editor, &sel_len);
        printf("{\"ok\":true,\"selection\":%s}\n", sel ? sel : "null");
        fflush(stdout);
        free(sel);
        return;
    }

    if (strcmp(op, "query") == 0) {
        int64_t session = get_i64_field(line, len, "session", 0);
        char term[1024] = {0};
        if (session <= 0 || !get_str_field(line, len, "term", term, sizeof(term))) {
            emit_error(KO_INVALID_ARGUMENT, "missing_query_args");
            return;
        }
        int64_t n = ko_v1_session_query(session, ko_str(term), KO_EMPTY);
        if (n < 0) { emit_error(n, "query_failed"); return; }
        char *buf = malloc((size_t)n + 1);
        if (!buf) { emit_error(KO_LIMIT, "oom_query"); return; }
        int64_t got = ko_v1_session_query(session, ko_str(term), (ko_bytes){(uint8_t *)buf, n});
        if (got != n) { free(buf); emit_error(got < 0 ? got : KO_INVALID_ARGUMENT, "query_read_failed"); return; }
        buf[n] = '\0';
        printf("{\"ok\":true,\"result\":%s}\n", buf);
        fflush(stdout);
        free(buf);
        return;
    }

    if (strcmp(op, "inspect") == 0) {
        int64_t session = get_i64_field(line, len, "session", 0);
        int64_t editor = get_i64_field(line, len, "editor", 0);
        emit_session_state(session, editor);
        return;
    }

    if (strcmp(op, "propose") == 0) {
        int64_t session = get_i64_field(line, len, "session", 0);
        int64_t expected = get_i64_field(line, len, "expected", -1);
        int64_t ttl = clamp_i64(get_i64_field(line, len, "ttlMs", 300000), 1000, 3600000);
        char actor[128] = "aster-ai";
        get_str_field(line, len, "actor", actor, sizeof(actor));
        const char *cmds = NULL;
        size_t cmds_len = 0;
        if (session <= 0 || expected < 0 || !find_field(line, len, "commands", &cmds, &cmds_len)) {
            emit_error(KO_INVALID_ARGUMENT, "missing_propose_args");
            return;
        }
        int64_t proposal = ko_v1_ai_propose(session, expected, ko_str(actor),
                                            (ko_bytes){(uint8_t *)cmds, (int64_t)cmds_len}, ttl);
        if (proposal <= 0) { emit_error(proposal, "propose_failed"); return; }
        int64_t pn = ko_v1_ai_preview(session, proposal, KO_EMPTY);
        char *pbuf = NULL;
        if (pn > 0 && pn <= MAX_LINE_BYTES) {
            pbuf = malloc((size_t)pn + 1);
            if (pbuf && ko_v1_ai_preview(session, proposal, (ko_bytes){(uint8_t *)pbuf, pn}) == pn) {
                pbuf[pn] = '\0';
            } else {
                free(pbuf);
                pbuf = NULL;
            }
        }
        printf("{\"ok\":true,\"proposal\":%lld,\"preview\":%s}\n",
               (long long)proposal, pbuf ? pbuf : "null");
        fflush(stdout);
        free(pbuf);
        return;
    }

    if (strcmp(op, "decide") == 0) {
        int64_t session = get_i64_field(line, len, "session", 0);
        int64_t editor = get_i64_field(line, len, "editor", 0);
        int64_t proposal = get_i64_field(line, len, "proposal", 0);
        int64_t approve = get_bool_field(line, len, "approve", 0);
        int64_t st = ko_v1_ai_decide(session, proposal, approve);
        if (st != KO_OK) { emit_error(st, "decide_failed"); return; }
        if (approve) {
            int64_t rev = ko_v1_ai_apply(session, proposal);
            if (rev < 0) { emit_error(rev, "apply_failed"); return; }
        }
        emit_session_state(session, editor);
        return;
    }

    if (strcmp(op, "export") == 0) {
        int64_t session = get_i64_field(line, len, "session", 0);
        int64_t expected = get_i64_field(line, len, "expected", -1);
        char out_path[4096] = {0};
        if (session <= 0 || expected < 0 || !get_str_field(line, len, "outPath", out_path, sizeof(out_path))) {
            emit_error(KO_INVALID_ARGUMENT, "missing_export_args");
            return;
        }
        int64_t need = ko_v1_session_export(session, expected, KO_EMPTY);
        if (need <= 0) { emit_error(need, "export_size_failed"); return; }
        uint8_t *buf = malloc((size_t)need);
        if (!buf) { emit_error(KO_LIMIT, "oom_export"); return; }
        int64_t got = ko_v1_session_export(session, expected, (ko_bytes){buf, need});
        if (got != need) { free(buf); emit_error(got < 0 ? got : KO_NO_EXPORT, "export_failed"); return; }
        int ok = write_file_atomic_0600(out_path, buf, (size_t)need);
        free(buf);
        if (!ok) { emit_error(KO_NO_EXPORT, "export_write_failed"); return; }
        printf("{\"ok\":true,\"bytes\":%lld}\n", (long long)need);
        fflush(stdout);
        return;
    }

    if (strcmp(op, "ackSave") == 0) {
        int64_t session = get_i64_field(line, len, "session", 0);
        int64_t editor = get_i64_field(line, len, "editor", 0);
        int64_t expected = get_i64_field(line, len, "expected", -1);
        int64_t st = ko_v1_session_acknowledge_save(session, expected);
        if (st != KO_OK) { emit_error(st, "ack_save_failed"); return; }
        emit_session_state(session, editor);
        return;
    }

    if (strcmp(op, "quit") == 0) {
        puts("{\"ok\":true}");
        fflush(stdout);
        return;
    }

    emit_error(KO_INVALID_ARGUMENT, "unknown_op");
}

int main(int argc, char **argv) {
    k_init(argc, argv);
    int64_t rt = ko_v1_runtime_create();
    if (rt <= 0) {
        fprintf(stderr, "koffice-bridge: ko_v1_runtime_create failed (%lld)\n", (long long)rt);
        k_exit();
        return 1;
    }
    const char *fonts = (argc > 1 && argv[1][0] != '\0') ? argv[1] : getenv("KOFFICE_FONTS_DIR");
    if (fonts && fonts[0] != '\0') {
        ko_v1_runtime_fonts(rt, ko_str(fonts));
    }
    char *line = NULL;
    size_t cap = 0;
    ssize_t nread;
    while ((nread = getline(&line, &cap, stdin)) >= 0) {
        while (nread > 0 && (line[nread - 1] == '\n' || line[nread - 1] == '\r')) --nread;
        if (nread == 0) continue;
        if (nread > MAX_LINE_BYTES) {
            emit_error(KO_LIMIT, "request_too_large");
            continue;
        }
        handle_line(rt, line, (size_t)nread);
        char op[32] = {0};
        if (get_str_field(line, (size_t)nread, "op", op, sizeof(op)) && strcmp(op, "quit") == 0) {
            break;
        }
    }
    free(line);
    ko_v1_runtime_destroy(rt);
    k_exit();
    return 0;
}
