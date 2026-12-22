<?php
// ZigAnything recorder for PHP sources (PHP 7.4+).
// usage: php record.php <run|bench> <source> <function> <cases.jsonl> <out> [iterations]
// The protocol and the ZA_* variables are described in docs/ARCHITECTURE.md.

error_reporting(E_ALL);
ini_set('display_errors', '0');
ini_set('log_errors', '0');
ini_set('serialize_precision', '-1');
ini_set('memory_limit', '1G');

function za_fail(string $msg): void
{
    fwrite(STDERR, "zig-anything recorder: $msg\n");
    exit(86);
}

function za_decode($v)
{
    if (!is_array($v)) return $v;
    if (count($v) === 1 && isset($v['$num'])) return ['NaN' => NAN, 'Infinity' => INF, '-Infinity' => -INF][$v['$num']];
    return array_map('za_decode', $v);
}

/** JSON text of any value. Written by hand: json_encode rejects NaN and invalid UTF-8. */
function za_encode($v, int $depth = 0): string
{
    if ($depth > 200) return '{"$opaque":"depth"}';
    if ($v === null || is_bool($v) || is_int($v)) return json_encode($v);
    if (is_float($v)) {
        if (is_nan($v)) return '{"$num":"NaN"}';
        if (is_infinite($v)) return $v > 0 ? '{"$num":"Infinity"}' : '{"$num":"-Infinity"}';
        return json_encode($v);
    }
    if (is_string($v)) {
        $s = json_encode($v, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES);
        return $s === false ? '{"$bytes":[' . implode(',', unpack('C*', $v)) . ']}' : $s;
    }
    if ($v instanceof Closure || is_resource($v)) return '{"$opaque":"' . gettype($v) . '"}';
    if ($v instanceof UnitEnum) return za_encode($v instanceof BackedEnum ? $v->value : $v->name);
    if ($v instanceof Traversable) $v = iterator_to_array($v, false);
    if (is_object($v)) {
        $v = get_object_vars($v);
        if (!$v) return '{}';
    } elseif (!$v || array_keys($v) === range(0, count($v) - 1)) {
        return '[' . implode(',', array_map(function ($x) use ($depth) { return za_encode($x, $depth + 1); }, $v)) . ']';
    }
    $parts = [];
    foreach ($v as $k => $x) $parts[] = za_encode((string) $k) . ':' . za_encode($x, $depth + 1);
    return '{' . implode(',', $parts) . '}';
}

/** The callable named $name that $src defines, whatever its namespace: a function or a static method. */
function za_resolve(string $src, string $name)
{
    foreach (get_defined_functions()['user'] as $fn) {
        $r = new ReflectionFunction($fn);
        if (strcasecmp($r->getShortName(), $name) === 0 && realpath((string) $r->getFileName()) === $src) return $r;
    }
    foreach (get_declared_classes() as $class) {
        $c = new ReflectionClass($class);
        if ($c->getFileName() === false || realpath($c->getFileName()) !== $src || !$c->hasMethod($name)) continue;
        $m = $c->getMethod($name);
        if ($m->isStatic()) {
            if (PHP_VERSION_ID < 80100) $m->setAccessible(true);
            return $m;
        }
    }
    za_fail("'$name' is not a function or static method in $src");
}

(function (array $argv) {
    if (count($argv) < 6) za_fail('usage: record.php <run|bench> <source> <function> <cases> <out> [iterations]');
    [, $mode, $path, $name, $casesPath, $outPath] = $argv;
    $iters = (int) ($argv[6] ?? 1);
    $src = realpath($path);
    $raws = [];
    foreach (file($casesPath, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES) as $line) {
        $raws[] = json_decode($line, true, 512, JSON_BIGINT_AS_STRING)['args'];
    }
    chdir(dirname($src));
    ob_start(); // the source may print, or have text outside its PHP tags
    try {
        require $src;
    } catch (Throwable $e) {
        za_fail("cannot load $src: " . get_class($e) . ': ' . $e->getMessage());
    }
    ob_end_clean();
    $f = za_resolve($src, $name);
    // By-reference parameters are written through these references.
    $call = $f instanceof ReflectionMethod
        ? static function (array &$args) use ($f) { return $f->invokeArgs(null, za_refs($f, $args)); }
        : static function (array &$args) use ($f) { return $f->invokeArgs(za_refs($f, $args)); };

    if ($mode === 'run') {
        $effects = getenv('ZA_EFFECTS') === '1';
        $first = (int) getenv('ZA_START');
        file_put_contents(dirname($outPath) . '/runtime.txt', 'php ' . PHP_VERSION . "\n");
        $out = fopen($outPath, $first > 0 ? 'ab' : 'wb');
        if (!$out) za_fail("cannot write $outPath");
        foreach ($raws as $i => $raw) {
            if ($i < $first) continue;
            $args = za_decode($raw);
            $before = $effects ? za_encode($args) : '';
            ob_start();
            try {
                $rec = '{"ok":' . za_encode($call($args));
            } catch (Throwable $e) {
                $short = (new ReflectionClass($e))->getShortName();
                $rec = '{"err":' . za_encode($short) . ',"msg":' . za_encode(preg_replace('/ and defined in .*| called in .*/s', '', substr($e->getMessage(), 0, 200)));
            }
            $printed = '';
            while (ob_get_level() > 0) $printed = ob_get_clean() . $printed;
            if ($effects) {
                $after = za_encode($args);
                if ($after !== $before) $rec .= ',"mut":' . $after;
                if ($printed !== '') $rec .= ',"out":' . za_encode($printed);
            }
            fwrite($out, $rec . "}\n");
        }
        fclose($out);
    } elseif ($mode === 'bench') {
        // Call the function itself, not through reflection.
        $target = $f instanceof ReflectionMethod ? $f->getClosure() : $f->getClosure();
        $cases = array_map('za_decode', $raws);
        $sink = 0;
        $pass = static function () use (&$cases, &$sink, $target) {
            foreach ($cases as &$args) {
                try {
                    if ($target(...$args) !== null) $sink++;
                } catch (Throwable $e) {
                    $sink--;
                }
            }
        };
        ob_start(static function () { return ''; }, 1 << 16);
        $pass(); // untimed warm-up
        $t0 = hrtime(true);
        for ($i = 0; $i < $iters; $i++) $pass();
        $ns = hrtime(true) - $t0;
        ob_end_clean();
        file_put_contents($outPath, json_encode(['cases' => count($cases), 'iterations' => $iters, 'ns' => $ns, 'sink' => $sink]));
    } else {
        za_fail("unknown mode '$mode'");
    }
})($argv);

function za_refs(ReflectionFunctionAbstract $f, array &$args): array
{
    $out = [];
    foreach ($args as $i => &$a) {
        $p = $f->getParameters()[$i] ?? null;
        if ($p && $p->isPassedByReference()) $out[$i] = &$a; else $out[$i] = $a;
    }
    return $out;
}
