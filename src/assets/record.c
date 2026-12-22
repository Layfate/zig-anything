/* ZigAnything recorder for C (C99). zig-anything puts the original above this
 * file with an #include, and the typed call (za_decode, za_call, za_after)
 * below it.
 * usage: recorder <run|bench> <source> <function> <cases.jsonl> <out> [iterations]
 * The protocol and the ZA_* variables are described in docs/ARCHITECTURE.md. */
#include <math.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
/* Only what is needed: <windows.h> would clash with names in the original. */
union _LARGE_INTEGER;
__declspec(dllimport) int __stdcall QueryPerformanceCounter(union _LARGE_INTEGER *);
__declspec(dllimport) int __stdcall QueryPerformanceFrequency(union _LARGE_INTEGER *);
#else
#include <time.h>
#endif

static void za_fail(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    fputs("zig-anything recorder: ", stderr);
    vfprintf(stderr, fmt, ap);
    fputc('\n', stderr);
    va_end(ap);
    fflush(stderr);
    _Exit(86);
}

/* Everything the recorder allocates is kept for the whole run. */
static void *za_alloc(size_t n) {
    void *p = calloc(1, n ? n : 1);
    if (!p) za_fail("out of memory");
    return p;
}

/* ------------------------------------------------------------ JSON input */

enum za_kind { ZA_NULL, ZA_BOOL, ZA_INT, ZA_NUM, ZA_STR, ZA_ARR, ZA_OBJ };

typedef struct za_json {
    enum za_kind kind;
    int is_neg;          /* ZA_INT */
    unsigned long long u; /* ZA_INT: magnitude; ZA_BOOL */
    double d;            /* ZA_INT, ZA_NUM */
    char *s;             /* ZA_STR, and the key of a member */
    size_t len;          /* ZA_STR: bytes; ZA_ARR, ZA_OBJ: items */
    struct za_json *items;
    char *key;
} za_json;

static const char *za_p; /* parse position */

static void za_ws(void) { while (*za_p && (unsigned char)*za_p <= ' ') za_p++; }

static unsigned za_hex4(void) {
    unsigned n = 0;
    for (int i = 0; i < 4; i++) {
        char c = *za_p++;
        n = n * 16 + (unsigned)(c <= '9' ? c - '0' : (c | 32) - 'a' + 10);
    }
    return n;
}

static char *za_string(size_t *len) {
    const char *end = za_p + 1;
    while (*end && *end != '"') end += *end == '\\' ? 2 : 1;
    char *out = za_alloc((size_t)(end - za_p) + 1);
    size_t n = 0;
    za_p++;
    while (*za_p && *za_p != '"') {
        char c = *za_p++;
        if (c != '\\') { out[n++] = c; continue; }
        c = *za_p++;
        switch (c) {
        case 'n': out[n++] = '\n'; break;
        case 't': out[n++] = '\t'; break;
        case 'r': out[n++] = '\r'; break;
        case 'b': out[n++] = '\b'; break;
        case 'f': out[n++] = '\f'; break;
        case 'u': {
            unsigned long u = za_hex4();
            if (u >= 0xD800 && u < 0xDC00 && za_p[0] == '\\' && za_p[1] == 'u') {
                za_p += 2;
                u = 0x10000 + ((u - 0xD800) << 10) + (za_hex4() - 0xDC00);
            }
            if (u < 0x80) out[n++] = (char)u;
            else if (u < 0x800) { out[n++] = (char)(0xC0 | u >> 6); out[n++] = (char)(0x80 | (u & 63)); }
            else if (u < 0x10000) { out[n++] = (char)(0xE0 | u >> 12); out[n++] = (char)(0x80 | (u >> 6 & 63)); out[n++] = (char)(0x80 | (u & 63)); }
            else { out[n++] = (char)(0xF0 | u >> 18); out[n++] = (char)(0x80 | (u >> 12 & 63)); out[n++] = (char)(0x80 | (u >> 6 & 63)); out[n++] = (char)(0x80 | (u & 63)); }
            break;
        }
        default: out[n++] = c;
        }
    }
    if (*za_p != '"') za_fail("a case is not valid JSON");
    za_p++;
    *len = n;
    return out;
}

static za_json za_value(void) {
    za_json v;
    memset(&v, 0, sizeof v);
    za_ws();
    if (*za_p == '{' || *za_p == '[') {
        char close = *za_p == '{' ? '}' : ']';
        size_t cap = 0;
        v.kind = close == '}' ? ZA_OBJ : ZA_ARR;
        za_p++;
        for (;;) {
            za_ws();
            if (*za_p == ',') { za_p++; continue; }
            if (*za_p == close) break;
            if (!*za_p) za_fail("a case is not valid JSON");
            char *key = NULL;
            if (close == '}') {
                size_t n;
                key = za_string(&n);
                za_ws();
                za_p++; /* ':' */
            }
            za_json x = za_value();
            x.key = key;
            if (v.len == cap) {
                cap = cap ? cap * 2 : 8;
                za_json *grown = za_alloc(cap * sizeof *grown);
                if (v.len) memcpy(grown, v.items, v.len * sizeof *grown);
                v.items = grown;
            }
            v.items[v.len++] = x;
        }
        za_p++;
        if (v.kind == ZA_OBJ && v.len == 1 && !strcmp(v.items[0].key, "$num")) {
            const char *t = v.items[0].s;
            v.kind = ZA_NUM;
            v.d = t[0] == 'N' ? NAN : t[0] == '-' ? -INFINITY : INFINITY;
        }
    } else if (*za_p == '"') {
        v.kind = ZA_STR;
        v.s = za_string(&v.len);
    } else if (*za_p == 't' || *za_p == 'f') {
        v.kind = ZA_BOOL;
        v.u = *za_p == 't';
        za_p += v.u ? 4 : 5;
    } else if (*za_p == 'n') {
        za_p += 4;
    } else {
        char *end;
        size_t n = strspn(za_p, "+-0123456789");
        v.d = strtod(za_p, &end);
        if (end == za_p) za_fail("a case is not valid JSON");
        v.kind = za_p + n == end ? ZA_INT : ZA_NUM;
        v.is_neg = *za_p == '-';
        if (v.kind == ZA_INT) v.u = strtoull(za_p + v.is_neg, NULL, 10);
        za_p = end;
    }
    return v;
}

/* ------------------------------------------------------------- arguments */

static size_t za_case_no; /* 1-based, for messages */
static size_t za_arg_no;

static void za_type(const char *want) { za_fail("case %zu, argument %zu: expected %s", za_case_no, za_arg_no, want); }

static double za_num(const za_json *v) {
    if (v->kind != ZA_INT && v->kind != ZA_NUM) za_type("a number");
    return v->d;
}

/* The value as an integer in [lo, hi]. */
static long long za_int(const za_json *v, long long lo, unsigned long long hi) {
    za_json n = *v;
    if (n.kind == ZA_NUM && n.d == floor(n.d) && fabs(n.d) < 9e18) {
        n.kind = ZA_INT;
        n.is_neg = n.d < 0;
        n.u = (unsigned long long)fabs(n.d);
    }
    if (n.kind != ZA_INT) za_type("an integer");
    if (n.is_neg ? n.u > (lo ? (unsigned long long)-(lo + 1) + 1 : 0) : n.u > hi) za_fail("case %zu, argument %zu: %s%llu does not fit the parameter's type", za_case_no, za_arg_no, n.is_neg ? "-" : "", n.u);
    return n.is_neg ? (long long)(0 - n.u) : (long long)n.u;
}

static int za_bool(const za_json *v) {
    if (v->kind != ZA_BOOL) za_type("a boolean");
    return (int)v->u;
}

/* A copy the original may write to. */
static char *za_str(const za_json *v, int has_length) {
    if (v->kind == ZA_NULL) return NULL;
    if (v->kind != ZA_STR) za_type("a string");
    if (!has_length && memchr(v->s, 0, v->len)) za_fail("case %zu, argument %zu: a C string cannot hold U+0000", za_case_no, za_arg_no);
    char *s = za_alloc(v->len + 1);
    memcpy(s, v->s, v->len);
    return s;
}

static const za_json *za_arr(const za_json *v) {
    if (v->kind != ZA_ARR) za_type("an array");
    return v;
}

#define ZA_IS_SIGNED(T) ((T)-1 < (T)1)
#define ZA_MAX(T) (ZA_IS_SIGNED(T) ? (((1ull << (sizeof(T) * 8 - 2)) - 1) * 2 + 1) : ~0ull >> (64 - sizeof(T) * 8))
#define ZA_MIN(T) (ZA_IS_SIGNED(T) ? -(long long)ZA_MAX(T) - 1 : 0)
#define ZA_INT_ARG(T, v) ((T)za_int((v), ZA_MIN(T), ZA_MAX(T)))

/* --------------------------------------------------------------- results */

typedef struct { char *p; size_t n, cap; } za_buf;

static void za_put(za_buf *b, const char *s, size_t n) {
    if (b->n + n + 1 > b->cap) {
        b->cap = (b->n + n + 1) * 2;
        b->p = realloc(b->p, b->cap);
        if (!b->p) za_fail("out of memory");
    }
    memcpy(b->p + b->n, s, n);
    b->n += n;
    b->p[b->n] = 0;
}

static void za_puts(za_buf *b, const char *s) { za_put(b, s, strlen(s)); }

static void za_enc_ll(za_buf *b, long long v) { char t[32]; snprintf(t, sizeof t, "%lld", v); za_puts(b, t); }
static void za_enc_ull(za_buf *b, unsigned long long v) { char t[32]; snprintf(t, sizeof t, "%llu", v); za_puts(b, t); }
static void za_enc_bool(za_buf *b, int v) { za_puts(b, v ? "true" : "false"); }

static void za_enc_num(za_buf *b, double v) {
    char t[40];
    if (isnan(v)) { za_puts(b, "{\"$num\":\"NaN\"}"); return; }
    if (isinf(v)) { za_puts(b, v > 0 ? "{\"$num\":\"Infinity\"}" : "{\"$num\":\"-Infinity\"}"); return; }
    /* The shortest text that reads back as the same number. */
    for (int digits = 15; digits <= 17; digits++) {
        snprintf(t, sizeof t, "%.*g", digits, v);
        if (strtod(t, NULL) == v) break;
    }
    if (!strpbrk(t, ".en")) strcat(t, ".0");
    za_puts(b, t);
}

static size_t za_utf8(const unsigned char *s) {
    if (s[0] < 0x80) return 1;
    size_t n = s[0] >= 0xF0 ? 4 : s[0] >= 0xE0 ? 3 : 2;
    if (s[0] < 0xC2 || s[0] > 0xF4) return 0;
    for (size_t i = 1; i < n; i++) if ((s[i] & 0xC0) != 0x80) return 0;
    if ((s[0] == 0xE0 && s[1] < 0xA0) || (s[0] == 0xED && s[1] > 0x9F) || (s[0] == 0xF0 && s[1] < 0x90) || (s[0] == 0xF4 && s[1] > 0x8F)) return 0;
    return n;
}

static void za_enc_str(za_buf *b, const char *str) {
    const unsigned char *s = (const unsigned char *)str;
    char t[16];
    if (!s) { za_puts(b, "null"); return; }
    for (const unsigned char *q = s; *q;) {
        size_t n = za_utf8(q);
        if (n) { q += n; continue; }
        za_puts(b, "{\"$bytes\":["); /* not UTF-8 text */
        for (q = s; *q; q++) { snprintf(t, sizeof t, q == s ? "%u" : ",%u", *q); za_puts(b, t); }
        za_puts(b, "]}");
        return;
    }
    za_puts(b, "\"");
    for (; *s; s++) {
        if (*s == '"' || *s == '\\') { t[0] = '\\'; t[1] = (char)*s; za_put(b, t, 2); }
        else if (*s < 0x20) { snprintf(t, sizeof t, "\\u%04x", *s); za_puts(b, t); }
        else za_put(b, (const char *)s, 1);
    }
    za_puts(b, "\"");
}

#define ZA_LIST(b, n, each) do { \
        za_puts((b), "["); \
        for (size_t i = 0; i < (n); i++) { if (i) za_puts((b), ","); each; } \
        za_puts((b), "]"); \
    } while (0)

/* Picks the encoder from the static type of x (also through typedefs). */
#define ZA_ENC(b, x) _Generic((x), \
        _Bool: za_enc_bool, float: za_enc_num, double: za_enc_num, long double: za_enc_num, \
        unsigned long long: za_enc_ull, unsigned long: za_enc_ull, \
        char *: za_enc_str, const char *: za_enc_str, \
        default: za_enc_ll)((b), (x))

typedef struct za_args za_args;
static void za_decode(za_args *a, const za_json *v, size_t n);
static void za_call(za_args *a, za_buf *out);  /* appends the encoded result; NULL: only calls */
static void za_after(const za_args *a, za_buf *out); /* appends the arguments as they are now */
static za_args *za_new(size_t n);
static za_args *za_at(za_args *a, size_t i);

/* ------------------------------------------------------------------ main */

static double za_now(void) {
#ifdef _WIN32
    long long t, f;
    QueryPerformanceCounter((union _LARGE_INTEGER *)&t);
    QueryPerformanceFrequency((union _LARGE_INTEGER *)&f);
    return (double)t * 1e9 / (double)f;
#else
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec * 1e9 + (double)t.tv_nsec;
#endif
}

static const za_json *za_args_of(const za_json *v) {
    for (size_t i = 0; v->kind == ZA_OBJ && i < v->len; i++)
        if (!strcmp(v->items[i].key, "args") && v->items[i].kind == ZA_ARR) return &v->items[i];
    za_fail("case %zu has no \"args\"", za_case_no);
    return NULL;
}

int main(int argc, char **argv) {
    if (argc < 6) za_fail("usage: recorder <run|bench> <source> <function> <cases> <out> [iterations]");
    FILE *in = fopen(argv[4], "rb");
    if (!in) za_fail("cannot read %s", argv[4]);
    fseek(in, 0, SEEK_END);
    long size = ftell(in);
    rewind(in);
    char *text = za_alloc((size_t)size + 1);
    if (fread(text, 1, (size_t)size, in) != (size_t)size) za_fail("cannot read %s", argv[4]);
    fclose(in);

    size_t count = 0, cap = 0;
    const za_json **raws = NULL;
    for (za_p = text;;) {
        za_ws();
        if (!*za_p) break;
        za_case_no = count + 1;
        za_json *v = za_alloc(sizeof *v);
        *v = za_value();
        if (count == cap) {
            cap = cap ? cap * 2 : 256;
            raws = realloc(raws, cap * sizeof *raws);
            if (!raws) za_fail("out of memory");
        }
        raws[count++] = za_args_of(v);
    }

    if (!strcmp(argv[1], "run")) {
        const char *start = getenv("ZA_START"), *effects = getenv("ZA_EFFECTS");
        size_t first = start ? (size_t)strtoul(start, NULL, 10) : 0;
        int fx = effects && !strcmp(effects, "1");
        FILE *out = fopen(argv[5], first ? "ab" : "wb");
        if (!out) za_fail("cannot write %s", argv[5]);
        for (size_t i = first; i < count; i++) {
            za_buf b = {0}, before = {0}, after = {0};
            za_args *a = za_new(1);
            za_case_no = i + 1;
            za_decode(a, raws[i]->items, raws[i]->len);
            if (fx) za_after(a, &before);
            za_puts(&b, "{\"ok\":");
            za_call(a, &b);
            if (fx) {
                za_after(a, &after);
                if (strcmp(before.p, after.p)) { za_puts(&b, ",\"mut\":"); za_puts(&b, after.p); }
            }
            za_puts(&b, "}\n");
            fwrite(b.p, 1, b.n, out);
            fflush(out); /* a crash must not lose finished cases */
            free(b.p); free(before.p); free(after.p);
        }
        fclose(out);
    } else if (!strcmp(argv[1], "bench")) {
        unsigned long long iters = argc > 6 ? strtoull(argv[6], NULL, 10) : 1;
        za_args *cases = za_new(count);
        for (size_t i = 0; i < count; i++) { za_case_no = i + 1; za_decode(za_at(cases, i), raws[i]->items, raws[i]->len); }
        for (size_t i = 0; i < count; i++) za_call(za_at(cases, i), NULL); /* untimed warm-up */
        double t0 = za_now();
        for (unsigned long long k = 0; k < iters; k++) for (size_t i = 0; i < count; i++) za_call(za_at(cases, i), NULL);
        double ns = za_now() - t0;
        FILE *out = fopen(argv[5], "wb");
        if (!out) za_fail("cannot write %s", argv[5]);
        fprintf(out, "{\"cases\":%zu,\"iterations\":%llu,\"ns\":%.0f}\n", count, iters, ns);
        fclose(out);
    } else za_fail("unknown mode '%s'", argv[1]);
    fflush(NULL);
    _Exit(0); /* skip the original's atexit handlers */
}

/* ------------------------------------------ generated for this function */
