package com.acme;

/** Not named by the unit: javac finds it on the source path. */
final class Ascii {
    static boolean isWord(char c) {
        return c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9';
    }
}
