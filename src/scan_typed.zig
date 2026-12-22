//! Function scanners for languages with C-like, typed declarations: Rust,
//! Java, C, PHP, C#, Kotlin and Swift.
//!
//! One lexer, configured per language, skips comments and every string form
//! (raw, verbatim, text blocks, interpolation, heredocs), so braces inside
//! them never unbalance a scan. On top of it each language has a small walker
//! that finds the functions a recorder can call and reads their signatures.
//! Types map to a `ParamType` for input generation, and are kept as written in
//! `native` because the recorders of these languages need the exact type.

const std = @import("std");
const lang = @import("lang.zig");
const scan_js = @import("scan.zig");
const Allocator = std.mem.Allocator;
const Language = lang.Language;
const ParamType = lang.ParamType;
const Param = lang.Param;
const Function = lang.Function;

pub fn scan(a: Allocator, language: Language, src: []const u8) ![]Function {
    const toks = try lex(a, language, src);
    var s: Scanner = .{ .a = a, .l = language, .src = src, .toks = toks };
    switch (language) {
        .rust => try s.rust(),
        .java, .csharp => try s.classes(0, toks.len, false),
        .c => try s.c(),
        .php => try s.php(),
        .kotlin => try s.kotlin(),
        .swift => try s.swift(),
        else => unreachable,
    }
    return s.out.toOwnedSlice(a);
}

fn eq(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn oneOf(x: []const u8, list: []const []const u8) bool {
    for (list) |y| if (eq(x, y)) return true;
    return false;
}

// ================================================================== lexer

const Kind = enum { ident, number, string, punct };

const Tok = struct {
    kind: Kind,
    text: []const u8,
    line: u32,
    /// Byte offset in the source.
    pos: usize,

    fn is(t: Tok, text: []const u8) bool {
        return (t.kind == .punct or t.kind == .ident) and eq(t.text, text);
    }

    fn open(t: Tok) bool {
        return t.kind == .punct and t.text.len == 1 and std.mem.indexOfScalar(u8, "([{", t.text[0]) != null;
    }

    fn close(t: Tok) bool {
        return t.kind == .punct and t.text.len == 1 and std.mem.indexOfScalar(u8, ")]}", t.text[0]) != null;
    }
};

fn identStart(ch: u8) bool {
    return std.ascii.isAlphabetic(ch) or ch == '_' or ch >= 0x80;
}

fn identChar(ch: u8) bool {
    return identStart(ch) or std.ascii.isDigit(ch);
}

const Lexer = struct {
    l: Language,
    src: []const u8,
    i: usize = 0,

    fn at(x: *const Lexer, off: usize) u8 {
        return if (x.i + off < x.src.len) x.src[x.i + off] else 0;
    }

    fn rest(x: *const Lexer) []const u8 {
        return x.src[@min(x.i, x.src.len)..];
    }

    fn starts(x: *const Lexer, s: []const u8) bool {
        return std.mem.startsWith(u8, x.rest(), s);
    }

    fn skipLine(x: *Lexer) void {
        while (x.i < x.src.len and x.src[x.i] != '\n') x.i += 1;
    }

    fn skipBlockComment(x: *Lexer) void {
        const nests = x.l == .rust or x.l == .swift or x.l == .kotlin;
        var depth: usize = 0;
        while (x.i < x.src.len) {
            if (x.starts("/*") and (depth == 0 or nests)) {
                depth += 1;
                x.i += 2;
            } else if (x.starts("*/")) {
                depth -= 1;
                x.i += 2;
                if (depth == 0) return;
            } else x.i += 1;
        }
    }

    /// Skips to just past `delim`.
    fn skipPast(x: *Lexer, delim: []const u8, escapes: bool) void {
        while (x.i < x.src.len) {
            if (escapes and x.src[x.i] == '\\') {
                x.i += 2;
            } else if (x.starts(delim)) {
                x.i += delim.len;
                return;
            } else x.i += 1;
        }
        x.i = x.src.len;
    }

    /// Skips an interpolated expression, from its opening bracket to just
    /// past the matching one. Strings inside it are skipped as strings.
    fn skipInterpolation(x: *Lexer) void {
        var depth: usize = 0;
        while (x.i < x.src.len) {
            switch (x.src[x.i]) {
                '(', '{', '[' => {
                    depth += 1;
                    x.i += 1;
                },
                ')', '}', ']' => {
                    depth -|= 1;
                    x.i += 1;
                    if (depth == 0) return;
                },
                '"' => x.skipQuoted(false, false),
                '\n' => return, // malformed: let the outer string end
                else => x.i += 1,
            }
        }
    }

    /// Skips a double-quoted string starting at the quote.
    fn skipQuoted(x: *Lexer, verbatim: bool, interpolated: bool) void {
        const text_blocks = x.l == .java or x.l == .kotlin or x.l == .swift or x.l == .csharp;
        if (text_blocks and !verbatim and x.starts("\"\"\"")) {
            const from = x.i;
            while (x.at(0) == '"') x.i += 1;
            // C# raw strings may open with more than three quotes.
            const delim = if (x.l == .csharp) x.src[from..x.i] else blk: {
                x.i = from + 3;
                break :blk "\"\"\"";
            };
            x.skipPast(delim, x.l == .java or x.l == .swift);
            while (x.l == .kotlin and x.at(0) == '"') x.i += 1; // `a""""` ends in a quote
            return;
        }
        x.i += 1;
        const multiline = verbatim or x.l == .rust or x.l == .php;
        while (x.i < x.src.len) {
            const ch = x.src[x.i];
            if (ch == '"') {
                x.i += 1;
                if (verbatim and x.at(0) == '"') {
                    x.i += 1;
                    continue;
                }
                return;
            }
            if (ch == '\\' and !verbatim) {
                x.i += 1;
                if (x.l == .swift and x.at(0) == '(') x.skipInterpolation() else x.i += 1;
            } else if (ch == '$' and x.l == .kotlin and x.at(1) == '{') {
                x.i += 1;
                x.skipInterpolation();
            } else if (ch == '{' and interpolated) {
                if (x.at(1) == '{') x.i += 2 else x.skipInterpolation();
            } else if (ch == '\n' and !multiline) {
                return; // unterminated
            } else x.i += 1;
        }
        x.i = x.src.len;
    }

    /// Prefixed string literals: Rust `r#"…"#` and `b"…"`, C# `$@"…"`,
    /// Swift `#"…"#`, PHP `<<<ID`. Returns false when there is none here.
    fn skipPrefixed(x: *Lexer) bool {
        const from = x.i;
        switch (x.l) {
            .rust => {
                if (x.at(0) == 'b' or x.at(0) == 'c') x.i += 1;
                if (x.at(0) == 'r') {
                    x.i += 1;
                    const hashes = x.i;
                    while (x.at(0) == '#') x.i += 1;
                    if (x.at(0) == '"') {
                        const n = x.i - hashes;
                        x.i += 1;
                        while (x.i < x.src.len) {
                            if (x.src[x.i] == '"' and x.i + n < x.src.len and
                                std.mem.allEqual(u8, x.src[x.i + 1 .. x.i + 1 + n], '#'))
                            {
                                x.i += 1 + n;
                                return true;
                            }
                            x.i += 1;
                        }
                        return true;
                    }
                } else if (x.i > from and x.at(0) == '"') {
                    x.skipQuoted(false, false);
                    return true;
                } else if (x.i > from and x.at(0) == '\'') {
                    x.i += 1;
                    x.skipPast("'", true);
                    return true;
                }
            },
            .csharp => {
                var verbatim = false;
                var interpolated = false;
                while (x.at(0) == '@' or x.at(0) == '$') : (x.i += 1) {
                    if (x.at(0) == '@') verbatim = true else interpolated = true;
                }
                if (x.i > from and x.at(0) == '"') {
                    x.skipQuoted(verbatim, interpolated);
                    return true;
                }
            },
            .swift => {
                while (x.at(0) == '#') x.i += 1;
                if (x.i > from and x.at(0) == '"') {
                    const n = x.i - from;
                    var buf: [16]u8 = undefined;
                    if (n + 1 < buf.len) {
                        buf[0] = '"';
                        @memset(buf[1 .. n + 1], '#');
                        x.i += 1;
                        x.skipPast(buf[0 .. n + 1], false);
                        return true;
                    }
                }
            },
            .php => if (x.starts("<<<")) {
                x.i += 3;
                while (x.at(0) == ' ' or x.at(0) == '"' or x.at(0) == '\'') x.i += 1;
                const id_from = x.i;
                while (identChar(x.at(0))) x.i += 1;
                const id = x.src[id_from..x.i];
                if (id.len > 0) {
                    while (x.i < x.src.len) {
                        x.skipLine();
                        x.i = @min(x.i + 1, x.src.len);
                        while (x.at(0) == ' ' or x.at(0) == '\t') x.i += 1;
                        if (x.starts(id) and !identChar(x.at(id.len))) {
                            x.i += id.len;
                            return true;
                        }
                    }
                    return true;
                }
            },
            else => {},
        }
        x.i = from;
        return false;
    }
};

fn lex(a: Allocator, l: Language, src: []const u8) ![]Tok {
    var toks: std.ArrayList(Tok) = .empty;
    var x: Lexer = .{ .l = l, .src = src };
    var line: u32 = 1;
    var counted: usize = 0; // lines are counted up to here
    var line_start = true;
    if (std.mem.startsWith(u8, src, "\xEF\xBB\xBF")) x.i = 3;
    if (l == .php) x.i = if (std.mem.indexOf(u8, src, "<?php")) |p| p + 5 else src.len;
    while (x.i < src.len) {
        const ch = src[x.i];
        if (ch == '\n') line_start = true;
        if (std.ascii.isWhitespace(ch)) {
            x.i += 1;
            continue;
        }
        const first = line_start;
        line_start = false;
        if (x.starts("//")) {
            x.skipLine();
            continue;
        }
        if (x.starts("/*")) {
            x.skipBlockComment();
            continue;
        }
        if (ch == '#') {
            // PHP comments (but not #[attributes]) and preprocessor lines.
            if (l == .php and x.at(1) != '[') {
                x.skipLine();
                continue;
            }
            if (first and (l == .c or l == .csharp)) {
                x.skipLine();
                while (l == .c and x.i > 0 and x.i < src.len and
                    std.mem.endsWith(u8, std.mem.trimEnd(u8, src[0..x.i], "\r"), "\\"))
                {
                    x.i += 1;
                    x.skipLine();
                }
                continue;
            }
        }
        if (l == .php and x.starts("?>")) {
            x.i = std.mem.indexOfPos(u8, src, x.i, "<?") orelse src.len;
            x.i = @min(x.i + 2, src.len);
            if (x.starts("php")) x.i += 3;
            continue;
        }

        const start = x.i;
        line += @intCast(std.mem.count(u8, src[counted..start], "\n"));
        counted = start;
        var kind: Kind = .punct;
        var text: ?[]const u8 = null;
        if (x.skipPrefixed()) {
            kind = .string;
        } else if (ch == '"') {
            x.skipQuoted(false, false);
            kind = .string;
        } else if (ch == '\'') {
            if (l == .rust and x.at(1) != '\\') {
                // 'a' is a character, 'a without a closing quote a lifetime.
                const n = std.unicode.utf8ByteSequenceLength(x.at(1)) catch 1;
                if (x.at(1 + n) != '\'') {
                    x.i += 1;
                    while (identChar(x.at(0))) x.i += 1;
                    continue;
                }
            }
            x.i += 1;
            if (l == .php) x.skipPast("'", true) else {
                while (x.i < src.len and src[x.i] != '\'' and src[x.i] != '\n') : (x.i += 1) {
                    if (src[x.i] == '\\') x.i += 1;
                }
                x.i += 1;
            }
            kind = .string;
        } else if (ch == '`' and (l == .kotlin or l == .swift)) {
            x.i += 1;
            while (x.i < src.len and src[x.i] != '`' and src[x.i] != '\n') x.i += 1;
            text = src[start + 1 .. @min(x.i, src.len)];
            x.i += 1;
            kind = .ident;
        } else if (identStart(ch) or (ch == '$' and l == .php and identStart(x.at(1))) or
            (ch == '@' and l == .csharp and identStart(x.at(1))))
        {
            x.i += 1;
            while (identChar(x.at(0))) x.i += 1;
            if (ch == '@') text = src[start + 1 .. x.i];
            kind = .ident;
        } else if (std.ascii.isDigit(ch)) {
            while (identChar(x.at(0)) or (x.at(0) == '.' and std.ascii.isDigit(x.at(1)))) x.i += 1;
            kind = .number;
        } else {
            for ([_][]const u8{ "...", "->", "=>", "::", "==", "!=", "<=", "&&", "||", ".." }) |m| {
                if (x.starts(m)) {
                    x.i += m.len;
                    break;
                }
            } else x.i += 1;
        }
        x.i = @min(x.i, src.len);
        try toks.append(a, .{ .kind = kind, .text = text orelse src[start..x.i], .line = line, .pos = start });
    }
    return toks.toOwnedSlice(a);
}

/// Index of the token closing the bracket at `open`, or toks.len.
fn matchClose(toks: []const Tok, open: usize) usize {
    var depth: usize = 0;
    for (toks[open..], open..) |t, k| {
        if (t.open()) depth += 1;
        if (t.close()) {
            depth -|= 1;
            if (depth == 0) return k;
        }
    }
    return toks.len;
}

/// Just past a `<…>` group starting at `k`; `k` itself when there is none.
fn skipAngles(toks: []const Tok, k: usize) usize {
    if (k >= toks.len or !toks[k].is("<")) return k;
    var depth: usize = 0;
    for (toks[k..], k..) |t, j| {
        if (t.is("<")) depth += 1;
        if (t.is(">")) {
            depth -= 1;
            if (depth == 0) return j + 1;
        }
        if (t.is(";") or t.is("{")) break;
    }
    return k;
}

/// Splits on commas outside every kind of bracket.
fn split(a: Allocator, toks: []const Tok) ![]const []const Tok {
    var out: std.ArrayList([]const Tok) = .empty;
    var depth: usize = 0;
    var start: usize = 0;
    for (toks, 0..) |t, k| {
        if (t.open() or t.is("<")) depth += 1;
        if (t.close() or t.is(">")) depth -|= 1;
        if (depth == 0 and t.is(",")) {
            if (k > start) try out.append(a, toks[start..k]);
            start = k + 1;
        }
    }
    if (start < toks.len) try out.append(a, toks[start..]);
    return out.items;
}

fn indexOf(toks: []const Tok, text: []const u8) ?usize {
    var depth: usize = 0;
    for (toks, 0..) |t, k| {
        if (depth == 0 and t.is(text)) return k;
        if (t.open() or t.is("<")) depth += 1;
        if (t.close() or t.is(">")) depth -|= 1;
    }
    return null;
}

/// The source text of a type: no whitespace, except between words.
fn typeText(a: Allocator, toks: []const Tok) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (toks, 0..) |t, k| {
        if (k > 0 and t.kind != .punct and toks[k - 1].kind != .punct) try out.append(a, ' ');
        try out.appendSlice(a, t.text);
    }
    return out.toOwnedSlice(a);
}

// ================================================================== types

pub const Mapped = struct {
    type: ParamType = .any,
    optional: bool = false,
    min: ?i64 = null,
    max: ?i64 = null,
};

const Scalar = struct { []const u8, ParamType, ?i64, ?i64 };

fn intScalar(comptime name: []const u8, comptime T: type) Scalar {
    const info = @typeInfo(T).int;
    // JSON integers are exchanged as i64: wider bounds are left open.
    const lo: ?i64 = if (info.signedness == .unsigned) 0 else if (info.bits < 64) std.math.minInt(T) else null;
    const hi: ?i64 = if (info.bits < 63) std.math.maxInt(T) else null;
    return .{ name, .int, lo, hi };
}

fn plain(comptime name: []const u8, comptime t: ParamType) Scalar {
    return .{ name, t, null, null };
}

// Container-level constants: the calls that build them must run at compile
// time, or the tables would live on the stack of a returned function.
const rust_scalars = [_]Scalar{
    plain("f64", .number),
    plain("f32", .number),
    plain("bool", .bool),
    plain("char", .char),
    plain("str", .string),
    plain("String", .string),
    plain("Cow<str>", .string),
    plain("impl AsRef<str>", .string),
    plain("impl Into<String>", .string),
    intScalar("i8", i8),
    intScalar("i16", i16),
    intScalar("i32", i32),
    intScalar("i64", i64),
    intScalar("isize", i64),
    intScalar("i128", i64),
    intScalar("u8", u8),
    intScalar("u16", u16),
    intScalar("u32", u32),
    intScalar("u64", u64),
    intScalar("usize", u64),
    intScalar("u128", u64),
};

const java_scalars = [_]Scalar{
    plain("double", .number),
    plain("Double", .number),
    plain("float", .number),
    plain("Float", .number),
    plain("boolean", .bool),
    plain("Boolean", .bool),
    plain("char", .char),
    plain("Character", .char),
    plain("String", .string),
    plain("CharSequence", .string),
    intScalar("byte", i8),
    intScalar("Byte", i8),
    intScalar("short", i16),
    intScalar("Short", i16),
    intScalar("int", i32),
    intScalar("Integer", i32),
    intScalar("long", i64),
    intScalar("Long", i64),
};

const kotlin_scalars = [_]Scalar{
    plain("Double", .number),
    plain("Float", .number),
    plain("Boolean", .bool),
    plain("Char", .char),
    plain("String", .string),
    plain("CharSequence", .string),
    intScalar("Byte", i8),
    intScalar("Short", i16),
    intScalar("Int", i32),
    intScalar("Long", i64),
};

const csharp_scalars = [_]Scalar{
    plain("double", .number),
    plain("Double", .number),
    plain("float", .number),
    plain("Single", .number),
    plain("bool", .bool),
    plain("Boolean", .bool),
    plain("char", .char),
    plain("string", .string),
    plain("String", .string),
    intScalar("sbyte", i8),
    intScalar("byte", u8),
    intScalar("short", i16),
    intScalar("ushort", u16),
    intScalar("int", i32),
    intScalar("Int32", i32),
    intScalar("uint", u32),
    intScalar("long", i64),
    intScalar("Int64", i64),
    intScalar("ulong", u64),
};

const swift_scalars = [_]Scalar{
    plain("Double", .number),
    plain("Float", .number),
    plain("Bool", .bool),
    plain("Character", .char),
    plain("String", .string),
    intScalar("Int", i64),
    intScalar("Int8", i8),
    intScalar("Int16", i16),
    intScalar("Int32", i32),
    intScalar("Int64", i64),
    intScalar("UInt", u64),
    intScalar("UInt8", u8),
    intScalar("UInt16", u16),
    intScalar("UInt32", u32),
    intScalar("UInt64", u64),
};

const php_scalars = [_]Scalar{
    plain("float", .number),
    plain("int", .int),
    plain("string", .string),
    plain("bool", .bool),
    plain("int|float", .number),
    plain("float|int", .number),
};

fn scalars(l: Language) []const Scalar {
    return switch (l) {
        .rust => &rust_scalars,
        .java => &java_scalars,
        .kotlin => &kotlin_scalars,
        .csharp => &csharp_scalars,
        .swift => &swift_scalars,
        .php => &php_scalars,
        else => &.{},
    };
}

/// Generic names whose single type argument is an element type.
fn listNames(l: Language) []const []const u8 {
    return switch (l) {
        .rust => &.{ "Vec", "Box" },
        .java => &.{ "List", "ArrayList", "Collection", "Iterable" },
        .kotlin => &.{ "List", "MutableList", "Collection", "Iterable", "Array" },
        .csharp => &.{ "List", "IList", "IEnumerable", "ICollection", "IReadOnlyList", "IReadOnlyCollection" },
        .swift => &.{"Array"},
        .php => &.{ "list", "array" },
        else => &.{},
    };
}

fn arrayOf(e: Mapped) Mapped {
    return .{
        .type = switch (e.type) {
            .number => .number_array,
            .int => .int_array,
            .string => .string_array,
            else => .any,
        },
        .min = e.min,
        .max = e.max,
    };
}

/// Maps a type as written (see `typeText`) to what the generator can make.
pub fn mapType(l: Language, text: []const u8) Mapped {
    var t = std.mem.trim(u8, text, " ");
    if (l == .rust) {
        while (std.mem.startsWith(u8, t, "&")) t = t[1..];
        if (std.mem.startsWith(u8, t, "mut ") or std.mem.startsWith(u8, t, "mut[")) t = std.mem.trimStart(u8, t[3..], " ");
    }
    if (l == .swift and std.mem.startsWith(u8, t, "inout")) t = std.mem.trimStart(u8, t["inout".len..], " ");
    if (l == .csharp and std.mem.startsWith(u8, t, "params ")) t = t["params ".len..];
    if (l == .kotlin and std.mem.startsWith(u8, t, "vararg ")) return arrayOf(mapType(l, t["vararg ".len..]));

    // Nullable forms.
    for ([_][]const u8{ "Option<", "Optional<" }) |p| {
        if ((l == .rust or l == .swift) and std.mem.startsWith(u8, t, p) and std.mem.endsWith(u8, t, ">")) {
            var m = mapType(l, t[p.len .. t.len - 1]);
            m.optional = true;
            return m;
        }
    }
    if (l != .rust and std.mem.endsWith(u8, t, "?")) {
        var m = mapType(l, t[0 .. t.len - 1]);
        m.optional = true;
        return m;
    }
    if (l == .php) {
        const inner: ?[]const u8 = if (std.mem.startsWith(u8, t, "?")) t[1..] else if (std.mem.startsWith(u8, t, "null|")) t[5..] else if (std.mem.endsWith(u8, t, "|null")) t[0 .. t.len - 5] else null;
        if (inner) |x| {
            var m = mapType(l, x);
            m.optional = true;
            return m;
        }
    }

    for (scalars(l)) |s| if (eq(t, s[0])) return .{ .type = s[1], .min = s[2], .max = s[3] };

    if (l == .rust or l == .swift) {
        if (t.len > 2 and t[0] == '[' and matchesWhole(t)) return arrayOf(mapType(l, t[1 .. t.len - 1]));
    } else {
        if (std.mem.endsWith(u8, t, "[]")) return arrayOf(mapType(l, t[0 .. t.len - 2]));
        if (l == .java and std.mem.endsWith(u8, t, "...")) return arrayOf(mapType(l, t[0 .. t.len - 3]));
    }
    if (l == .kotlin and std.mem.endsWith(u8, t, "Array")) return arrayOf(mapType(l, t[0 .. t.len - "Array".len]));
    for (listNames(l)) |name| {
        if (!std.mem.startsWith(u8, t, name) or t.len < name.len + 3 or t[name.len] != '<' or t[t.len - 1] != '>') continue;
        var inner = t[name.len + 1 .. t.len - 1];
        if (l == .php and std.mem.startsWith(u8, inner, "int,")) inner = std.mem.trim(u8, inner[4..], " ");
        const e = mapType(l, inner);
        if (l == .rust and eq(name, "Box")) return e;
        return arrayOf(e);
    }
    return .{};
}

/// `Vec<f64>,E>` -> `Vec<f64>`.
fn firstArgument(t: []const u8) []const u8 {
    var depth: usize = 0;
    for (t, 0..) |ch, i| switch (ch) {
        '<', '[', '(' => depth += 1,
        '>', ']', ')' => if (depth == 0) return t[0..i] else {
            depth -= 1;
        },
        ',' => if (depth == 0) return t[0..i],
        else => {},
    };
    return t;
}

/// True for `[T]`, false for `[T;4]` and `[K:V]`.
fn matchesWhole(t: []const u8) bool {
    var depth: usize = 0;
    for (t, 0..) |ch, i| {
        if (ch == '[' or ch == '<') depth += 1;
        if (ch == ']' or ch == '>') depth -|= 1;
        if (depth == 0 and i + 1 < t.len) return false;
        if (depth == 1 and (ch == ';' or ch == ':')) return false;
    }
    return true;
}

fn literal(t: Tok) ?ParamType {
    return switch (t.kind) {
        .number => if (std.mem.indexOfScalar(u8, t.text, '.') != null) .number else .int,
        .string => .string,
        .ident => if (t.is("true") or t.is("false")) .bool else null,
        .punct => null,
    };
}

fn paramOf(l: Language, name: []const u8, native: []const u8) Param {
    const m = mapType(l, native);
    return .{ .name = name, .type = m.type, .optional = m.optional, .native = native, .min = m.min, .max = m.max };
}

// =============================================================== scanners

const Scanner = struct {
    a: Allocator,
    l: Language,
    src: []const u8,
    toks: []const Tok,
    out: std.ArrayList(Function) = .empty,

    fn tok(s: *const Scanner, k: usize) Tok {
        return if (k < s.toks.len) s.toks[k] else .{ .kind = .punct, .text = "", .line = 0, .pos = s.src.len };
    }

    fn returns(s: *Scanner, f: *Function, type_toks: []const Tok) !void {
        if (type_toks.len == 0) return;
        const native = try typeText(s.a, type_toks);
        f.returns_native = native;
        // An `Err` is recorded as a thrown error, so a unit returns the `Ok` type.
        const ok_type = if (s.l == .rust and std.mem.startsWith(u8, native, "Result<")) firstArgument(native["Result<".len..]) else native;
        const m = mapType(s.l, ok_type);
        // A nullable result needs an optional in Zig: leave it to the author.
        if (m.type != .any and !m.optional) f.returns = m.type;
    }

    fn note(s: *Scanner, f: *Function, comptime fmt: []const u8, args: anytype) !void {
        if (f.unsupported == null) f.unsupported = try std.fmt.allocPrint(s.a, fmt, args);
    }

    /// Modifiers and annotations directly before token `k`, for languages
    /// without statement terminators.
    fn modifiers(s: *Scanner, k: usize, known: []const []const u8) []const Tok {
        var from = k;
        while (from > 0) {
            const t = s.toks[from - 1];
            if (t.kind == .ident and (oneOf(t.text, known) or (from >= 2 and s.toks[from - 2].is("@")))) {
                from -= 1;
            } else if (t.is("@")) {
                from -= 1;
            } else break;
        }
        return s.toks[from..k];
    }

    // ------------------------------------------------------------- Rust

    fn rust(s: *Scanner) !void {
        var public = false;
        var is_async = false;
        var k: usize = 0;
        while (k < s.toks.len) {
            const t = s.toks[k];
            if (t.is("pub")) {
                public = !s.tok(k + 1).is("(");
                k = if (public) k + 1 else matchClose(s.toks, k + 1) + 1;
                continue;
            }
            if (t.is("async")) is_async = true;
            if (t.is("fn") and s.tok(k + 1).kind == .ident) {
                const name = s.toks[k + 1];
                var j = k + 2;
                const generic = s.tok(j).is("<");
                const generics_from = j;
                j = skipAngles(s.toks, j);
                const generics = s.toks[generics_from..j];
                if (!s.tok(j).is("(")) {
                    k += 2;
                    continue;
                }
                const close = matchClose(s.toks, j);
                var f: Function = .{ .name = name.text, .params = &.{}, .line = name.line, .exported = public, .is_async = is_async };
                var params: std.ArrayList(Param) = .empty;
                for (try split(s.a, s.toks[j + 1 .. @min(close, s.toks.len)])) |seg_in| {
                    var seg = seg_in;
                    while (seg.len > 0 and (seg[0].is("mut") or seg[0].is("#"))) seg = if (seg[0].is("#")) seg[@min(matchClose(seg, 1) + 1, seg.len)..] else seg[1..];
                    const colon = indexOf(seg, ":") orelse continue;
                    const pname = if (colon == 1 and seg[0].kind == .ident) seg[0].text else try std.fmt.allocPrint(s.a, "arg{d}", .{params.items.len});
                    try params.append(s.a, paramOf(.rust, pname, try typeText(s.a, seg[colon + 1 ..])));
                }
                f.params = params.items;
                var end = close + 1;
                const has_return = s.tok(end).is("->");
                const ret_from = end + 1;
                while (end < s.toks.len and !s.toks[end].is("{") and !s.toks[end].is(";") and !s.toks[end].is("where")) {
                    end = if (s.toks[end].open()) matchClose(s.toks, end) + 1 else end + 1;
                }
                if (has_return and end > ret_from) try s.returns(&f, s.toks[ret_from..@min(end, s.toks.len)]);
                if (is_async) try s.note(&f, "async Rust functions need an executor; wrap it in a synchronous function", .{});
                // Lifetimes are dropped by the lexer, so `<'a>` is empty here.
                if (generic and generics.len > 2) {
                    for (generics) |g| if (g.kind == .ident) {
                        try s.note(&f, "generic Rust functions need concrete types; wrap it in a function without type parameters", .{});
                        break;
                    };
                }
                if (!eq(f.name, "main")) try s.out.append(s.a, f);
                while (end < s.toks.len and !s.toks[end].is("{") and !s.toks[end].is(";")) end += 1;
                k = end;
                continue;
            }
            if (t.open()) k = matchClose(s.toks, k);
            if (t.is("{") or t.is(";")) {
                public = false;
                is_async = false;
            }
            k += 1;
        }
    }

    // -------------------------------------------------------- Java, C#

    const type_keywords = [_][]const u8{ "class", "interface", "enum", "record", "struct" };
    const member_modifiers = [_][]const u8{
        "public",   "private",  "protected", "internal", "static",  "final",   "synchronized", "strictfp", "native",
        "abstract", "async",    "unsafe",    "extern",   "partial", "virtual", "override",     "sealed",   "new",
        "default",  "readonly",
    };

    /// Walks the declarations in toks[lo..hi]: namespaces and top-level types
    /// are entered, and the static methods of those types collected.
    fn classes(s: *Scanner, lo: usize, hi: usize, in_type: bool) !void {
        var k = lo;
        var start = lo; // first token of the current declaration
        var in_interface = false;
        while (k < hi) {
            const t = s.toks[k];
            if (t.is("@") and s.l == .java and s.tok(k + 1).kind == .ident and !s.tok(k + 1).is("interface")) {
                k += 2;
                while (s.tok(k).is(".")) k += 2;
                if (s.tok(k).is("(")) k = matchClose(s.toks, k) + 1;
                start = k;
                continue;
            }
            if (t.is("[") and k == start) { // a C# attribute
                k = matchClose(s.toks, k) + 1;
                start = k;
                continue;
            }
            if (t.is(";") or t.is("}")) {
                k += 1;
                start = k;
                continue;
            }
            if (t.is("=")) { // a field initializer
                while (k < hi and !s.toks[k].is(";")) k = if (s.toks[k].open()) matchClose(s.toks, k) + 1 else k + 1;
                continue;
            }
            if (t.is("=>") and s.l == .csharp) {
                if (in_type) try s.method(s.toks[start..k], in_interface);
                while (k < hi and !s.toks[k].is(";")) k = if (s.toks[k].open()) matchClose(s.toks, k) + 1 else k + 1;
                continue;
            }
            if (t.is("{")) {
                const end = @min(matchClose(s.toks, k), hi);
                const decl = s.toks[start..k];
                var is_namespace = false;
                var is_type = false;
                for (decl, 0..) |d, i| {
                    if (d.is("(") or d.is("where") or d.is(":")) break;
                    if (d.is("namespace") and i == 0) is_namespace = true;
                    // `record` is contextual: a type only before a name.
                    if (d.kind == .ident and oneOf(d.text, &type_keywords) and i + 1 < decl.len and decl[i + 1].kind == .ident) is_type = true;
                }
                if (is_namespace or (is_type and !in_type)) {
                    try s.classes(k + 1, end, is_type);
                } else if (in_type and !is_type) try s.method(decl, in_interface);
                k = end + 1;
                start = k;
                continue;
            }
            in_interface = false;
            k = if (t.open()) matchClose(s.toks, k) + 1 else k + 1;
        }
    }

    /// Adds the static method declared by `decl` (everything before its body).
    fn method(s: *Scanner, decl: []const Tok, in_interface: bool) !void {
        var open: usize = 0;
        while (open < decl.len and !decl[open].is("(")) open += 1;
        if (open == decl.len) return;
        var name_at = open;
        if (name_at > 0 and decl[name_at - 1].is(">")) { // C#: Name<T>(
            var depth: usize = 0;
            while (name_at > 0) {
                name_at -= 1;
                if (decl[name_at].is(">")) depth += 1;
                if (decl[name_at].is("<")) depth -= 1;
                if (depth == 0) break;
            }
        }
        if (name_at == 0 or decl[name_at - 1].kind != .ident) return;
        name_at -= 1;
        const name = decl[name_at];
        var ret = decl[0..name_at];
        var is_static = false;
        var public = in_interface;
        var private = false;
        var is_async = false;
        while (ret.len > 0 and ret[0].kind == .ident and oneOf(ret[0].text, &member_modifiers)) : (ret = ret[1..]) {
            if (ret[0].is("static")) is_static = true;
            if (ret[0].is("public") or ret[0].is("internal")) public = true;
            if (ret[0].is("private")) private = true;
            if (ret[0].is("async")) is_async = true;
        }
        const generic = (ret.len > 0 and ret[0].is("<")) or decl[open - 1].is(">");
        ret = ret[skipAngles(ret, 0)..];
        if (!is_static or ret.len == 0 or name.is("main") or name.is("Main")) return;

        var f: Function = .{
            .name = name.text,
            .params = &.{},
            .line = name.line,
            // Java methods are package-visible by default, C# ones private.
            .exported = if (s.l == .java) !private else public,
            .is_async = is_async,
        };
        var params: std.ArrayList(Param) = .empty;
        const close = matchClose(decl, open);
        for (try split(s.a, decl[open + 1 .. @min(close, decl.len)])) |seg_in| {
            var seg = seg_in;
            if (indexOf(seg, "=")) |e| seg = seg[0..e];
            // Annotations, attributes and modifiers.
            while (seg.len > 0) {
                if (seg[0].is("@")) {
                    seg = seg[@min(2, seg.len)..];
                    if (seg.len > 0 and seg[0].is("(")) seg = seg[@min(matchClose(seg, 0) + 1, seg.len)..];
                } else if (seg[0].is("[")) {
                    seg = seg[@min(matchClose(seg, 0) + 1, seg.len)..];
                } else if (seg[0].is("final") or seg[0].is("this") or seg[0].is("scoped")) {
                    seg = seg[1..];
                } else break;
            }
            if (seg.len < 2) continue;
            if (s.l == .csharp and (seg[0].is("ref") or seg[0].is("out") or seg[0].is("in")))
                try s.note(&f, "`{s}` parameters cannot be recorded; wrap it in a method that returns the value", .{seg[0].text});
            // `int xs[]` puts the brackets after the name.
            var name_end = seg.len;
            while (name_end >= 3 and seg[name_end - 1].is("]") and seg[name_end - 2].is("[")) name_end -= 2;
            if (seg[name_end - 1].kind != .ident) continue;
            var native = try typeText(s.a, seg[0 .. name_end - 1]);
            for (0..(seg.len - name_end) / 2) |_| native = try std.mem.concat(s.a, u8, &.{ native, "[]" });
            if (s.l == .csharp and (std.mem.startsWith(u8, native, "Span<") or std.mem.startsWith(u8, native, "ReadOnlySpan<")))
                try s.note(&f, "span parameters cannot be passed by reflection; wrap it in a method that takes an array", .{});
            try params.append(s.a, paramOf(s.l, seg[name_end - 1].text, native));
        }
        f.params = params.items;
        if (generic and s.l == .csharp) try s.note(&f, "generic C# methods need concrete types; wrap it in a method without type parameters", .{});
        try s.returns(&f, ret);
        if (s.l == .csharp) for ([_][]const u8{ "Task<", "ValueTask<" }) |p| {
            const r = f.returns_native.?;
            if (!std.mem.startsWith(u8, r, p)) continue;
            f.is_async = true;
            const m = mapType(.csharp, r[p.len .. r.len - 1]);
            if (m.type != .any and !m.optional) f.returns = m.type;
        };
        try s.out.append(s.a, f);
    }

    // ---------------------------------------------------------------- C

    fn c(s: *Scanner) !void {
        var k: usize = 0;
        var start: usize = 0;
        while (k < s.toks.len) {
            const t = s.toks[k];
            if (t.is(";")) {
                k += 1;
                start = k;
                continue;
            }
            if (t.is("(")) {
                const close = matchClose(s.toks, k);
                if (k > start and s.toks[k - 1].kind == .ident and !std.mem.startsWith(u8, s.toks[k - 1].text, "__") and s.tok(close + 1).is("{")) {
                    try s.cFunction(s.toks[start .. k - 1], s.toks[k - 1], s.toks[k + 1 .. close]);
                }
                k = close + 1;
                continue;
            }
            if (t.open()) {
                k = matchClose(s.toks, k) + 1;
                // A function body or `struct x {…}`; `= {…}` continues to `;`.
                if (t.is("{") and !s.tok(k).is(";") and !s.tok(k).is(",")) start = k;
                continue;
            }
            k += 1;
        }
    }

    const CType = struct { base: []const u8, stars: usize, is_const: bool };

    /// Canonical C type: `unsigned long int` and `long unsigned` are one.
    fn cType(s: *Scanner, toks: []const Tok) !CType {
        var stars: usize = 0;
        var is_const = false;
        var longs: usize = 0;
        var unsigned = false;
        var signed = false;
        var short = false;
        var word: ?[]const u8 = null;
        var tag: []const u8 = "";
        for (toks) |t| {
            if (t.is("*")) {
                stars += 1;
            } else if (t.is("const")) {
                if (stars == 0) is_const = true;
            } else if (t.kind != .ident or oneOf(t.text, &.{ "static", "inline", "extern", "restrict", "volatile", "register", "__inline", "__restrict", "_Noreturn" })) {
                continue;
            } else if (t.is("struct") or t.is("union") or t.is("enum")) {
                tag = t.text;
            } else if (t.is("long")) {
                longs += 1;
            } else if (t.is("unsigned")) {
                unsigned = true;
            } else if (t.is("signed")) {
                signed = true;
            } else if (t.is("short")) {
                short = true;
            } else word = t.text;
        }
        const w = word orelse "int";
        const base: []const u8 = if (tag.len > 0)
            try std.fmt.allocPrint(s.a, "{s} {s}", .{ tag, w })
        else if (eq(w, "int") and (longs > 0 or short))
            try std.fmt.allocPrint(s.a, "{s}{s}", .{ if (unsigned) "unsigned " else "", if (short) "short" else if (longs > 1) "long long" else "long" })
        else if (eq(w, "char") and signed)
            "signed char"
        else if (unsigned)
            try std.fmt.allocPrint(s.a, "unsigned {s}", .{w})
        else if (longs > 0)
            try std.fmt.allocPrint(s.a, "long {s}", .{w})
        else
            w;
        return .{ .base = base, .stars = stars, .is_const = is_const };
    }

    const c_scalars = [_]Scalar{
        plain("double", .number),
        plain("float", .number),
        plain("long double", .number),
        plain("bool", .bool),
        plain("_Bool", .bool),
        // A `char` holds a character: stay in ASCII.
        .{ "char", .int, 0, 127 },
        intScalar("signed char", i8),
        intScalar("unsigned char", u8),
        intScalar("short", i16),
        intScalar("unsigned short", u16),
        intScalar("int", i32),
        intScalar("unsigned int", u32),
        // `long` is 32 bits on Windows and 64 elsewhere: record what fits both.
        intScalar("long", i32),
        intScalar("unsigned long", u32),
        intScalar("long long", i64),
        intScalar("unsigned long long", u64),
        intScalar("int8_t", i8),
        intScalar("uint8_t", u8),
        intScalar("int16_t", i16),
        intScalar("uint16_t", u16),
        intScalar("int32_t", i32),
        intScalar("uint32_t", u32),
        intScalar("int64_t", i64),
        intScalar("uint64_t", u64),
        intScalar("size_t", u64),
        intScalar("ssize_t", i64),
        intScalar("ptrdiff_t", i64),
    };

    fn cScalar(base: []const u8) Mapped {
        for (c_scalars) |x| if (eq(x[0], base)) return .{ .type = x[1], .min = x[2], .max = x[3] };
        return .{};
    }

    /// Names that say "the length of the pointer before me".
    fn lengthName(name: []const u8, pointer: []const u8) bool {
        var buf: [64]u8 = undefined;
        if (name.len > buf.len) return false;
        if (name.len == pointer.len + 1 and name[0] == 'n' and eq(name[1..], pointer)) return true; // xs, nxs
        const n = std.ascii.lowerString(&buf, name);
        if (eq(n, "n") or eq(n, "num")) return true;
        for ([_][]const u8{ "len", "length", "count", "size", "_n" }) |w| if (std.mem.endsWith(u8, n, w)) return true;
        return std.mem.startsWith(u8, n, "n_") or std.mem.startsWith(u8, n, "num_");
    }

    fn cFunction(s: *Scanner, before: []const Tok, name: Tok, param_toks: []const Tok) !void {
        if (name.is("main") or before.len == 0) return;
        var f: Function = .{ .name = name.text, .params = &.{}, .line = name.line };
        for (before) |t| if (t.is("static")) {
            f.exported = false;
        };
        const ret = try s.cType(before);
        f.returns_native = try std.fmt.allocPrint(s.a, "{s}{s}", .{ ret.base, "****"[0..@min(ret.stars, 4)] });
        if (ret.stars == 0) {
            const m = cScalar(ret.base);
            if (m.type != .any) f.returns = m.type;
        } else if (ret.stars == 1 and eq(ret.base, "char")) {
            f.returns = .string;
        } else try s.note(&f, "it returns a pointer whose length is unknown; wrap it in a function that returns a number or a string", .{});

        const Raw = struct { name: []const u8, type: CType };
        var raws: std.ArrayList(Raw) = .empty;
        for (try split(s.a, param_toks)) |seg_in| {
            var seg = seg_in;
            if (seg.len == 1 and seg[0].is("void")) continue;
            if (seg[0].is("...")) {
                f.variadic = true;
                continue;
            }
            var decayed = false;
            for (seg, 0..) |t, i| {
                if (t.is("(")) try s.note(&f, "function pointer parameters cannot be recorded; wrap it in a function without them", .{});
                if (t.is("[")) {
                    decayed = true;
                    seg = seg[0..i];
                    break;
                }
            }
            if (seg.len < 2 or seg[seg.len - 1].kind != .ident) continue;
            var ty = try s.cType(seg[0 .. seg.len - 1]);
            if (decayed) ty.stars += 1;
            try raws.append(s.a, .{ .name = seg[seg.len - 1].text, .type = ty });
        }

        var params: std.ArrayList(Param) = .empty;
        var i: usize = 0;
        while (i < raws.items.len) : (i += 1) {
            const r = raws.items[i];
            const is_const = if (r.type.is_const) "const " else "";
            const stars = "****"[0..@min(r.type.stars, 4)];
            var p: Param = .{ .name = r.name, .native = try std.fmt.allocPrint(s.a, "{s}{s}{s}", .{ is_const, r.type.base, stars }) };
            if (r.type.stars == 0) {
                const m = cScalar(r.type.base);
                p.type = m.type;
                p.min = m.min;
                p.max = m.max;
                try params.append(s.a, p);
                continue;
            }
            const is_char = eq(r.type.base, "char");
            const elem = cScalar(r.type.base);
            // A pointer and the length after it are one array argument.
            const next = if (i + 1 < raws.items.len) raws.items[i + 1] else null;
            const has_length = if (next) |n| n.type.stars == 0 and cScalar(n.type.base).type == .int and lengthName(n.name, r.name) else false;
            if (r.type.stars == 1 and is_char) {
                p.type = .string;
            } else if (has_length and r.type.stars == 2 and is_char) {
                p.type = .string_array;
            } else if (has_length and r.type.stars == 1 and (elem.type == .number or elem.type == .int)) {
                const m = arrayOf(elem);
                p.type = m.type;
                p.min = m.min;
                p.max = m.max;
            } else try s.note(&f, "pointer parameter `{s}` has no length parameter right after it (like `const double *xs, size_t n`); wrap it in a function that does", .{r.name});
            if (has_length and p.type != .any) {
                p.native = try std.fmt.allocPrint(s.a, "{s},{s}", .{ p.native.?, next.?.type.base });
                i += 1;
            }
            try params.append(s.a, p);
        }
        f.params = params.items;
        try s.out.append(s.a, f);
    }

    // -------------------------------------------------------------- PHP

    fn php(s: *Scanner) !void {
        var k: usize = 0;
        while (k < s.toks.len) {
            const t = s.toks[k];
            const after_scope = k > 0 and (s.toks[k - 1].is("::") or s.toks[k - 1].is("->"));
            if (!after_scope and (t.is("class") or t.is("trait") or t.is("interface") or t.is("enum")) and s.tok(k + 1).kind == .ident) {
                while (k < s.toks.len and !s.toks[k].is("{")) k += 1;
                const end = matchClose(s.toks, k);
                // Static methods are callable without an object.
                if (t.is("class")) {
                    var j = k + 1;
                    while (j < end) {
                        if (s.toks[j].is("function")) {
                            const mods = s.modifiers(j, &.{ "public", "private", "protected", "static", "final", "abstract" });
                            j = try s.phpFunction(j, mods, true);
                        } else j = if (s.toks[j].open()) matchClose(s.toks, j) + 1 else j + 1;
                    }
                }
                k = end + 1;
                continue;
            }
            k = if (t.is("function") and !after_scope) try s.phpFunction(k, &.{}, false) else k + 1;
        }
    }

    fn phpFunction(s: *Scanner, k: usize, mods: []const Tok, member: bool) !usize {
        var j = k + 1;
        if (s.tok(j).is("&")) j += 1;
        const name = s.tok(j);
        if (name.kind != .ident or !s.tok(j + 1).is("(")) return k + 1;
        const close = matchClose(s.toks, j + 1);
        var end = @min(close + 1, s.toks.len);
        const ret_from = end + 1;
        while (end < s.toks.len and !s.toks[end].is("{") and !s.toks[end].is(";")) end += 1;
        const body_end = if (s.tok(end).is("{")) @min(matchClose(s.toks, end), s.toks.len) else end;
        const body = s.toks[end..body_end];
        var f: Function = .{ .name = name.text, .params = &.{}, .line = name.line };
        var is_static = false;
        for (mods) |m| {
            if (m.is("static")) is_static = true;
            if (m.is("private") or m.is("protected")) f.exported = false;
        }
        // The doc comment is the text between the previous token and this one.
        const first = k - mods.len;
        const doc = s.src[if (first > 0) s.toks[first - 1].pos else 0..s.toks[first].pos];
        var params: std.ArrayList(Param) = .empty;
        for (try split(s.a, s.toks[j + 2 .. @min(close, s.toks.len)])) |seg_in| {
            var seg = seg_in;
            while (seg.len > 1 and seg[0].is("#")) seg = seg[@min(matchClose(seg, 1) + 1, seg.len)..];
            const at = for (seg, 0..) |t, i| {
                if (t.kind == .ident and t.text[0] == '$') break i;
            } else continue;
            var type_end = at;
            if (type_end > 0 and seg[type_end - 1].is("...")) {
                f.variadic = true;
                continue;
            }
            if (type_end > 0 and seg[type_end - 1].is("&")) type_end -= 1;
            const pname = seg[at].text[1..];
            const default: ?Tok = if (at + 2 < seg.len and seg[at + 1].is("=")) seg[at + 2] else null;
            var p: Param = .{ .name = pname };
            const declared = try typeText(s.a, seg[0..type_end]);
            var m = mapType(.php, declared);
            const vague = declared.len == 0 or std.mem.indexOf(u8, declared, "array") != null or eq(declared, "mixed") or eq(declared, "iterable");
            if (m.type == .any and vague) {
                const nullable = m.optional;
                if (phpDocType(doc, seg[at].text)) |documented| m = mapType(.php, documented);
                m.optional = m.optional or nullable;
            }
            if (m.type == .any and declared.len == 0) {
                if (default) |d| if (literal(d)) |lt| {
                    m.type = lt;
                };
                if (m.type == .any) m.type = phpUsage(seg[at].text, body);
            } else if (m.type == .any and std.mem.indexOf(u8, declared, "array") != null) {
                const guess = scan_js.nameHeuristic(pname);
                if (guess == .number_array or guess == .string_array) m.type = guess;
            }
            if (default) |d| if (std.ascii.eqlIgnoreCase(d.text, "null")) {
                m.optional = true;
            };
            p.type = m.type;
            p.optional = m.optional;
            try params.append(s.a, p);
        }
        f.params = params.items;
        if (s.tok(close + 1).is(":") and end > ret_from) {
            const m = mapType(.php, try typeText(s.a, s.toks[ret_from..end]));
            if (m.type != .any and !m.optional) f.returns = m.type;
        }
        if (!member or is_static) try s.out.append(s.a, f);
        return @max(body_end, k + 1);
    }

    // ----------------------------------------------------------- Kotlin

    fn kotlin(s: *Scanner) !void {
        const known = [_][]const u8{ "public", "private", "internal", "suspend", "inline", "tailrec", "infix", "operator", "external", "actual", "expect" };
        var k: usize = 0;
        while (k < s.toks.len) {
            const t = s.toks[k];
            if (!t.is("fun") or (k > 0 and s.toks[k - 1].is("."))) {
                k = if (t.open()) matchClose(s.toks, k) + 1 else k + 1;
                continue;
            }
            const mods = s.modifiers(k, &known);
            const from = skipAngles(s.toks, k + 1);
            const generic = from != k + 1;
            var open = from;
            while (open < s.toks.len and !s.toks[open].is("(") and !s.toks[open].is("{") and !s.toks[open].is("=")) open += 1;
            if (!s.tok(open).is("(") or open == from or s.toks[open - 1].kind != .ident) {
                k += 1;
                continue;
            }
            const name = s.toks[open - 1];
            const close = matchClose(s.toks, open);
            var f: Function = .{ .name = name.text, .params = &.{}, .line = name.line };
            for (mods) |m| {
                if (m.is("private")) f.exported = false;
                if (m.is("suspend")) f.is_async = true;
            }
            var params: std.ArrayList(Param) = .empty;
            // `fun String.slug()` compiles to a method taking the receiver first.
            if (open - 1 > from + 1) try params.append(s.a, paramOf(.kotlin, "receiver", try typeText(s.a, s.toks[from .. open - 2])));
            for (try split(s.a, s.toks[open + 1 .. @min(close, s.toks.len)])) |seg_in| {
                var seg = seg_in;
                if (indexOf(seg, "=")) |e| seg = seg[0..e];
                const colon = indexOf(seg, ":") orelse continue;
                if (colon == 0) continue;
                const vararg = seg[0].is("vararg");
                const ty = try typeText(s.a, seg[colon + 1 ..]);
                try params.append(s.a, paramOf(.kotlin, seg[colon - 1].text, if (vararg) try std.fmt.allocPrint(s.a, "vararg {s}", .{ty}) else ty));
            }
            f.params = params.items;
            for (f.params) |p| {
                const bare = std.mem.trimEnd(u8, p.native.?, "?");
                if (oneOf(bare, &.{ "UByte", "UShort", "UInt", "ULong" }))
                    try s.note(&f, "Kotlin mangles the names of functions with unsigned parameters; wrap it in a function that takes Int or Long", .{});
            }
            if (f.is_async) try s.note(&f, "suspend functions need a coroutine; wrap it in a function that calls runBlocking", .{});
            if (generic) for (mods) |m| if (m.is("inline")) {
                try s.note(&f, "inline generic functions may not exist at run time; wrap it in a plain function", .{});
            };
            k = close + 1;
            if (s.tok(k).is(":")) {
                const ret_from = k + 1;
                k += 1;
                while (k < s.toks.len and !s.toks[k].is("{") and !s.toks[k].is("=") and (k == ret_from or s.toks[k].line == s.toks[k - 1].line)) {
                    k = if (s.toks[k].open()) matchClose(s.toks, k) + 1 else k + 1;
                }
                try s.returns(&f, s.toks[ret_from..@min(k, s.toks.len)]);
            }
            if (!name.is("main")) try s.out.append(s.a, f);
        }
    }

    // ------------------------------------------------------------ Swift

    fn swift(s: *Scanner) !void {
        const known = [_][]const u8{ "public", "private", "fileprivate", "internal", "open", "package", "nonisolated" };
        var k: usize = 0;
        while (k < s.toks.len) {
            const t = s.toks[k];
            if (!t.is("func") or s.tok(k + 1).kind != .ident) {
                k = if (t.open()) matchClose(s.toks, k) + 1 else k + 1;
                continue;
            }
            const mods = s.modifiers(k, &known);
            const name = s.toks[k + 1];
            const open = skipAngles(s.toks, k + 2);
            const generic = open != k + 2;
            if (!s.tok(open).is("(")) {
                k += 2;
                continue;
            }
            const close = matchClose(s.toks, open);
            var f: Function = .{ .name = name.text, .params = &.{}, .line = name.line };
            for (mods) |m| if (m.is("private") or m.is("fileprivate")) {
                f.exported = false;
            };
            var params: std.ArrayList(Param) = .empty;
            for (try split(s.a, s.toks[open + 1 .. @min(close, s.toks.len)])) |seg_in| {
                var seg = seg_in;
                if (indexOf(seg, "=")) |e| seg = seg[0..e];
                const colon = indexOf(seg, ":") orelse continue;
                if (colon == 0) continue;
                if (seg[seg.len - 1].is("...")) {
                    f.variadic = true;
                    try s.note(&f, "variadic parameters cannot be passed from a recording; wrap it in a function that takes an array", .{});
                    continue;
                }
                var p = paramOf(.swift, seg[colon - 1].text, try typeText(s.a, seg[colon + 1 ..]));
                if (!seg[0].is("_")) p.label = seg[0].text;
                try params.append(s.a, p);
            }
            f.params = params.items;
            k = close + 1;
            while (k < s.toks.len and (s.toks[k].is("async") or s.toks[k].is("throws") or s.toks[k].is("rethrows"))) : (k += 1) {
                if (s.toks[k].is("async")) f.is_async = true;
                if (s.tok(k + 1).is("(")) k = matchClose(s.toks, k + 1); // throws(E)
            }
            if (s.tok(k).is("->")) {
                const ret_from = k + 1;
                k += 1;
                while (k < s.toks.len and !s.toks[k].is("{") and !s.toks[k].is("where")) k = if (s.toks[k].open()) matchClose(s.toks, k) + 1 else k + 1;
                try s.returns(&f, s.toks[ret_from..@min(k, s.toks.len)]);
            }
            if (f.is_async) try s.note(&f, "async Swift functions need a task; wrap it in a synchronous function", .{});
            if (generic) try s.note(&f, "generic Swift functions need concrete types; wrap it in a function without type parameters", .{});
            try s.out.append(s.a, f);
        }
    }
};

/// The type of `@param <type> $name` in a PHP doc comment.
fn phpDocType(doc: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, doc, '\n');
    while (it.next()) |l| {
        const at = std.mem.indexOf(u8, l, "@param") orelse continue;
        const rest = std.mem.trim(u8, l[at + "@param".len ..], " \t\r");
        const dollar = std.mem.indexOfScalar(u8, rest, '$') orelse continue;
        const after = rest[dollar..];
        if (!std.mem.startsWith(u8, after, name) or (after.len > name.len and identChar(after[name.len]))) continue;
        const t = std.mem.trim(u8, rest[0..dollar], " \t&.");
        return if (t.len == 0) null else t;
    }
    return null;
}

/// Infers an untyped PHP parameter from how the body uses it.
fn phpUsage(name: []const u8, body: []const Tok) ParamType {
    var s: scan_js.Scores = .{};
    for (body, 0..) |t, k| {
        if (t.kind != .ident or !eq(t.text, name)) continue;
        if (k >= 2 and body[k - 1].is("(") and body[k - 2].kind == .ident) {
            const fnn = body[k - 2].text;
            if (std.mem.startsWith(u8, fnn, "str") or std.mem.startsWith(u8, fnn, "mb_") or
                oneOf(fnn, &.{ "trim", "ltrim", "rtrim", "ucfirst", "ucwords", "lcfirst", "htmlspecialchars", "substr", "md5", "ctype_alpha", "ctype_digit" })) s.str += 3;
            if (std.mem.startsWith(u8, fnn, "array_") or oneOf(fnn, &.{ "count", "foreach", "sort", "usort", "max", "min" })) s.arr += 3;
            if (oneOf(fnn, &.{ "abs", "floor", "ceil", "round", "sqrt", "pow", "intdiv", "fmod" })) s.num += 3;
        }
        const next: ?Tok = if (k + 1 < body.len) body[k + 1] else null;
        if (next) |n| {
            if (n.is("%")) s.int += 3;
            if (n.is("*") or n.is("/") or n.is("-") or n.is("+") or n.is("<") or n.is(">") or n.is("<=")) s.num += 2;
            if (n.is(".")) s.str += 2;
            if (n.is("[")) s.arr += 1;
        }
        if (k > 0) {
            if (body[k - 1].is(".")) s.str += 2;
            if (body[k - 1].is("*") or body[k - 1].is("/") or body[k - 1].is("-") or body[k - 1].is("+")) s.num += 1;
            if (body[k - 1].is("!")) s.boolean += 1;
        }
    }
    return s.pick(name[1..]);
}

// ================================================================== tests

const testing = std.testing;

fn find(fns: []const Function, name: []const u8) ?Function {
    for (fns) |f| if (eq(f.name, name)) return f;
    return null;
}

fn expectParam(f: Function, i: usize, name: []const u8, t: ParamType) !void {
    try testing.expectEqualStrings(name, f.params[i].name);
    try testing.expectEqual(t, f.params[i].type);
}

test "rust: signatures, visibility, strings and lifetimes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const fns = try scan(arena.allocator(), .rust,
        \\#![allow(dead_code)]
        \\/* outer /* nested fn no() {} */ */
        \\use std::collections::HashMap;
        \\const OPEN: char = '{';
        \\const RAW: &str = r#"fn raw() { " "#;
        \\pub fn slugify<'a>(text: &'a str, sep: Option<&str>) -> String { let q = "}"; format!("{}", q) }
        \\pub(crate) fn hidden(x: u8) -> u8 { x }
        \\pub fn scale(xs: &mut [f64], mut by: f64) {}
        \\pub unsafe fn bytes(data: &[u8], words: Vec<String>, grid: [f64; 4]) -> Result<usize, String> { Ok(0) }
        \\pub async fn later() {}
        \\pub fn generic<T: Clone>(x: T) -> T { x }
        \\#[cfg(test)]
        \\mod tests { pub fn inner(x: i32) {} }
        \\struct P; impl P { pub fn method(x: i32) {} }
        \\fn main() {}
    );
    const s = find(fns, "slugify").?;
    try testing.expect(s.exported and s.line == 6 and s.unsupported == null);
    try expectParam(s, 0, "text", .string);
    try testing.expectEqualStrings("&str", s.params[0].native.?);
    try testing.expect(s.params[1].optional and s.params[1].type == .string);
    try testing.expectEqual(ParamType.string, s.returns.?);
    const h = find(fns, "hidden").?;
    try testing.expect(!h.exported and h.params[0].min.? == 0 and h.params[0].max.? == 255);
    const sc = find(fns, "scale").?;
    try testing.expectEqualStrings("&mut[f64]", sc.params[0].native.?);
    try expectParam(sc, 0, "xs", .number_array);
    try expectParam(sc, 1, "by", .number);
    const b = find(fns, "bytes").?;
    try testing.expect(b.params[0].type == .int_array and b.params[0].max.? == 255);
    try testing.expectEqual(ParamType.int, b.returns.?);
    try expectParam(b, 1, "words", .string_array);
    try expectParam(b, 2, "grid", .any);
    try testing.expect(find(fns, "later").?.unsupported != null);
    try testing.expect(find(fns, "generic").?.unsupported != null);
    for ([_][]const u8{ "no", "raw", "inner", "method", "main" }) |n| try testing.expect(find(fns, n) == null);
}

test "java: static methods of top-level types" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const fns = try scan(arena.allocator(), .java,
        \\package a.b;
        \\import java.util.*;
        \\/** static int doc(int x) {} */
        \\@SuppressWarnings({"unchecked"})
        \\public final class Text<T> {
        \\    private static final Map<String, Integer> M = new HashMap<>() {{ put("{", 1); }};
        \\    static final String BLOCK = """
        \\        static int inText(int x) { "
        \\        """;
        \\    public static String slug(final String text, int max) throws IOException { return "}" + '{'; }
        \\    static double mean(double[] xs) { return 0; }
        \\    private static long sum(List<Integer> xs, long... more) { return 0; }
        \\    @Deprecated public static <E> List<E> id(List<E> xs, char c, int old[]) { return xs; }
        \\    public int instance(int x) { return x; }
        \\    static class Inner { static int nested(int x) { return x; } }
        \\    public static void main(String[] args) {}
        \\}
    );
    const s = find(fns, "slug").?;
    try testing.expect(s.exported and s.line == 10);
    try expectParam(s, 0, "text", .string);
    try testing.expectEqualStrings("int", s.params[1].native.?);
    try testing.expectEqual(@as(i64, 2147483647), s.params[1].max.?);
    try testing.expectEqual(ParamType.string, s.returns.?);
    try testing.expectEqual(ParamType.number_array, find(fns, "mean").?.params[0].type);
    const sum = find(fns, "sum").?;
    try testing.expect(!sum.exported and sum.params[0].type == .int_array and sum.params[1].type == .int_array);
    const id = find(fns, "id").?;
    try testing.expect(id.params[1].type == .char);
    try testing.expectEqualStrings("int[]", id.params[2].native.?);
    for ([_][]const u8{ "doc", "inText", "instance", "nested", "main", "put" }) |n| try testing.expect(find(fns, n) == null);
}

test "csharp: namespaces, expression bodies, strings and tasks" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const fns = try scan(arena.allocator(), .csharp,
        \\using System;
        \\#region helpers {
        \\namespace App.Text
        \\{
        \\    [Obsolete("x")]
        \\    public static class Util
        \\    {
        \\        const string V = @"C:\"; static string W = $"{V.Replace("{", "}")} {{";
        \\        static readonly string R = """ " { """;
        \\        public static string Slug(string text, int? max = null) => text.ToLower();
        \\        internal static double Mean(IReadOnlyList<double> xs) { return 0; }
        \\        static int Hidden(byte b) => b;
        \\        public static async Task<int> Later(params int[] xs) { return 1; }
        \\        public static bool Try(string s, out int n) { n = 0; return true; }
        \\        public static T Id<T>(T x) where T : class { return x; }
        \\        public static int Prop { get { return 1; } }
        \\    }
        \\}
    );
    const s = find(fns, "Slug").?;
    try testing.expect(s.exported and s.params[1].optional and s.params[1].type == .int);
    try testing.expectEqual(ParamType.string, s.returns.?);
    try testing.expectEqual(ParamType.number_array, find(fns, "Mean").?.params[0].type);
    try testing.expect(!find(fns, "Hidden").?.exported);
    const l = find(fns, "Later").?;
    try testing.expect(l.is_async and l.returns.? == .int and l.params[0].type == .int_array);
    try testing.expect(find(fns, "Try").?.unsupported != null);
    try testing.expect(find(fns, "Id").?.unsupported != null);
    try testing.expect(find(fns, "Prop") == null);
}

test "c: definitions, pointer and length pairs, preprocessor lines" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const fns = try scan(arena.allocator(), .c,
        \\#include <stddef.h>
        \\#define OPEN(x) { \
        \\    x
        \\struct point { int x; };
        \\int declared(int x);
        \\static const int table[] = { 1, 2 };
        \\double mean(const double *xs, size_t n) { return 0; }
        \\char *slug(const char *text) { return "}"; }
        \\static inline unsigned long int hash(const char *s, int len, char c) { return '{'; }
        \\int join(const char **words, int word_count, uint8_t flags[], size_t nflags) { return 0; }
        \\int dot(const int *a, const int *b, size_t n) { return 0; }
        \\int *make(void) { return 0; }
        \\int apply(int (*f)(int), int x) { return f(x); }
        \\int main(int argc, char **argv) { return 0; }
    );
    const m = find(fns, "mean").?;
    try testing.expectEqual(@as(usize, 1), m.params.len);
    try testing.expectEqualStrings("const double*,size_t", m.params[0].native.?);
    try expectParam(m, 0, "xs", .number_array);
    try testing.expectEqual(ParamType.string, find(fns, "slug").?.returns.?);
    const h = find(fns, "hash").?;
    try testing.expect(!h.exported and h.params.len == 2);
    try testing.expectEqualStrings("unsigned long", h.returns_native.?);
    try testing.expectEqualStrings("const char*,int", h.params[0].native.?);
    const j = find(fns, "join").?;
    try testing.expect(j.params.len == 2 and j.params[0].type == .string_array and j.params[1].type == .int_array and j.unsupported == null);
    try testing.expect(std.mem.indexOf(u8, find(fns, "dot").?.unsupported.?, "`a`") != null);
    try testing.expect(find(fns, "make").?.unsupported != null);
    try testing.expect(find(fns, "apply").?.unsupported != null);
    for ([_][]const u8{ "declared", "main", "point", "OPEN" }) |n| try testing.expect(find(fns, n) == null);
}

test "php: functions, static methods, doc types and heredocs" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const fns = try scan(arena.allocator(), .php,
        \\<html> function no() {} <?php
        \\declare(strict_types=1);
        \\namespace App;
        \\use function strlen;
        \\# a comment with {
        \\$t = <<<EOT
        \\  function heredoc() { {$x}
        \\  EOT;
        \\/**
        \\ * @param float[] $xs values
        \\ * @param list<string> $names
        \\ */
        \\function mean(array $xs, array $names, ?int $n = null): float { return 0.0; }
        \\if (!function_exists('slug')) {
        \\    function slug($text, $sep = '-') { return strtolower($text) . '}'; }
        \\}
        \\function bump(int &$n, ...$rest) { $f = function ($x) { return $x; }; }
        \\final class Text {
        \\    public static function title(string|null $s): string { return Text::class; }
        \\    public function instance($x) {}
        \\    private static function hidden(int|float $x) {}
        \\}
    );
    const m = find(fns, "mean").?;
    try testing.expectEqual(@as(u32, 13), m.line);
    try expectParam(m, 0, "xs", .number_array);
    try expectParam(m, 1, "names", .string_array);
    try testing.expect(m.params[2].optional and m.params[2].type == .int);
    try testing.expectEqual(ParamType.number, m.returns.?);
    const s = find(fns, "slug").?;
    try expectParam(s, 0, "text", .string);
    try expectParam(s, 1, "sep", .string);
    try testing.expect(find(fns, "bump").?.variadic);
    try testing.expect(find(fns, "title").?.params[0].optional);
    try testing.expect(!find(fns, "hidden").?.exported);
    for ([_][]const u8{ "no", "heredoc", "instance" }) |n| try testing.expect(find(fns, n) == null);
}

test "kotlin: top-level and extension functions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const fns = try scan(arena.allocator(), .kotlin,
        \\package a.b
        \\private val x = "${listOf("{").size} {"
        \\fun slug(text: String, sep: String = "-"): String =
        \\    text.lowercase().split(' ').joinToString(sep)
        \\@Suppress("x") private fun hidden(n: Int) = n
        \\fun List<Double>.mean(): Double { return sum() / size }
        \\fun total(xs: IntArray, vararg more: Long, name: String?): Long { return 0 }
        \\suspend fun later(): Int = 1
        \\fun unsigned(x: UInt) = x
        \\object Tools { fun inner(x: Int) = x }
        \\val f = fun(x: Int): Int { return x }
        \\fun main() {}
    );
    const s = find(fns, "slug").?;
    try testing.expect(s.exported and s.params.len == 2 and s.returns.? == .string);
    try testing.expect(!find(fns, "hidden").?.exported);
    const m = find(fns, "mean").?;
    try expectParam(m, 0, "receiver", .number_array);
    try testing.expectEqual(ParamType.number, m.returns.?);
    const t = find(fns, "total").?;
    try testing.expect(t.params[0].type == .int_array and t.params[1].type == .int_array and t.params[2].optional);
    try testing.expect(find(fns, "later").?.unsupported != null);
    try testing.expect(find(fns, "unsigned").?.unsupported != null);
    try testing.expect(find(fns, "inner") == null and find(fns, "main") == null);
}

test "swift: labels, inout and throwing functions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const fns = try scan(arena.allocator(), .swift,
        \\import Foundation
        \\let s = "\(["{": 1]["{"]!) {"
        \\let raw = #"" {"#
        \\public func slug(_ text: String, separatedBy sep: String = "-") -> String { return "}" }
        \\private func hidden(n: Int) -> Int { n }
        \\func scale(_ xs: inout [Double], by k: Double) {}
        \\@discardableResult
        \\func parse(text: String?) throws -> [Int] { [] }
        \\func later() async -> Int { 1 }
        \\func many(_ xs: Int...) {}
        \\struct P { func method(x: Int) {} }
    );
    const s = find(fns, "slug").?;
    try testing.expect(s.params[0].label == null);
    try testing.expectEqualStrings("separatedBy", s.params[1].label.?);
    try expectParam(s, 1, "sep", .string);
    try testing.expect(!find(fns, "hidden").?.exported);
    const sc = find(fns, "scale").?;
    try testing.expectEqualStrings("inout[Double]", sc.params[0].native.?);
    try expectParam(sc, 0, "xs", .number_array);
    const p = find(fns, "parse").?;
    try testing.expect(p.params[0].optional and p.returns.? == .int_array);
    try testing.expect(find(fns, "later").?.unsupported != null);
    try testing.expect(find(fns, "many").?.unsupported != null);
    try testing.expect(find(fns, "method") == null);
}

test "unterminated input never reads out of bounds" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pieces = [_][]const u8{ "fn f(", "\"abc", "'", "/* x", "r#\"", "$\"{", "\"\"\"", "function f(", "<?php <<<A\n", "fun f(x:", "func f(a: Int", "class A { static int f(", "int f(int *", "#", "\\", "}}}", ">>>", "fn f<", "\"\\(", "`" };
    for ([_]Language{ .rust, .java, .c, .php, .csharp, .kotlin, .swift }) |l| {
        for (pieces) |x| for (pieces) |y| {
            _ = try scan(a, l, try std.mem.concat(a, u8, &.{ if (l == .php) "<?php " else "", x, y }));
        };
    }
}
