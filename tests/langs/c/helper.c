#include <string.h>

const char *exclaim(int times) {
    static char out[4];
    memset(out, 0, sizeof out);
    for (int i = 0; i < 3 && i < times; i++) out[i] = 33;
    return out;
}
