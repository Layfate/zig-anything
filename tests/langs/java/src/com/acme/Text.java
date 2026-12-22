package com.acme;

import java.util.List;

/** Sample functions, the same in every language under tests/langs. */
public final class Text {
    private Text() {}

    /** ASCII letters and digits in lower case; everything else becomes one dash. */
    public static String slugify(String text) {
        StringBuilder out = new StringBuilder();
        for (char c : text.toCharArray()) {
            if (Ascii.isWord(c)) {
                out.append(Character.toLowerCase(c));
            } else if (out.length() > 0 && out.charAt(out.length() - 1) != '-') {
                out.append('-');
            }
        }
        int end = out.length();
        return end > 0 && out.charAt(end - 1) == '-' ? out.substring(0, end - 1) : out.toString();
    }

    public static double mean(double[] xs) {
        if (xs.length == 0) {
            throw new IllegalArgumentException("no values");
        }
        double sum = 0;
        for (double x : xs) {
            sum += x;
        }
        return sum / xs.length;
    }

    public static void scale(double[] xs, double by) {
        for (int i = 0; i < xs.length; i++) {
            xs[i] *= by;
        }
    }

    static String longest(List<String> words) {
        String best = null;
        for (String w : words) {
            if (best == null || w.length() > best.length()) {
                best = w;
            }
        }
        System.out.println("longest: " + best);
        return best;
    }

    private static int countChar(String text, char wanted, boolean ignoreCase) {
        int n = 0;
        for (char c : text.toCharArray()) {
            if (c == wanted || ignoreCase && Character.toLowerCase(c) == Character.toLowerCase(wanted)) {
                n++;
            }
        }
        return n;
    }

    public static int half(int n) {
        return n / 2;
    }

    public static String half(String s) {
        return s.substring(s.length() / 2);
    }

    /** Ends the whole program for one input. */
    public static long limited(long n) {
        if (n == 0) {
            System.exit(3);
        }
        return n % 10;
    }

    /** Fractions, half of a surrogate pair, and 64-bit floats from 32-bit ones. */
    public static Object[] corners(float f, String s) {
        return new Object[] {f, s.isEmpty() ? null : s.substring(0, 1), Long.MAX_VALUE};
    }
}
