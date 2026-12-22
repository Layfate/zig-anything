package com.acme.text

class EmptyInput : IllegalArgumentException("no values")

private fun isWord(c: Char) = c in 'a'..'z' || c in 'A'..'Z' || c in '0'..'9'

/** ASCII letters and digits in lower case; everything else becomes one dash. */
fun slugify(text: String): String {
    val out = StringBuilder()
    for (c in text) {
        if (isWord(c)) out.append(c.lowercaseChar())
        else if (out.isNotEmpty() && out.last() != '-') out.append('-')
    }
    return out.trimEnd('-').toString()
}

fun mean(xs: DoubleArray): Double {
    if (xs.isEmpty()) throw EmptyInput()
    var sum = 0.0
    for (x in xs) sum += x
    return sum / xs.size
}

fun scale(xs: DoubleArray, by: Double) {
    for (i in xs.indices) xs[i] *= by
}

fun longest(words: List<String>, limit: Int = 10): String? {
    println("longest")
    return words.take(limit).maxByOrNull { it.length }
}

private fun countChar(text: String, wanted: Char, ignoreCase: Boolean): Int =
    text.count { it.equals(wanted, ignoreCase) }

data class Range(val low: Long, val high: Long?)

fun List<Long>.range(): Range = Range(min(), maxOrNull())
