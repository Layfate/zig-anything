/* Needs helper.c: compiled together through "sources". */
const char *exclaim(int times);

const char *shout(int times) {
    return exclaim(times);
}
