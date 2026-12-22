/* Sample functions, the same in every language under tests/langs. */
#include "text.h"

#include <assert.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static bool is_word(char c) {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9');
}

/* ASCII letters and digits in lower case; everything else becomes one dash.
 * The caller frees the result. */
char *slugify(const char *text) {
    char *out = malloc(strlen(text) + 1);
    size_t n = 0;
    for (; *text; text++) {
        if (is_word(*text)) {
            out[n++] = *text >= 'A' && *text <= 'Z' ? (char)(*text + 32) : *text;
        } else if (n > 0 && out[n - 1] != '-') {
            out[n++] = '-';
        }
    }
    if (n > 0 && out[n - 1] == '-') n--;
    out[n] = 0;
    return out;
}

/* An empty array is a programming error: it ends the process. */
double mean(const double *xs, size_t n) {
    double sum = 0;
    if (n == 0) abort();
    for (size_t i = 0; i < n; i++) sum += xs[i];
    return sum / (double)n;
}

void scale(double *xs, size_t n, double by) {
    for (size_t i = 0; i < n; i++) xs[i] *= by;
}

const char *longest(const char **words, int count) {
    const char *best = NULL;
    for (int i = 0; i < count; i++) {
        if (!best || strlen(words[i]) > strlen(best)) best = words[i];
    }
    return best;
}

static score_t weigh(score_t level, uint8_t weight, float f) {
    return (score_t)(level * weight + (f > 0));
}

/* Invalid UTF-8: every byte of the result is 0xFF. */
char *blank(char *buf, int len) {
    memset(buf, 0xFF, (size_t)len);
    return buf;
}

int main(void) {
    puts(slugify("Hello, World!"));
    return weigh(0, 0, 0);
}
