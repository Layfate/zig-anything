//! `integrate`: wire a finished port into the original source, verified, with
//! rollback.
//!
//!   1. build the bridge and replay every recorded case through it;
//!   2. back up the source file (unit/integration/), then rewrite it so the
//!      function's name is bound to the bridged port and the original is
//!      kept, renamed, as `<name>__original`;
//!   3. replay every recorded case through the rewritten source file, and
//!      run the project's own tests if a command is given after `--`;
//!   4. if anything fails, restore the original file byte for byte.
//!
//! `integrate --rollback` restores the original later. It refuses when the
//! file changed after integrating (that would lose edits) unless `--force`.

const std = @import("std");
const json = std.json;
const cli = @import("../cli.zig");
const lang = @import("../lang.zig");
const proc = @import("../proc.zig");
const hash = @import("../hash.zig");
const cases_mod = @import("../cases.zig");
const runtime = @import("../runtime.zig");
const unit_mod = @import("../unit.zig");
const scan = @import("../scan.zig");
const bridge = @import("bridge.zig");
const diff = @import("diff.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const flags = [_]cli.Flag{
    .{ .name = "rollback", .help = "restore the original source file" },
    .{ .name = "dry-run", .help = "print the rewritten lines and change nothing" },
    .{ .name = "force", .help = "with --rollback: restore even if the file changed after integrating" },
    .{ .name = "no-native", .help = "JS/TS: use only the WebAssembly binding" },
};

pub const record_dir = "integration";
pub const record_name = "integration.json";

/// What `integrate` did, kept in the unit for `--rollback` and `status`.
pub const Record = struct {
    /// Source file, relative to the unit directory, `/`-separated.
    source: []const u8,
    /// Copy of the original source, relative to the unit directory.
    backup: []const u8,
    original_sha256: []const u8,
    integrated_sha256: []const u8,
};

pub const marker = "zig-anything integrate";

// ---------------------------------------------------------------- rewriting

pub const RewriteError = error{ NotFound, OutOfMemory };

fn startsWithWord(s: []const u8, word: []const u8) bool {
    return std.mem.startsWith(u8, s, word) and (s.len == word.len or s[word.len] == ' ' or s[word.len] == '\t');
}

fn isIdentChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '$';
}

fn skipSpaces(line: []const u8, from: usize) usize {
    var i = from;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    return i;
}

/// True when `s` (after an `=` or at a declaration) starts with `async`
/// used as a keyword: `async function`, `async (x) =>`, `async x =>`.
fn startsAsync(s: []const u8) bool {
    if (!std.mem.startsWith(u8, s, "async")) return false;
    return s.len > 5 and (s[5] == ' ' or s[5] == '\t' or s[5] == '(');
}

/// If `line` declares `name` at the top level, returns the byte range of
/// the declaration keywords to drop (`export `, `export default `) and the
/// offset of the name. Recognized: `[export [default]] [async] function[*]
/// name`, `[export] const|let|var name`, `[export] declare function name`.
const Decl = struct { strip_end: usize, name_at: usize, default_export: bool, named_export: bool, is_async: bool };

fn jsDecl(line: []const u8, name: []const u8) ?Decl {
    var i: usize = 0;
    var named = false;
    var default = false;
    var is_async = false;
    if (startsWithWord(line, "export")) {
        i = skipSpaces(line, 6);
        if (startsWithWord(line[i..], "default")) {
            default = true;
            i = skipSpaces(line, i + 7);
        } else named = true;
    }
    const strip_end = i;
    for ([_][]const u8{ "declare", "async" }) |kw| if (startsWithWord(line[i..], kw)) {
        if (std.mem.eql(u8, kw, "async")) is_async = true;
        i = skipSpaces(line, i + kw.len);
    };
    const kws = [_][]const u8{ "function*", "function", "const", "let", "var" };
    var matched: []const u8 = "";
    for (kws) |kw| if (std.mem.startsWith(u8, line[i..], kw)) {
        const after = i + kw.len;
        if (after < line.len and isIdentChar(line[after])) continue;
        i = after;
        matched = kw;
        break;
    };
    if (matched.len == 0) return null;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t' or line[i] == '*')) i += 1;
    if (!std.mem.startsWith(u8, line[i..], name)) return null;
    const end = i + name.len;
    if (end < line.len and isIdentChar(line[end])) return null;
    if (matched[0] != 'f') {
        // `const f = async (x) => ...`
        if (std.mem.indexOfScalarPos(u8, line, end, '=')) |eq| {
            if (startsAsync(line[skipSpaces(line, eq + 1)..])) is_async = true;
        }
    }
    return .{ .strip_end = strip_end, .name_at = i, .default_export = default, .named_export = named, .is_async = is_async };
}

/// CommonJS `exports.name = ...` or `module.exports.name = ...`: returns the
/// offset just after the `=`.
fn cjsAssign(line: []const u8, name: []const u8) ?usize {
    var i: usize = 0;
    if (std.mem.startsWith(u8, line, "module.exports.")) {
        i = "module.exports.".len;
    } else if (std.mem.startsWith(u8, line, "exports.")) {
        i = "exports.".len;
    } else return null;
    if (!std.mem.startsWith(u8, line[i..], name)) return null;
    i = skipSpaces(line, i + name.len);
    if (i >= line.len or line[i] != '=' or (i + 1 < line.len and line[i + 1] == '=')) return null;
    return i + 1;
}

fn looksCommonJs(src: []const u8) bool {
    const cjs = std.mem.indexOf(u8, src, "module.exports") != null or std.mem.indexOf(u8, src, "exports.") != null or std.mem.indexOf(u8, src, "require(") != null;
    var esm = false;
    var it = std.mem.splitScalar(u8, src, '\n');
    while (it.next()) |line| {
        if (startsWithWord(line, "import") or startsWithWord(line, "export") or std.mem.startsWith(u8, line, "import{") or std.mem.startsWith(u8, line, "export{")) esm = true;
    }
    return cjs and !esm;
}

/// Where the binding's import goes: after a shebang, and in CommonJS after a
/// leading 'use strict' directive (which must stay the first statement).
fn importLine(lines: []const []const u8, cjs: bool) usize {
    var i: usize = 0;
    if (lines.len > 0 and std.mem.startsWith(u8, lines[0], "#!")) i = 1;
    if (!cjs) return i;
    var j = i;
    while (j < lines.len) : (j += 1) {
        const t = std.mem.trim(u8, lines[j], " \t\r");
        if (t.len == 0 or std.mem.startsWith(u8, t, "//") or std.mem.startsWith(u8, t, "/*") or std.mem.startsWith(u8, t, "*")) continue;
        if (std.mem.startsWith(u8, t, "'use strict'") or std.mem.startsWith(u8, t, "\"use strict\"")) return j + 1;
        break;
    }
    return i;
}

/// Rewrites a JavaScript or TypeScript module so `name` comes from the
/// bridge, keeping the original as `name__original`. `spec` is the ES module
/// binding (…/index.mjs); a CommonJS source requires …/index.cjs instead. An
/// async original is bound to an async wrapper, so callers still get a
/// promise. `ts` types the wrapper's parameters.
pub fn rewriteJs(a: Allocator, src: []const u8, name: []const u8, spec: []const u8, ts: bool) RewriteError![]u8 {
    const cjs = looksCommonJs(src);
    const eol = lineEnding(src);
    var lines: std.ArrayList([]const u8) = .empty;
    var split = std.mem.splitScalar(u8, src, '\n');
    while (split.next()) |line| try lines.append(a, line);

    var named = false;
    var default = false;
    var found = false;
    var is_async = false;
    for (lines.items) |line| {
        if (jsDecl(line, name)) |d| {
            found = true;
            named = named or d.named_export;
            default = default or d.default_export;
            is_async = is_async or d.is_async;
        } else if (cjs) if (cjsAssign(line, name)) |eq| {
            found = true;
            if (startsAsync(line[skipSpaces(line, eq)..])) is_async = true;
        };
    }
    if (!found) return error.NotFound;

    // A sync original is replaced by the binding's function itself; an async
    // one by a wrapper around it (`name__zig`).
    const bound = if (is_async) try std.fmt.allocPrint(a, "{s}__zig", .{name}) else name;
    const cjs_spec = try std.fmt.allocPrint(a, "{s}.cjs", .{if (std.mem.endsWith(u8, spec, ".mjs")) spec[0 .. spec.len - 4] else spec});
    const import = if (cjs)
        (if (is_async)
            try std.fmt.allocPrint(a, "const {{ {s}: {s} }} = require('{s}');", .{ name, bound, cjs_spec })
        else
            try std.fmt.allocPrint(a, "const {{ {s} }} = require('{s}');", .{ name, cjs_spec }))
    else if (is_async)
        try std.fmt.allocPrint(a, "import {{ {s} as {s} }} from '{s}';", .{ name, bound, spec })
    else
        try std.fmt.allocPrint(a, "import {{ {s} }} from '{s}';", .{ name, spec });

    const insert_at = importLine(lines.items, cjs);
    var out: std.ArrayList(u8) = .empty;
    for (lines.items, 0..) |line, idx| {
        if (idx == insert_at) {
            try out.print(a, "{s} // {s}: runs the Zig port; the original is {s}__original", .{ import, marker, name });
            try out.appendSlice(a, eol);
        }
        if (jsDecl(line, name)) |d| {
            try out.appendSlice(a, line[d.strip_end..d.name_at]);
            try out.appendSlice(a, name);
            try out.appendSlice(a, "__original");
            try out.appendSlice(a, line[d.name_at + name.len ..]);
        } else if (if (cjs) cjsAssign(line, name) else null) |eq| {
            // exports.f = f; const f__original = <the original definition>
            try out.appendSlice(a, line[0..eq]);
            try out.print(a, " {s}; const {s}__original =", .{ name, name });
            try out.appendSlice(a, line[eq..]);
        } else try out.appendSlice(a, line);
        if (idx + 1 < lines.items.len) try out.append(a, '\n');
    }
    if (insert_at >= lines.items.len) {
        try out.print(a, "{s} // {s}{s}", .{ import, marker, eol });
    }
    if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.appendSlice(a, eol);
    if (is_async) {
        // A function declaration, hoisted like the original's.
        try out.print(a, "async function {s}(...args{s}) {{ return {s}(...args); }} // {s}: async, like the original{s}", .{
            name, if (ts) try std.fmt.allocPrint(a, ": Parameters<typeof {s}>", .{bound}) else "", bound, marker, eol,
        });
    }
    if (named) try out.print(a, "export {{ {s} }}; // {s}{s}", .{ name, marker, eol });
    if (default) try out.print(a, "export default {s}; // {s}{s}", .{ name, marker, eol });
    return out.toOwnedSlice(a);
}

/// Rewrites a Python module so `name` is bound to the bridge at
/// `binding_rel` (relative to the module's directory) where it was defined.
/// An `async def` original is bound to an async wrapper.
pub fn rewritePy(a: Allocator, src: []const u8, name: []const u8, binding_rel: []const u8) RewriteError![]u8 {
    const eol = lineEnding(src);
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, src, '\n');
    while (it.next()) |line| try lines.append(a, line);
    const n = lines.items.len;
    const def = try std.fmt.allocPrint(a, "def {s}(", .{name});
    const async_def = try std.fmt.allocPrint(a, "async def {s}(", .{name});
    var at: ?usize = null;
    var is_async = false;
    for (lines.items, 0..) |line, i| {
        if (std.mem.startsWith(u8, line, def) or std.mem.startsWith(u8, line, async_def)) {
            at = i;
            is_async = std.mem.startsWith(u8, line, async_def);
            break;
        }
    }
    const def_line = at orelse return error.NotFound;
    // The loader goes above the function's decorators, if any.
    var insert = def_line;
    while (insert > 0 and std.mem.startsWith(u8, lines.items[insert - 1], "@")) insert -= 1;
    // The name is bound right after the original's body: before the next
    // top-level statement, above the blank lines that separate them.
    var end = def_line + 1;
    while (end < n) : (end += 1) {
        const l = lines.items[end];
        if (l.len > 0 and l[0] != ' ' and l[0] != '\t' and l[0] != '#' and l[0] != '\r') break;
    }
    var bind_at = end;
    while (bind_at > def_line + 1 and std.mem.trim(u8, lines.items[bind_at - 1], " \t\r").len == 0) bind_at -= 1;

    const loader = try std.fmt.allocPrint(a,
        \\# {s}: `{s}` runs the Zig port; the original is {s}__original.
        \\def _za_load_{s}():
        \\    import importlib.util, os
        \\    spec = importlib.util.spec_from_file_location("_za_{s}", os.path.join(os.path.dirname(os.path.abspath(__file__)), "{s}"))
        \\    module = importlib.util.module_from_spec(spec)
        \\    spec.loader.exec_module(module)
        \\    return module.{s}
        \\
        \\
        \\
    , .{ marker, name, name, name, name, binding_rel, name });
    const binding = if (is_async) try std.fmt.allocPrint(a,
        \\_za_{s}_port = _za_load_{s}()
        \\
        \\
        \\async def {s}(*args, **kwargs):  # {s}: async, like the original
        \\    return _za_{s}_port(*args, **kwargs)
        \\
    , .{ name, name, name, marker, name }) else try std.fmt.allocPrint(a, "{s} = _za_load_{s}()  # {s}\n", .{ name, name, marker });

    var out: std.ArrayList(u8) = .empty;
    for (lines.items, 0..) |line, i| {
        if (i == insert) try appendLines(a, &out, loader, eol);
        if (i == bind_at) try appendLines(a, &out, binding, eol);
        if (i == def_line) {
            const prefix = if (is_async) async_def else def;
            try out.print(a, "{s}def {s}__original(", .{ if (is_async) "async " else "", name });
            try out.appendSlice(a, line[prefix.len..]);
        } else try out.appendSlice(a, line);
        if (i + 1 < n) try out.append(a, '\n');
    }
    if (bind_at >= n) {
        if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.appendSlice(a, eol);
        try appendLines(a, &out, binding, eol);
    }
    return out.toOwnedSlice(a);
}

/// "\r\n" when the file uses Windows line endings, "\n" otherwise.
fn lineEnding(src: []const u8) []const u8 {
    return if (std.mem.indexOf(u8, src, "\r\n") != null) "\r\n" else "\n";
}

/// Appends `text` (lines ending in "\n") using `eol` as the line ending.
fn appendLines(a: Allocator, out: *std.ArrayList(u8), text: []const u8, eol: []const u8) !void {
    var it = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (it.next()) |line| {
        if (!first) try out.appendSlice(a, eol);
        first = false;
        try out.appendSlice(a, line);
    }
}

// ---------------------------------------------------------------- the command

fn writeFile(c: *cli.Ctx, p: []const u8, data: []const u8) cli.Reported!void {
    Io.Dir.cwd().writeFile(c.io, .{ .sub_path = p, .data = data }) catch |err|
        return c.fail("cannot write {s}: {s}", .{ c.rel(p), @errorName(err) });
}

fn loadRecord(c: *cli.Ctx, u: unit_mod.Unit) ?Record {
    const text = Io.Dir.cwd().readFileAlloc(c.io, u.path(c.arena, record_dir ++ "/" ++ record_name), c.arena, .limited(1 << 20)) catch return null;
    return json.parseFromSliceLeaky(Record, c.arena, text, .{ .allocate = .alloc_always, .ignore_unknown_fields = true }) catch null;
}

/// True when the unit's source is currently integrated.
pub fn isIntegrated(c: *cli.Ctx, unit_dir: []const u8) bool {
    Io.Dir.cwd().access(c.io, std.fs.path.join(c.arena, &.{ unit_dir, record_dir, record_name }) catch return false, .{}) catch return false;
    return true;
}

/// Fails when `u` is integrated: its source now calls the port, so anything
/// that runs "the original" (record, fuzz, bench) would run the port and,
/// for `record`, overwrite the spec with the port's own behavior.
pub fn refuseIfIntegrated(c: *cli.Ctx, u: unit_mod.Unit, what: []const u8) cli.Reported!void {
    if (!isIntegrated(c, u.dir)) return;
    c.hint("roll back first with `zig-anything integrate --rollback {s}`, then integrate again", .{c.rel(u.dir)});
    return c.fail("{s} is integrated into {s}, so {s} would run the Zig port instead of the original", .{ u.manifest.function, c.rel(u.source_abs), what });
}

/// Prints the lines of `after` that differ from `before` (a compact diff:
/// changed regions with a line of context are enough to review a rewrite).
fn printChanges(c: *cli.Ctx, before: []const u8, after: []const u8) void {
    var old_lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, before, '\n');
    while (it.next()) |l| old_lines.append(c.arena, l) catch return;
    var it2 = std.mem.splitScalar(u8, after, '\n');
    var n: usize = 0;
    while (it2.next()) |l| {
        n += 1;
        var present = false;
        for (old_lines.items) |o| if (std.mem.eql(u8, o, l)) {
            present = true;
            break;
        };
        if (!present) c.print("{s}+ {s}{s}\n", .{ c.s(.green), l, c.s(.reset) });
    }
    var new_lines: std.ArrayList([]const u8) = .empty;
    var it3 = std.mem.splitScalar(u8, after, '\n');
    while (it3.next()) |l| new_lines.append(c.arena, l) catch return;
    for (old_lines.items) |o| {
        var present = false;
        for (new_lines.items) |l| if (std.mem.eql(u8, o, l)) {
            present = true;
            break;
        };
        if (!present) c.print("{s}- {s}{s}\n", .{ c.s(.red), o, c.s(.reset) });
    }
}

pub fn run(c: *cli.Ctx, args: cli.Parsed) !u8 {
    const u = try unit_mod.load(c, args.pos(0));
    if (u.isCli()) return c.fail("integrate is for function units; a ported program replaces the original by itself", .{});
    if (args.has("rollback")) return rollback(c, u, args.has("force"));
    const kind = try runtime.requireBridge(c, u, "integrate");
    const m = u.manifest;
    if (isIntegrated(c, u.dir)) {
        c.hint("roll back first with `zig-anything integrate --rollback {s}`", .{c.rel(u.dir)});
        return c.fail("{s} is already integrated into {s}", .{ m.function, c.rel(u.source_abs) });
    }
    const original = Io.Dir.cwd().readFileAlloc(c.io, u.source_abs, c.arena, .limited(16 << 20)) catch |err|
        return c.fail("cannot read {s}: {s}", .{ c.rel(u.source_abs), @errorName(err) });
    const js = kind == .node;

    // Where the binding is, as the source file would import it.
    const binding_abs = u.path(c.arena, if (js) "bridge/index.mjs" else "bridge/port.py");
    const src_dir = std.fs.path.dirname(u.source_abs) orelse ".";
    const rel = std.fs.path.relativeAlloc(c.arena, c.cwd, c.env, src_dir, binding_abs) catch return c.fail("out of memory", .{});
    std.mem.replaceScalar(u8, rel, '\\', '/');
    const spec = if (std.mem.startsWith(u8, rel, ".")) rel else std.fmt.allocPrint(c.arena, "./{s}", .{rel}) catch return c.fail("out of memory", .{});

    const rewritten = (if (js) rewriteJs(c.arena, original, m.function, spec, m.language == .typescript) else rewritePy(c.arena, original, m.function, rel)) catch |err| switch (err) {
        error.NotFound => return c.fail("cannot find the top-level definition of {s} in {s}", .{ m.function, c.rel(u.source_abs) }),
        error.OutOfMemory => return c.fail("out of memory", .{}),
    };

    if (args.has("dry-run")) {
        c.print("{s} would change like this:\n", .{c.rel(u.source_abs)});
        printChanges(c, original, rewritten);
        return 0;
    }

    // 1. The bridge must reproduce every recorded case on its own.
    const effects = diff.effectsWanted(c, u, args);
    const built = (try bridge.buildAndVerify(c, u, .{ .native = !args.has("no-native"), .effects = effects })) orelse return 1;
    if (!built.verified) {
        c.report("not integrating: the bridge does not reproduce every recorded case", .{});
        return 1;
    }

    // The bridge build can take time. Preserve edits made while it was running.
    const current = Io.Dir.cwd().readFileAlloc(c.io, u.source_abs, c.arena, .limited(16 << 20)) catch |err|
        return c.fail("cannot reread {s}: {s}", .{ c.rel(u.source_abs), @errorName(err) });
    if (!std.mem.eql(u8, current, original)) return c.fail("{s} changed while the bridge was being built. Retry integration.", .{c.rel(u.source_abs)});

    // 2. Save the backup and rollback record before touching the source.
    const backup_rel = std.fmt.allocPrint(c.arena, "{s}/original{s}", .{ record_dir, std.fs.path.extension(u.source_abs) }) catch return c.fail("out of memory", .{});
    const rec: Record = .{
        .source = m.source,
        .backup = backup_rel,
        .original_sha256 = &hash.of(original),
        .integrated_sha256 = &hash.of(rewritten),
    };
    var aw: Io.Writer.Allocating = .init(c.arena);
    json.Stringify.value(rec, .{ .whitespace = .indent_2 }, &aw.writer) catch return c.fail("out of memory", .{});
    aw.writer.writeByte('\n') catch return c.fail("out of memory", .{});
    const integration_dir = u.path(c.arena, record_dir);
    Io.Dir.cwd().createDir(c.io, integration_dir, .default_dir) catch |err|
        return c.fail("cannot create {s}: {s}", .{ c.rel(integration_dir), @errorName(err) });
    var keep_record = false;
    defer if (!keep_record) Io.Dir.cwd().deleteTree(c.io, integration_dir) catch |err|
        c.warn("could not remove {s}: {s}", .{ c.rel(integration_dir), @errorName(err) });
    try writeFile(c, u.path(c.arena, backup_rel), original);
    try writeFile(c, u.path(c.arena, record_dir ++ "/" ++ record_name), aw.written());

    // 3. Restore the source on any failed write or verification. Keep recovery
    // data if writing the original back also fails.
    var verified = false;
    keep_record = true;
    defer if (!verified) {
        if (writeFile(c, u.source_abs, original)) {
            keep_record = false;
            c.report("rolled back {s} to the original", .{c.rel(u.source_abs)});
        } else |_| {
            c.hint("the backup is available. Retry with `zig-anything integrate --rollback {s} --force`", .{c.rel(u.dir)});
        }
    };
    try writeFile(c, u.source_abs, rewritten);
    if (try verify(c, u, effects, args.positional[1..])) |why| {
        c.report("{s}", .{why});
        return 1;
    }
    verified = true;
    c.print("{s}integrated{s} {s} into {s}: callers now run the Zig port{s}\n", .{ c.s(.green), c.s(.reset), m.function, c.rel(u.source_abs), if (js and !args.has("no-native")) " (native addon, WebAssembly fallback)" else "" });
    c.print("  original kept as {s}__original; undo with: zig-anything integrate --rollback {s}\n", .{ m.function, c.rel(u.dir) });
    return 0;
}

/// Replays the recording through the rewritten source and runs the user's
/// test command. Returns why it failed, or null.
fn verify(c: *cli.Ctx, u: unit_mod.Unit, effects: bool, test_cmd: []const []const u8) cli.Reported!?[]const u8 {
    const cs = try cases_mod.load(c, u);
    const out_name = "integrated.jsonl";
    const r = try runtime.invoke(c, u, .run, u.path(c.arena, unit_mod.cases_name), u.workPath(c.arena, out_name), .{ .effects = effects });
    if (!r.ok) {
        c.out.flush() catch {};
        c.err.writeAll(r.stderr[r.stderr.len - @min(r.stderr.len, 2000) ..]) catch {};
        return "the rewritten source does not load";
    }
    const v = bridge.compareReplay(c, u, cs, out_name, effects);
    const ok = v.compared > 0 and v.matched == v.compared;
    c.print("{s}{d}/{d}{s} recorded cases match through the integrated {s}\n", .{ if (ok) c.s(.green) else c.s(.red), v.matched, v.compared, c.s(.reset), c.rel(u.source_abs) });
    if (!ok) return "the integrated source does not reproduce every recorded case";
    if (test_cmd.len > 0) {
        c.print("running {s}...\n", .{std.mem.join(c.arena, " ", test_cmd) catch "the tests"});
        c.out.flush() catch {};
        // Run where the user ran `integrate`, like they would run the tests.
        const t = try proc.run(c, test_cmd, .{ .timeout_s = u.cfg.config.timeout });
        if (!t.ok) {
            c.out.flush() catch {};
            c.err.writeAll(t.stdout[t.stdout.len - @min(t.stdout.len, 3000) ..]) catch {};
            c.err.writeAll(t.stderr[t.stderr.len - @min(t.stderr.len, 3000) ..]) catch {};
            return "the project's tests failed";
        }
        c.print("{s}tests passed{s}\n", .{ c.s(.green), c.s(.reset) });
    }
    return null;
}

fn rollback(c: *cli.Ctx, u: unit_mod.Unit, force: bool) !u8 {
    const rec = loadRecord(c, u) orelse return c.fail("{s} is not integrated (no {s}/{s})", .{ u.manifest.function, record_dir, record_name });
    const original = Io.Dir.cwd().readFileAlloc(c.io, u.path(c.arena, rec.backup), c.arena, .limited(16 << 20)) catch |err|
        return c.fail("cannot read the backup {s}: {s}", .{ c.rel(u.path(c.arena, rec.backup)), @errorName(err) });
    if (!std.mem.eql(u8, &hash.of(original), rec.original_sha256)) return c.fail("the backup {s} is damaged (its hash changed); restore from version control", .{c.rel(u.path(c.arena, rec.backup))});
    const current = Io.Dir.cwd().readFileAlloc(c.io, u.source_abs, c.arena, .limited(16 << 20)) catch null;
    const already_original = if (current) |text| std.mem.eql(u8, text, original) else false;
    if (!already_original and !force and (current == null or !std.mem.eql(u8, &hash.of(current.?), rec.integrated_sha256))) {
        c.hint("rolling back would discard those edits; pass --force to restore the original anyway", .{});
        return c.fail("{s} changed after it was integrated", .{c.rel(u.source_abs)});
    }
    if (!already_original) try writeFile(c, u.source_abs, original);
    const integration_dir = u.path(c.arena, record_dir);
    Io.Dir.cwd().deleteTree(c.io, integration_dir) catch |err|
        return c.fail("restored {s} but could not remove {s}: {s}", .{ c.rel(u.source_abs), c.rel(integration_dir), @errorName(err) });
    c.print("{s}rolled back{s} {s}: {s} runs the original again\n", .{ c.s(.green), c.s(.reset), c.rel(u.source_abs), u.manifest.function });
    return 0;
}

// ---------------------------------------------------------------- tests

test "rewrite an ES module" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\// helpers
        \\export function slugify(text) {
        \\  return text.toLowerCase();
        \\}
        \\export function title(t) { return slugify(t).toUpperCase(); }
        \\
    ;
    const out = try rewriteJs(a, src, "slugify", "../zig-port/slugify/bridge/index.mjs", false);
    try std.testing.expect(std.mem.startsWith(u8, out, "import { slugify } from '../zig-port/slugify/bridge/index.mjs';"));
    try std.testing.expect(std.mem.indexOf(u8, out, "\nfunction slugify__original(text) {") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "export function title(t) { return slugify(t)") != null);
    try std.testing.expect(std.mem.endsWith(u8, out, "export { slugify }; // zig-anything integrate\n"));
    // Arrow functions, defaults and TypeScript overloads.
    const ts = try rewriteJs(a, "export const f = (x: number): number => x;\nexport default function g(x) { return x; }\n", "f", "./b.mjs", false);
    try std.testing.expect(std.mem.indexOf(u8, ts, "\nconst f__original = (x: number)") != null);
    const d = try rewriteJs(a, "export default function g(x) { return x; }\n", "g", "./b.mjs", false);
    try std.testing.expect(std.mem.indexOf(u8, d, "\nfunction g__original(x)") != null);
    try std.testing.expect(std.mem.endsWith(u8, d, "export default g; // zig-anything integrate\n"));
    try std.testing.expectError(error.NotFound, rewriteJs(a, src, "missing", "./b.mjs", false));
    // CommonJS requires the CommonJS binding, after a leading 'use strict'.
    const cjs = try rewriteJs(a, "'use strict';\nfunction f(x) { return x; }\nmodule.exports = { f };\n", "f", "../bridge/index.mjs", false);
    try std.testing.expect(std.mem.startsWith(u8, cjs, "'use strict';\nconst { f } = require('../bridge/index.cjs'); // zig-anything integrate"));
    try std.testing.expect(std.mem.indexOf(u8, cjs, "\nfunction f__original(x) { return x; }\nmodule.exports = { f };\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, cjs, "export ") == null);
    const assigned = try rewriteJs(a, "exports.f = function (x) {\n  return x;\n};\n", "f", "./b.mjs", false);
    try std.testing.expect(std.mem.indexOf(u8, assigned, "exports.f = f; const f__original = function (x) {") != null);
    // An async original is bound to an async wrapper (typed in TypeScript).
    const as = try rewriteJs(a, "export async function f(x) {\n  return x;\n}\n", "f", "./b.mjs", false);
    try std.testing.expect(std.mem.startsWith(u8, as, "import { f as f__zig } from './b.mjs';"));
    try std.testing.expect(std.mem.indexOf(u8, as, "\nasync function f__original(x) {") != null);
    try std.testing.expect(std.mem.indexOf(u8, as, "async function f(...args) { return f__zig(...args); }") != null);
    try std.testing.expect(std.mem.endsWith(u8, as, "export { f }; // zig-anything integrate\n"));
    const as_ts = try rewriteJs(a, "export const f = async (x: number) => x;\n", "f", "./b.mjs", true);
    try std.testing.expect(std.mem.indexOf(u8, as_ts, "async function f(...args: Parameters<typeof f__zig>) { return f__zig(...args); }") != null);
    const as_cjs = try rewriteJs(a, "async function f(x) { return x; }\nmodule.exports = { f };\n", "f", "./b.mjs", false);
    try std.testing.expect(std.mem.startsWith(u8, as_cjs, "const { f: f__zig } = require('./b.cjs');"));
    // A shebang stays first.
    const sb = try rewriteJs(a, "#!/usr/bin/env node\nexport function f() {}\n", "f", "./b.mjs", false);
    try std.testing.expect(std.mem.startsWith(u8, sb, "#!/usr/bin/env node\nimport { f }"));
    // A name that only starts like the function is left alone.
    const pre = try rewriteJs(a, "export function fx() {}\nexport function f() {}\n", "f", "./b.mjs", false);
    try std.testing.expect(std.mem.indexOf(u8, pre, "export function fx() {}") != null);
}

test "rewrite a Python module" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\import math
        \\
        \\@cache
        \\def dist(a: str, b: str) -> int:
        \\    return abs(len(a) - len(b))
        \\
        \\
        \\def near(a: str, b: str) -> bool:
        \\    return dist(a, b) < 2
        \\
    ;
    const out = try rewritePy(a, src, "dist", "../zig-port/dist/bridge/port.py");
    // The loader goes above the decorator, the original is renamed, and the
    // name is bound right after the original's body.
    const loader = std.mem.indexOf(u8, out, "def _za_load_dist():").?;
    const deco = std.mem.indexOf(u8, out, "@cache\ndef dist__original(a: str, b: str) -> int:").?;
    const bind = std.mem.indexOf(u8, out, "dist = _za_load_dist()  # zig-anything integrate\n").?;
    const near = std.mem.indexOf(u8, out, "def near(").?;
    try std.testing.expect(loader < deco and deco < bind and bind < near);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"../zig-port/dist/bridge/port.py\"") != null);
    try std.testing.expectError(error.NotFound, rewritePy(a, src, "missing", "x"));
    // async def: the name is bound to an async wrapper around the port.
    const as = try rewritePy(a, "async def f(x):\n    return x\n\n\nprint(1)\n", "f", "p.py");
    try std.testing.expect(std.mem.indexOf(u8, as, "async def f__original(x):\n    return x\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, as, "_za_f_port = _za_load_f()\n\n\nasync def f(*args, **kwargs):  # zig-anything integrate: async, like the original\n    return _za_f_port(*args, **kwargs)\n") != null);
    // Windows line endings are kept.
    const crlf = try rewritePy(a, "def f(x):\r\n    return x\r\n\r\nprint(f(1))\r\n", "f", "p.py");
    try std.testing.expect(std.mem.indexOf(u8, crlf, "f = _za_load_f()  # zig-anything integrate\r\n\r\nprint(f(1))") != null);
    try std.testing.expect(std.mem.indexOf(u8, crlf, "\r\r") == null);
    for (crlf, 0..) |ch, i| if (ch == '\n') try std.testing.expect(i > 0 and crlf[i - 1] == '\r');
    const crlf_js = try rewriteJs(a, "export function f(x) {\r\n  return x;\r\n}\r\n", "f", "./b.mjs", false);
    for (crlf_js, 0..) |ch, i| if (ch == '\n') try std.testing.expect(i > 0 and crlf_js[i - 1] == '\r');
    // At the end of a file without a trailing newline.
    const tail = try rewritePy(a, "def f(x):\n    return x", "f", "p.py");
    try std.testing.expect(std.mem.endsWith(u8, tail, "    return x\nf = _za_load_f()  # zig-anything integrate\n"));
}
