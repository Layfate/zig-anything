//! The typed call at the end of a compiled recorder: Rust, C and Swift have
//! no reflection that could call a function by name, so the argument
//! struct, its decoding and the call itself are generated from the types
//! the scanner copied out of the source (`native` in unit.json).

const std = @import("std");
const lang = @import("../lang.zig");
const Manifest = @import("../unit.zig").Manifest;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

fn startsWith(s: []const u8, p: []const u8) bool {
    return std.mem.startsWith(u8, s, p);
}

fn eq(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

// ------------------------------------------------------------------- Rust

const RustParam = struct {
    /// The type stored in `Args`.
    type: []const u8,
    how: enum { copy, reference_mut, take },
};

fn rustParam(a: Allocator, native: []const u8) !RustParam {
    if (startsWith(native, "&mut")) {
        var t = std.mem.trimStart(u8, native["&mut".len..], " ");
        // `&mut [T]` borrows from a Vec, `&mut str` from a String.
        if (t.len > 2 and t[0] == '[' and std.mem.indexOfScalar(u8, t, ';') == null) {
            t = try std.fmt.allocPrint(a, "Vec<{s}>", .{t[1 .. t.len - 1]});
        } else if (eq(t, "str")) t = "String";
        return .{ .type = try rustStatic(a, t), .how = .reference_mut };
    }
    if (startsWith(native, "impl ")) return .{ .type = "String", .how = .take };
    if (startsWith(native, "Cow<")) return .{ .type = "std::borrow::Cow<'static, str>", .how = .take };
    const t = try rustStatic(a, native);
    return .{ .type = t, .how = if (rustCopy(native)) .copy else .take };
}

/// Shared references live for the whole run: `&str` -> `&'static str`.
fn rustStatic(a: Allocator, t: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (t) |ch| {
        try out.append(a, ch);
        if (ch == '&') try out.appendSlice(a, "'static ");
    }
    return out.items;
}

fn rustCopy(t: []const u8) bool {
    if (startsWith(t, "&")) return true;
    if (startsWith(t, "Option<")) return rustCopy(t["Option<".len .. t.len - 1]);
    for ([_][]const u8{ "f64", "f32", "bool", "char", "i8", "i16", "i32", "i64", "i128", "isize", "u8", "u16", "u32", "u64", "u128", "usize" }) |s| if (eq(t, s)) return true;
    return false;
}

pub fn rust(a: Allocator, m: Manifest) ![]const u8 {
    var aw: Writer.Allocating = .init(a);
    const w = &aw.writer;
    const params = try a.alloc(RustParam, m.params.len);
    for (params, m.params) |*p, mp| p.* = try rustParam(a, mp.native orelse "()");

    try w.writeAll("#[derive(Clone)]\nstruct Args {\n");
    for (params, 0..) |p, i| {
        try w.print("    p{d}: {s},\n", .{ i, p.type });
        if (p.how == .take) try w.print("    o{d}: Option<{s}>,\n", .{ i, p.type });
    }
    try w.print("}}\n\nfn decode_args(v: &[Json]) -> Result<Args, String> {{\n    if v.len() != {d} {{\n        return Err(format!(\"{{}} argument(s) for {d} parameter(s)\", v.len()));\n    }}\n", .{ params.len, params.len });
    for (params, 0..) |p, i| try w.print("    let p{d}: {s} = arg(v, {d})?;\n", .{ i, p.type, i });
    try w.writeAll("    Ok(Args {\n");
    for (params, 0..) |p, i| {
        if (p.how == .take) try w.print("        o{d}: Some(p{d}.clone()),\n", .{ i, i });
        try w.print("        p{d},\n", .{i});
    }
    try w.writeAll("    })\n}\n\n/// By-value arguments for the next call.\nfn refresh(a: &mut Args, from: &Args) {\n");
    for (params, 0..) |p, i| if (p.how == .take) try w.print("    a.o{d} = Some(from.p{d}.clone());\n", .{ i, i });
    try w.writeAll("}\n\nfn after_case(a: &Args) -> String {\n    let parts: Vec<String> = vec![");
    for (0..params.len) |i| try w.print("{s}a.p{d}.json()", .{ if (i > 0) ", " else "", i });
    try w.writeAll("];\n    format!(\"[{}]\", parts.join(\",\"))\n}\n\n");

    var call: Writer.Allocating = .init(a);
    try call.writer.print("unsafe {{ za_target::{s}(", .{m.function});
    for (params, 0..) |p, i| {
        if (i > 0) try call.writer.writeAll(", ");
        switch (p.how) {
            .copy => try call.writer.print("a.p{d}", .{i}),
            .reference_mut => try call.writer.print("&mut a.p{d}", .{i}),
            .take => try call.writer.print("a.o{d}.take().unwrap()", .{i}),
        }
    }
    try call.writer.writeAll(") }");
    try w.print(
        \\fn run_case(a: &mut Args) -> String {{
        \\    let result = W({s});
        \\    let text = (&result).outcome();
        \\    text
        \\}}
        \\
        \\fn bench_case(a: &mut Args) {{
        \\    let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {{
        \\        std::hint::black_box({s});
        \\    }}));
        \\}}
        \\
    , .{ call.written(), call.written() });
    return aw.written();
}

// ---------------------------------------------------------------------- C

const CParam = struct {
    /// Element type for arrays, the full type for scalars.
    base: []const u8,
    kind: enum { scalar, string, array, strings },
    /// Type of the length argument that follows the pointer.
    length: ?[]const u8,
    type: lang.ParamType,
};

fn cParam(p: lang.Param) CParam {
    var native = p.native orelse "int";
    var length: ?[]const u8 = null;
    if (std.mem.indexOfScalar(u8, native, ',')) |i| {
        length = std.mem.trim(u8, native[i + 1 ..], " ");
        native = native[0..i];
    }
    if (startsWith(native, "const ")) native = native["const ".len..];
    const base = std.mem.trimEnd(u8, native, "* ");
    const stars = std.mem.countScalar(u8, native, '*');
    return .{
        .base = base,
        .length = length,
        .kind = if (stars == 0) .scalar else if (!eq(base, "char")) .array else if (stars == 1) .string else .strings,
        .type = p.type,
    };
}

fn cDecode(w: *Writer, p: CParam, elem: lang.ParamType, target: []const u8, value: []const u8) !void {
    switch (elem) {
        .int => try w.print("{s} = ZA_INT_ARG({s}, {s});\n", .{ target, p.base, value }),
        .bool => try w.print("{s} = za_bool({s});\n", .{ target, value }),
        // `any` is a typedef or enum: pass a number.
        else => try w.print("{s} = ({s})za_num({s});\n", .{ target, p.base, value }),
    }
}

pub fn c(a: Allocator, m: Manifest) ![]const u8 {
    var aw: Writer.Allocating = .init(a);
    const w = &aw.writer;
    try w.writeAll("struct za_args {\n    char za_unused;\n");
    for (m.params, 0..) |mp, i| {
        const p = cParam(mp);
        try w.print("    {s} {s}p{d};\n", .{ p.base, switch (p.kind) {
            .scalar => "",
            .string, .array => "*",
            .strings => "**",
        }, i });
        if (p.length) |l| try w.print("    {s} n{d};\n", .{ l, i });
    }
    try w.print(
        \\}};
        \\
        \\static za_args *za_new(size_t n) {{ return za_alloc(n * sizeof(za_args)); }}
        \\static za_args *za_at(za_args *a, size_t i) {{ return a + i; }}
        \\
        \\static void za_decode(za_args *a, const za_json *v, size_t n) {{
        \\    if (n != {d}) za_fail("case %zu: %zu argument(s) for {d} parameter(s)", za_case_no, n);
        \\
    , .{ m.params.len, m.params.len });
    for (m.params, 0..) |mp, i| {
        const p = cParam(mp);
        const target = try std.fmt.allocPrint(a, "a->p{d}", .{i});
        const value = try std.fmt.allocPrint(a, "&v[{d}]", .{i});
        try w.print("    za_arg_no = {d};\n    ", .{i + 1});
        switch (p.kind) {
            .scalar => try cDecode(w, p, p.type, target, value),
            .string => {
                try w.print("{s} = za_str({s}, {d});\n", .{ target, value, @intFromBool(p.length != null) });
                if (p.length) |l| try w.print("    a->n{d} = ({s})(v[{d}].kind == ZA_STR ? v[{d}].len : 0);\n", .{ i, l, i, i });
            },
            .array, .strings => {
                try w.print("a->n{d} = ({s})za_arr({s})->len;\n    {s} = za_alloc(v[{d}].len * sizeof *{s});\n    for (size_t i = 0; i < v[{d}].len; i++) ", .{ i, p.length orelse "size_t", value, target, i, target, i });
                const item = try std.fmt.allocPrint(a, "a->p{d}[i]", .{i});
                const from = try std.fmt.allocPrint(a, "&v[{d}].items[i]", .{i});
                if (p.kind == .strings) {
                    try w.print("{s} = za_str({s}, 0);\n", .{ item, from });
                } else try cDecode(w, p, if (p.type == .number_array) .number else .int, item, from);
            },
        }
    }
    // Called through a volatile pointer: the compiler can neither inline the
    // original into the benchmark loop nor drop a call whose result is unused.
    try w.print("}}\n\nstatic __typeof__(&{s}) volatile za_function = &{s};\n\nstatic void za_call(za_args *a, za_buf *out) {{\n    ", .{ m.function, m.function });
    const returns = m.returns_native orelse "int";
    const is_void = eq(returns, "void");
    if (!is_void) try w.print("{s} r = ", .{returns});
    try w.writeAll("za_function(");
    for (m.params, 0..) |mp, i| {
        const p = cParam(mp);
        if (i > 0) try w.writeAll(", ");
        // `char **` does not convert to `const char **` implicitly.
        if (p.kind == .strings) try w.writeAll("(void *)");
        try w.print("a->p{d}", .{i});
        if (p.length != null) try w.print(", a->n{d}", .{i});
    }
    try w.print(");\n    if (out) {s};\n}}\n\nstatic void za_after(const za_args *a, za_buf *out) {{\n    za_puts(out, \"[\");\n", .{if (is_void) "za_puts(out, \"null\")" else "ZA_ENC(out, r)"});
    for (m.params, 0..) |mp, i| {
        const p = cParam(mp);
        if (i > 0) try w.writeAll("    za_puts(out, \",\");\n");
        switch (p.kind) {
            .scalar, .string => try w.print("    ZA_ENC(out, a->p{d});\n", .{i}),
            .array, .strings => try w.print("    ZA_LIST(out, (size_t)a->n{d}, ZA_ENC(out, a->p{d}[i]));\n", .{ i, i }),
        }
    }
    try w.writeAll("    za_puts(out, \"]\");\n}\n");
    return aw.written();
}

// ------------------------------------------------------------------- Swift

pub fn swift(a: Allocator, m: Manifest) ![]const u8 {
    var aw: Writer.Allocating = .init(a);
    const w = &aw.writer;
    try w.writeAll("struct ZaArgs {\n");
    for (m.params, 0..) |p, i| {
        var t = p.native orelse "Int";
        if (startsWith(t, "inout")) t = std.mem.trimStart(u8, t["inout".len..], " ");
        try w.print("    var p{d}: {s}\n", .{ i, t });
    }
    try w.print("}}\n\nfunc zaDecode(_ v: [ZaJson], _ line: Int) -> ZaArgs {{\n    if v.count != {d} {{ zaFail(\"case \\(line): \\(v.count) argument(s) for {d} parameter(s)\") }}\n    return ZaArgs(", .{ m.params.len, m.params.len });
    for (0..m.params.len) |i| try w.print("{s}p{d}: zaArg(v, {d}, line)", .{ if (i > 0) ", " else "", i, i });
    try w.writeAll(")\n}\n\nfunc zaAfter(_ a: ZaArgs) -> String {\n    let parts: [String] = [");
    for (0..m.params.len) |i| try w.print("{s}zaEncode(a.p{d})", .{ if (i > 0) ", " else "", i });
    try w.writeAll("]\n    return \"[\" + parts.joined(separator: \",\") + \"]\"\n}\n\n");
    var call: Writer.Allocating = .init(a);
    try call.writer.print("{s}(", .{m.function});
    for (m.params, 0..) |p, i| {
        if (i > 0) try call.writer.writeAll(", ");
        if (p.label) |l| try call.writer.print("{s}: ", .{l});
        try call.writer.print("{s}a.p{d}", .{ if (startsWith(p.native orelse "", "inout")) "&" else "", i });
    }
    try call.writer.writeAll(")");
    try w.print(
        \\func zaCall(_ a: inout ZaArgs) throws -> String {{ zaEncode(try {s}) }}
        \\func zaBench(_ a: inout ZaArgs) {{ zaSink(try? {s}) }}
        \\
        \\zaMain()
        \\
    , .{ call.written(), call.written() });
    return aw.written();
}

// ------------------------------------------------------------------- tests

fn expectContains(text: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, text, needle) != null) return;
    std.debug.print("missing: {s}\nin:\n{s}\n", .{ needle, text });
    return error.TestUnexpectedResult;
}

test "rust calls: borrowed, mutable and owned arguments" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const text = try rust(arena.allocator(), .{ .name = "f", .function = "f", .params = &.{
        .{ .name = "a", .native = "&[&str]" },
        .{ .name = "b", .native = "&mut[f64]" },
        .{ .name = "c", .native = "Vec<String>" },
        .{ .name = "d", .native = "Option<&str>" },
    } });
    try expectContains(text, "p0: &'static [&'static str],");
    try expectContains(text, "p1: Vec<f64>,");
    try expectContains(text, "o2: Option<Vec<String>>,");
    try expectContains(text, "za_target::f(a.p0, &mut a.p1, a.o2.take().unwrap(), a.p3)");
}

test "c calls: lengths follow their pointers" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const text = try c(arena.allocator(), .{ .name = "f", .function = "f", .returns_native = "double", .params = &.{
        .{ .name = "xs", .type = .number_array, .native = "const double*,size_t" },
        .{ .name = "s", .type = .string, .native = "const char*" },
        .{ .name = "n", .type = .int, .native = "unsigned int" },
    } });
    try expectContains(text, "double r = za_function(a->p0, a->n0, a->p1, a->p2);");
    try expectContains(text, "a->p2 = ZA_INT_ARG(unsigned int, &v[2]);");
}

test "swift calls: labels and inout" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const text = try swift(arena.allocator(), .{ .name = "f", .function = "f", .params = &.{
        .{ .name = "xs", .native = "inout[Double]" },
        .{ .name = "k", .native = "Double", .label = "by" },
    } });
    try expectContains(text, "var p0: [Double]\n");
    try expectContains(text, "zaEncode(try f(&a.p0, by: a.p1))");
}
