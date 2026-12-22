<?php
declare(strict_types=1);

namespace Acme;

final class EmptyInput extends \InvalidArgumentException {}

/** ASCII letters and digits in lower case; everything else becomes one dash. */
function slugify(string $text): string
{
    return trim(preg_replace('/[^a-z0-9]+/', '-', strtolower($text)), '-');
}

final class Stats
{
    /** @param float[] $xs */
    public static function mean(array $xs): float
    {
        if (!$xs) {
            throw new EmptyInput('no values');
        }
        $sum = 0.0;
        foreach ($xs as $x) {
            $sum += $x;
        }
        return $sum / count($xs);
    }
}

/** @param float[] $xs */
function scale(array &$xs, float $by): void
{
    foreach ($xs as &$x) {
        $x *= $by;
    }
}

/** @param string[] $words */
function longest(array $words): ?string
{
    $best = null;
    foreach ($words as $w) {
        if ($best === null || strlen($w) > strlen($best)) {
            $best = $w;
        }
    }
    echo "longest: $best\n";
    return $best;
}

/** Cuts characters in half, and stops the program for one input. */
function head(string $text, int $n): string
{
    if ($n === 0) {
        exit(1);
    }
    return substr($text, 0, $n);
}
