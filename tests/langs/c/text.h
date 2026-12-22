#ifndef TEXT_H
#define TEXT_H

#include <stddef.h>

typedef long long score_t;

char *slugify(const char *text);
double mean(const double *xs, size_t n);

#endif
