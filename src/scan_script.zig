//! Function scanners for Ruby and PowerShell.
//!
//! Ruby has no brackets around its bodies, so its scanner reads lines and
//! pairs each `def` with the `end` at the same indentation. PowerShell is
//! scanned by character, skipping its strings, here-strings and comments.
//! Types come from annotations (PowerShell types, YARD comments), then
//! default values, then how the body uses the parameter, then its name.

const std = @import("std");
const lang = @import("lang.zig");
const base = @import("scan.zig");
const Allocator = std.mem.Allocator;
const ParamType = lang.ParamType;
const Param = lang.Param;
const Function = lang.Function;

pub fn scan(a: Allocator, language: lang.Language, src: []const u8) ![]Function {
    return switch (language) {
        .ruby => scanRuby(a, src),
        .powershell => scanPowerShell(a, src),
        else => unreachable,
    };
}

fn eq(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn wordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

fn numberType(text: []const u8) ?ParamType {
    var s = text;
    if (s.len > 0 and (s[0] == '-' or s[0] == '+')) s = s[1..];
    if (s.len == 0 or !std.ascii.isDigit(s[0])) return null;
    for (s) |c| {
        if (c == '.' or c == 'e' or c == 'E') return .number;
        if (!std.ascii.isDigit(c) and c != '_') return null;
    }
    return .int;
}

/// What the methods and functions of one language say about a value.
const Hints = struct {
    /// Methods, compared without case.
    string: []const []const u8,
    array: []const []const u8,
    int: []const []const u8,
    number: []const []const u8,
    /// Text directly before a use that makes the value a number.
    number_before: []const []const u8,
    /// Operators written as words: `-gt`, `-lt`, ….
    word_operators: bool,
};

fn has(list: []const []const u8, word: []const u8) bool {
    for (list) |w| if (std.ascii.eqlIgnoreCase(w, word)) return true;
    return false;
}

/// Scores every use of `name` (with its sigil) in `body`.
fn usage(name: []const u8, plain: []const u8, body: []const u8, h: Hints) ParamType {
    if (name.len == 0) return .any;
    var s: base.Scores = .{};
    var i: usize = 0;
    while (std.ascii.findIgnoreCasePos(body, i, name)) |pos| {
        i = pos + name.len;
        if (pos > 0 and (wordChar(body[pos - 1]) or body[pos - 1] == '.' or body[pos - 1] == '@' or body[pos - 1] == ':')) continue;
        if (i < body.len and (wordChar(body[i]) or body[i] == ':')) continue;
        const line_end = std.mem.indexOfScalarPos(u8, body, i, '\n') orelse body.len;
        const after = std.mem.trimStart(u8, body[i..line_end], " ");
        const line_start = if (std.mem.lastIndexOfScalar(u8, body[0..pos], '\n')) |nl| nl + 1 else 0;
        const before = std.mem.trimEnd(u8, body[line_start..pos], " ");
        for (h.number_before) |b| if (std.ascii.endsWithIgnoreCase(before, b)) {
            s.num += 3;
        };
        if (std.mem.endsWith(u8, before, "*") or std.mem.endsWith(u8, before, "/") or std.mem.endsWith(u8, before, "-") or std.mem.endsWith(u8, before, "+")) s.num += 1;
        if (std.mem.endsWith(u8, before, "!") or std.mem.endsWith(u8, before, "-not") or std.mem.endsWith(u8, before, " unless")) s.boolean += 1;
        if (std.mem.endsWith(u8, before, " in")) s.arr += 2;
        if (after.len == 0) continue;
        if (after[0] == '.' and after.len > 1) {
            var end: usize = 1;
            while (end < after.len and (wordChar(after[end]) or after[end] == '?')) end += 1;
            const method = after[1..end];
            if (has(h.string, method)) s.str += 3;
            if (has(h.array, method)) s.arr += 3;
            if (has(h.int, method)) s.int += 3;
            if (has(h.number, method)) s.num += 3;
            continue;
        }
        if (h.word_operators and after[0] == '-' and after.len > 3) {
            const op = after[1..@min(after.len, 6)];
            for ([_][]const u8{ "gt ", "lt ", "ge ", "le " }) |o| if (std.ascii.startsWithIgnoreCase(op, o)) {
                s.num += 2;
            };
            for ([_][]const u8{ "repla", "split", "match", "like " }) |o| if (std.ascii.startsWithIgnoreCase(op, o)) {
                s.str += 3;
            };
            if (after[1] != ' ') continue;
        }
        switch (after[0]) {
            '%' => s.int += 3,
            '*', '/', '-', '<', '>' => s.num += 2,
            '+' => {
                const rhs = std.mem.trimStart(u8, after[1..], " ");
                if (rhs.len > 0 and (rhs[0] == '"' or rhs[0] == '\'')) s.str += 2;
                if (rhs.len > 0 and std.ascii.isDigit(rhs[0])) s.num += 1;
            },
            '[' => {
                s.str += 1;
                s.arr += 1;
            },
            else => {},
        }
    }
    return s.pick(plain);
}

// =================================================================== Ruby

const ruby_hints: Hints = .{
    .string = &.{
        "downcase", "upcase",      "capitalize", "swapcase", "strip",    "lstrip",  "rstrip", "chomp",  "chop",      "chars",      "bytes",  "gsub",
        "sub",      "tr",          "split",      "lines",    "scan",     "match",   "match?", "center", "ljust",     "rjust",      "to_sym", "each_char",
        "squeeze",  "start_with?", "end_with?",  "ord",      "bytesize", "unicode", "hex",    "encode", "each_line", "codepoints",
    },
    .array = &.{
        "map",  "each",    "select", "reject", "reduce", "inject",    "sort",            "sort_by", "sum",        "push",      "pop",              "shift",  "unshift",
        "join", "flatten", "uniq",   "zip",    "first",  "last",      "each_with_index", "min",     "max",        "each_cons", "each_slice",       "take",   "drop",
        "find", "all?",    "any?",   "none?",  "tally",  "partition", "group_by",        "compact", "filter_map", "min_by",    "each_with_object", "max_by",
    },
    .int = &.{ "times", "upto", "downto", "digits", "even?", "odd?", "gcd", "lcm", "pred", "chr", "bit_length" },
    .number = &.{ "round", "floor", "ceil", "abs", "to_f", "truncate", "clamp", "positive?", "negative?", "fdiv", "nan?", "zero?", "divmod" },
    .number_before = &.{ "Math.sqrt(", "Math.log(", "Math.exp(", "Math.sin(", "Math.cos(", "Float(", "**" },
    .word_operators = false,
};

fn yardType(text: []const u8) ?ParamType {
    const open = std.mem.indexOfScalar(u8, text, '[') orelse return null;
    const close = std.mem.lastIndexOfScalar(u8, text, ']') orelse return null;
    if (close <= open) return null;
    const table = .{
        .{ "String", ParamType.string },            .{ "Integer", ParamType.int },               .{ "Float", ParamType.number },
        .{ "Numeric", ParamType.number },           .{ "Boolean", ParamType.bool },              .{ "Array<String>", ParamType.string_array },
        .{ "Array<Integer>", ParamType.int_array }, .{ "Array<Float>", ParamType.number_array }, .{ "Array<Numeric>", ParamType.number_array },
    };
    inline for (table) |e| if (eq(text[open + 1 .. close], e[0])) return e[1];
    return null;
}

fn indentOf(line: []const u8) usize {
    return line.len - std.mem.trimStart(u8, line, " \t").len;
}

/// The delimiter of a heredoc opened on `line` (`<<~SQL`), if any.
fn heredoc(line: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, line, i, "<<")) |pos| {
        i = pos + 2;
        var k = i;
        if (k < line.len and (line[k] == '~' or line[k] == '-')) k += 1;
        const squiggly = k > i;
        if (k < line.len and (line[k] == '"' or line[k] == '\'' or line[k] == '`')) k += 1;
        const from = k;
        while (k < line.len and wordChar(line[k])) k += 1;
        // `a << B` is an append: heredocs hug their marker and are constants.
        if (k > from and (std.ascii.isUpper(line[from]) or (squiggly and std.ascii.isAlphabetic(line[from])))) return line[from..k];
    }
    return null;
}

fn scanRuby(a: Allocator, src: []const u8) ![]Function {
    var out: std.ArrayList(Function) = .empty;
    var lines: std.ArrayList([]const u8) = .empty;
    var split = std.mem.splitScalar(u8, src, '\n');
    while (split.next()) |l| try lines.append(a, std.mem.trimEnd(u8, l, "\r"));

    // Lines inside heredocs and =begin/=end comments are not code.
    const code = try a.alloc(bool, lines.items.len);
    @memset(code, true);
    {
        var i: usize = 0;
        while (i < lines.items.len) : (i += 1) {
            const l = lines.items[i];
            if (eq(l, "__END__")) {
                @memset(code[i..], false);
                break;
            }
            if (std.mem.startsWith(u8, l, "=begin")) {
                while (i < lines.items.len and !std.mem.startsWith(u8, lines.items[i], "=end")) : (i += 1) code[i] = false;
                if (i < lines.items.len) code[i] = false;
                continue;
            }
            if (std.mem.startsWith(u8, std.mem.trimStart(u8, l, " \t"), "#")) continue;
            if (heredoc(l)) |id| {
                i += 1;
                while (i < lines.items.len) : (i += 1) {
                    code[i] = false;
                    if (eq(std.mem.trim(u8, lines.items[i], " \t"), id)) break;
                }
            }
        }
    }

    var module_function: ?usize = null; // indentation it applies to
    var private_at: ?usize = null;
    var i: usize = 0;
    while (i < lines.items.len) : (i += 1) {
        if (!code[i]) continue;
        const line = lines.items[i];
        const indent = indentOf(line);
        const t = line[indent..];
        if (eq(t, "module_function")) module_function = indent;
        if (eq(t, "private")) private_at = indent;
        if (eq(t, "public")) private_at = null;
        if (eq(t, "end") or std.mem.startsWith(u8, t, "class ") or std.mem.startsWith(u8, t, "module ")) {
            if (module_function) |m| if (indent < m) {
                module_function = null;
            };
            if (private_at) |p| if (indent < p) {
                private_at = null;
            };
        }
        if (!std.mem.startsWith(u8, t, "def ")) continue;

        // Join the signature until its parentheses close.
        var sig: std.ArrayList(u8) = .empty;
        try sig.appendSlice(a, t["def ".len..]);
        var sig_end = i;
        while (std.mem.count(u8, sig.items, "(") > std.mem.count(u8, sig.items, ")") and sig_end + 1 < lines.items.len and sig_end < i + 40) {
            sig_end += 1;
            try sig.append(a, ' ');
            try sig.appendSlice(a, std.mem.trim(u8, lines.items[sig_end], " \t"));
        }
        var rest: []const u8 = std.mem.trimStart(u8, sig.items, " ");
        const on_self = std.mem.startsWith(u8, rest, "self.");
        if (on_self) rest = rest["self.".len..];
        var n: usize = 0;
        while (n < rest.len and wordChar(rest[n])) n += 1;
        if (n == 0) continue; // an operator
        if (n < rest.len and (rest[n] == '?' or rest[n] == '!')) n += 1;
        if (n < rest.len and rest[n] == '.') continue; // def obj.method
        const name = rest[0..n];
        rest = rest[n..];
        if (rest.len > 1 and rest[0] == '=' and rest[1] == '(') continue; // a setter

        var params_text: []const u8 = "";
        var tail: []const u8 = "";
        const trimmed = std.mem.trimStart(u8, rest, " ");
        if (std.mem.startsWith(u8, trimmed, "(")) {
            var depth: usize = 0;
            const close = for (trimmed, 0..) |c, k| {
                if (c == '(') depth += 1;
                if (c == ')') {
                    depth -= 1;
                    if (depth == 0) break k;
                }
            } else trimmed.len;
            params_text = trimmed[1..@max(1, close)];
            tail = std.mem.trim(u8, trimmed[@min(close + 1, trimmed.len)..], " ");
        } else if (std.mem.startsWith(u8, trimmed, "=") or std.mem.startsWith(u8, trimmed, ";")) {
            tail = trimmed;
        } else {
            params_text = trimmed[0 .. std.mem.indexOfScalar(u8, trimmed, '#') orelse trimmed.len];
        }

        // The body: one line (`def f(x) = x`, `def f(x); x; end`), or up to
        // the `end` at the same indentation.
        const one_line = std.mem.startsWith(u8, tail, "=") or (std.mem.startsWith(u8, tail, ";") and std.mem.endsWith(u8, tail, "end"));
        var body: std.ArrayList(u8) = .empty;
        try body.appendSlice(a, tail);
        var body_end = sig_end;
        if (!one_line) {
            while (body_end + 1 < lines.items.len) {
                body_end += 1;
                const l = lines.items[body_end];
                if (code[body_end] and indentOf(l) == indent and std.mem.startsWith(u8, l[indent..], "end")) break;
                try body.append(a, '\n');
                try body.appendSlice(a, l);
            }
        }

        // Callable from the recorder: top-level methods, `def self.x`, and
        // everything after `module_function`.
        const callable = indent == 0 or on_self or (module_function != null and module_function.? == indent);
        if (callable) {
            var f: Function = .{
                .name = name,
                .params = &.{},
                .line = @intCast(i + 1),
                .exported = name[0] != '_' and !(private_at != null and private_at.? == indent and !on_self),
            };
            var params: std.ArrayList(Param) = .empty;
            for (try base.splitTopLevel(a, params_text)) |raw| {
                const part = std.mem.trim(u8, raw, " \t");
                if (part.len == 0 or part[0] == '&') continue;
                if (part[0] == '*') {
                    f.variadic = true;
                    continue;
                }
                var e: usize = 0;
                while (e < part.len and wordChar(part[e])) e += 1;
                if (e == 0) { // `(a, b)` takes an array apart
                    try params.append(a, .{ .name = try std.fmt.allocPrint(a, "arg{d}", .{params.items.len}) });
                    continue;
                }
                const pname = part[0..e];
                const after = std.mem.trimStart(u8, part[e..], " ");
                if (std.mem.startsWith(u8, after, ":")) {
                    // Optional keywords keep their defaults.
                    if (after.len == 1) f.unsupported = "required keyword arguments are not recorded; wrap it in a method with positional parameters";
                    continue;
                }
                var p: Param = .{ .name = pname };
                const default = if (std.mem.startsWith(u8, after, "=")) std.mem.trim(u8, after[1..], " ") else "";
                p.optional = eq(default, "nil");
                p.type = documentedRuby(lines.items[0..i], pname) orelse defaultRuby(default) orelse usage(pname, pname, body.items, ruby_hints);
                try params.append(a, p);
            }
            f.params = params.items;
            try out.append(a, f);
        }
        i = body_end;
    }
    return out.toOwnedSlice(a);
}

fn defaultRuby(text: []const u8) ?ParamType {
    if (text.len == 0) return null;
    if (text[0] == '"' or text[0] == '\'') return .string;
    if (eq(text, "true") or eq(text, "false")) return .bool;
    return numberType(text);
}

/// `# @param name [Type]` in the comment block directly above.
fn documentedRuby(above: []const []const u8, name: []const u8) ?ParamType {
    var i = above.len;
    while (i > 0) {
        i -= 1;
        const l = std.mem.trim(u8, above[i], " \t");
        if (!std.mem.startsWith(u8, l, "#")) return null;
        const at = std.mem.indexOf(u8, l, "@param") orelse continue;
        const rest = l[at + "@param".len ..];
        const pos = std.mem.indexOf(u8, rest, name) orelse continue;
        const ends = pos + name.len == rest.len or !wordChar(rest[pos + name.len]);
        if (pos > 0 and !wordChar(rest[pos - 1]) and ends) return yardType(rest);
    }
    return null;
}

// ============================================================= PowerShell

const powershell_hints: Hints = .{
    .string = &.{
        "ToLower", "ToUpper", "ToLowerInvariant", "ToUpperInvariant", "Trim", "TrimStart", "TrimEnd", "Split", "Replace", "Substring", "StartsWith", "EndsWith", "ToCharArray", "PadLeft", "PadRight",
    },
    .array = &.{ "Count", "ForEach", "Where", "GetEnumerator" },
    .int = &.{},
    .number = &.{},
    .number_before = &.{ "[math]::sqrt(", "[math]::floor(", "[math]::abs(", "[math]::round(", "[math]::pow(" },
    .word_operators = true,
};

/// Skips a comment or string at `i`; returns `i` when there is none.
fn skipPs(src: []const u8, i: usize) usize {
    const rest = src[i..];
    if (std.mem.startsWith(u8, rest, "<#")) return if (std.mem.indexOfPos(u8, src, i + 2, "#>")) |e| e + 2 else src.len;
    if (rest[0] == '#') return std.mem.indexOfScalarPos(u8, src, i, '\n') orelse src.len;
    if (rest[0] == '`') return @min(i + 2, src.len);
    if (rest.len > 1 and rest[0] == '@' and (rest[1] == '"' or rest[1] == '\'')) {
        // A here-string ends with its quote and @ at the start of a line.
        const end = std.mem.indexOfPos(u8, src, i + 2, if (rest[1] == '"') "\n\"@" else "\n'@");
        return if (end) |e| e + 3 else src.len;
    }
    if (rest[0] == '\'' or rest[0] == '"') {
        const q = rest[0];
        var k = i + 1;
        while (k < src.len) {
            if (q == '"' and src[k] == '`') {
                k += 2;
            } else if (q == '"' and src[k] == '$' and k + 1 < src.len and src[k + 1] == '(') {
                k = @min(closePs(src, k + 1) + 1, src.len);
            } else if (src[k] == q) {
                if (k + 1 < src.len and src[k + 1] == q) k += 2 else return k + 1;
            } else k += 1;
        }
        return src.len;
    }
    return i;
}

/// Index of the bracket matching the one at `open`, or src.len.
fn closePs(src: []const u8, open: usize) usize {
    var depth: usize = 0;
    var i = open;
    while (i < src.len) {
        const next = skipPs(src, i);
        if (next != i) {
            i = next;
            continue;
        }
        switch (src[i]) {
            '(', '{', '[' => depth += 1,
            ')', '}', ']' => {
                depth -|= 1;
                if (depth == 0) return i;
            },
            else => {},
        }
        i += 1;
    }
    return src.len;
}

/// Skips whitespace, comments and `[attributes]`.
fn skipBlankPs(src: []const u8, from: usize, attributes: bool) usize {
    var i = from;
    while (i < src.len) {
        if (std.ascii.isWhitespace(src[i])) {
            i += 1;
        } else if (src[i] == '#' or std.mem.startsWith(u8, src[i..], "<#")) {
            i = skipPs(src, i);
        } else if (attributes and src[i] == '[') {
            i = @min(closePs(src, i) + 1, src.len);
        } else break;
    }
    return i;
}

fn psType(name: []const u8) ?ParamType {
    const table = .{
        .{ "string", ParamType.string },   .{ "int", ParamType.int },          .{ "int32", ParamType.int },             .{ "long", ParamType.int },
        .{ "int64", ParamType.int },       .{ "double", ParamType.number },    .{ "float", ParamType.number },          .{ "single", ParamType.number },
        .{ "bool", ParamType.bool },       .{ "switch", ParamType.bool },      .{ "char", ParamType.char },             .{ "string[]", ParamType.string_array },
        .{ "int[]", ParamType.int_array }, .{ "long[]", ParamType.int_array }, .{ "double[]", ParamType.number_array }, .{ "float[]", ParamType.number_array },
        .{ "byte", ParamType.int },        .{ "decimal", ParamType.number },
    };
    const bare = if (std.ascii.startsWithIgnoreCase(name, "system.")) name["system.".len..] else name;
    inline for (table) |e| if (std.ascii.eqlIgnoreCase(bare, e[0])) return e[1];
    return null;
}

fn scanPowerShell(a: Allocator, src: []const u8) ![]Function {
    var out: std.ArrayList(Function) = .empty;
    var i: usize = 0;
    var line: u32 = 1;
    var counted: usize = 0;
    while (i < src.len) {
        const next = skipPs(src, i);
        if (next != i) {
            i = next;
            continue;
        }
        if (src[i] == '{' or src[i] == '(' or src[i] == '[') {
            i = @min(closePs(src, i) + 1, src.len);
            continue;
        }
        const word_start = i == 0 or (!wordChar(src[i - 1]) and src[i - 1] != '$' and src[i - 1] != '-');
        if (!word_start or !std.ascii.startsWithIgnoreCase(src[i..], "function") or
            i + 8 >= src.len or !std.ascii.isWhitespace(src[i + 8]))
        {
            i += 1;
            continue;
        }
        var k = skipBlankPs(src, i + 8, false);
        const name_from = k;
        while (k < src.len and (wordChar(src[k]) or src[k] == '-' or src[k] == ':')) k += 1;
        var name = src[name_from..k];
        if (std.mem.lastIndexOfScalar(u8, name, ':')) |c| name = name[c + 1 ..]; // global:Get-X
        line += @intCast(std.mem.count(u8, src[counted..name_from], "\n"));
        counted = name_from;
        k = skipBlankPs(src, k, false);
        var params_text: []const u8 = "";
        if (k < src.len and src[k] == '(') {
            const close = closePs(src, k);
            params_text = src[k + 1 .. @max(k + 1, close)];
            k = skipBlankPs(src, @min(close + 1, src.len), false);
        }
        if (k >= src.len or src[k] != '{' or name.len == 0) {
            i = @max(k, i + 1);
            continue;
        }
        const end = closePs(src, k);
        const body = src[k + 1 .. @max(k + 1, end)];
        var f: Function = .{ .name = name, .params = &.{}, .line = line };
        const p = skipBlankPs(body, 0, true);
        if (std.ascii.startsWithIgnoreCase(body[p..], "param")) {
            const open = skipBlankPs(body, p + "param".len, false);
            if (open < body.len and body[open] == '(') params_text = body[open + 1 .. @max(open + 1, closePs(body, open))];
        }
        if (std.ascii.findIgnoreCase(body[0..p], "OutputType(")) |at| {
            const from = at + "OutputType(".len;
            const close = closePs(body, from);
            if (from < body.len and body[from] == '[' and close < body.len) f.returns = psType(body[from + 1 .. close]);
        }
        var params: std.ArrayList(Param) = .empty;
        var from: usize = 0;
        while (from < params_text.len) {
            // One parameter: up to a comma outside brackets and strings.
            var to = from;
            while (to < params_text.len and params_text[to] != ',') {
                const after = skipPs(params_text, to);
                if (after != to) to = after else if (params_text[to] == '(' or params_text[to] == '[' or params_text[to] == '{') to = @min(closePs(params_text, to) + 1, params_text.len) else to += 1;
            }
            const part = params_text[from..@min(to, params_text.len)];
            from = to + 1;
            var at: usize = 0;
            var declared: ?ParamType = null;
            while (true) {
                at = skipBlankPs(part, at, false);
                if (at >= part.len or part[at] != '[') break;
                const close = closePs(part, at);
                if (psType(part[at + 1 .. @max(at + 1, close)])) |t| declared = t;
                at = @min(close + 1, part.len);
            }
            if (at >= part.len or part[at] != '$') continue;
            var e = at + 1;
            while (e < part.len and wordChar(part[e])) e += 1;
            const pname = part[at + 1 .. e];
            if (pname.len == 0) continue;
            const eql = skipBlankPs(part, e, false);
            const default = if (eql < part.len and part[eql] == '=') std.mem.trim(u8, part[eql + 1 ..], " \t\r\n") else "";
            try params.append(a, .{
                .name = pname,
                .optional = std.ascii.eqlIgnoreCase(default, "$null"),
                .type = declared orelse defaultPs(default) orelse usage(part[at..e], pname, body, powershell_hints),
            });
        }
        f.params = params.items;
        try out.append(a, f);
        i = @min(end + 1, src.len);
    }
    return out.toOwnedSlice(a);
}

fn defaultPs(text: []const u8) ?ParamType {
    if (text.len == 0) return null;
    if (text[0] == '"' or text[0] == '\'') return .string;
    if (std.ascii.eqlIgnoreCase(text, "$true") or std.ascii.eqlIgnoreCase(text, "$false")) return .bool;
    return numberType(text);
}

// ================================================================== tests

const testing = std.testing;

fn find(fns: []const Function, name: []const u8) ?Function {
    for (fns) |f| if (eq(f.name, name)) return f;
    return null;
}

test "ruby: top-level, module and one-line methods" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const fns = try scan(arena.allocator(), .ruby,
        \\# def commented(x)
        \\=begin
        \\def in_comment(x)
        \\=end
        \\SQL = <<~TEXT
        \\  def in_heredoc(x)
        \\  end
        \\TEXT
        \\# @param xs [Array<Float>]
        \\def mean(xs)
        \\  xs.sum / xs.size
        \\end
        \\
        \\def slug(text, sep = "-", limit = nil)
        \\  words = text.downcase.split
        \\  if words.empty?
        \\    return ""
        \\  end
        \\  words.join(sep)
        \\end
        \\def square(n) = n * n
        \\def valid?(name); name.start_with?("x"); end
        \\def repeat word, times
        \\  times.times { word }
        \\end
        \\def keyed(a, b:) = a
        \\def opts(a, b: 1, *rest, &blk) = a
        \\module Text
        \\  def self.shout(s)
        \\    s.upcase
        \\  end
        \\  def instance(s)
        \\  end
        \\  module_function
        \\  def quiet(s)
        \\    s.downcase
        \\  end
        \\end
        \\class K
        \\  def method(x)
        \\  end
        \\end
    );
    const m = find(fns, "mean").?;
    try testing.expectEqual(@as(u32, 10), m.line);
    try testing.expectEqual(ParamType.number_array, m.params[0].type);
    const s = find(fns, "slug").?;
    try testing.expectEqual(ParamType.string, s.params[0].type);
    try testing.expectEqual(ParamType.string, s.params[1].type);
    try testing.expect(s.params[2].optional);
    try testing.expectEqual(ParamType.number, find(fns, "square").?.params[0].type);
    try testing.expectEqual(ParamType.string, find(fns, "valid?").?.params[0].type);
    const r = find(fns, "repeat").?;
    try testing.expectEqual(ParamType.int, r.params[1].type);
    try testing.expect(find(fns, "keyed").?.unsupported != null);
    const o = find(fns, "opts").?;
    try testing.expect(o.params.len == 1 and o.variadic and o.unsupported == null);
    try testing.expect(find(fns, "shout") != null and find(fns, "quiet") != null);
    for ([_][]const u8{ "commented", "in_comment", "in_heredoc", "instance", "method" }) |n| try testing.expect(find(fns, n) == null);
}

test "ruby: destructuring parameters" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const fns = try scan(arena.allocator(), .ruby, "def f((a, b), c = 1)\n  a + b * c\nend\n");
    try testing.expect(fns[0].params.len == 2 and fns[0].params[0].type == .any and fns[0].params[1].type == .int);
}

test "powershell: param blocks, inline parameters, strings and comments" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const fns = try scan(arena.allocator(), .powershell,
        \\<# function Commented { } #>
        \\$x = "}$(if (1) { "}" })"
        \\$here = @"
        \\function InHere { "
        \\"@
        \\function Get-Slug {
        \\    [CmdletBinding()]
        \\    [OutputType([string])]
        \\    param(
        \\        # the text, with a comma
        \\        [Parameter(Mandatory, Position = 0)] [string] $Text,
        \\        [ValidateSet("a,b", 'c')][string]$Mode = "a,b",
        \\        [int]$Max = 5, [switch]$Loud
        \\    )
        \\    $Text.ToLower()
        \\}
        \\function Add-All([double[]]$Values, $Factor, $Label = $null) { $Factor * 2; '}' }
        \\Function Test-It { function Inner { } }
    );
    const s = find(fns, "Get-Slug").?;
    try testing.expectEqual(@as(u32, 6), s.line);
    try testing.expectEqual(@as(usize, 4), s.params.len);
    try testing.expectEqualStrings("Text", s.params[0].name);
    try testing.expectEqual(ParamType.string, s.params[1].type);
    try testing.expectEqual(ParamType.int, s.params[2].type);
    try testing.expectEqual(ParamType.bool, s.params[3].type);
    try testing.expectEqual(ParamType.string, s.returns.?);
    const v = find(fns, "Add-All").?;
    try testing.expectEqual(ParamType.number_array, v.params[0].type);
    try testing.expectEqual(ParamType.number, v.params[1].type);
    try testing.expect(v.params[2].optional);
    try testing.expect(find(fns, "Test-It") != null);
    for ([_][]const u8{ "Commented", "InHere", "Inner" }) |n| try testing.expect(find(fns, n) == null);
}

test "unterminated input never reads out of bounds" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pieces = [_][]const u8{ "def f(", "def ", "def self.", "<<~A", "function A(", "function A {", "param(", "[string", "@\"\n", "\"$(", "`", "<#", "$x", "'", "=begin", "end", ")", "}" };
    for (pieces) |x| for (pieces) |y| for ([_][]const u8{ "", "\n" }) |sep| {
        const text = try std.mem.concat(a, u8, &.{ x, sep, y });
        _ = try scan(a, .ruby, text);
        _ = try scan(a, .powershell, text);
    };
}
