//! JSON helpers shared by the recorder, differ and generator: semantic
//! equality of recorded values and a fast string escaper.

const std = @import("std");
const json = std.json;
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const CompareOptions = struct {
    /// Absolute-or-relative tolerance for floating point comparison.
    /// 0 means "the same f64 after parsing".
    tolerance: f64 = 0,
    /// Every number of the original is an IEEE double (JavaScript), so two
    /// integers are equal when they are the same double: JavaScript prints
    /// 2^56 - 8 as 72057594037927930, a Zig port as 72057594037927928.
    /// Off for Python, whose integers are exact.
    doubles: bool = false,
};

/// Numeric view of a JSON value, including `{"$num": ...}` tags.
fn asNumber(v: json.Value) ?f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        .object => |o| blk: {
            if (o.count() != 1) break :blk null;
            const t = o.get("$num") orelse break :blk null;
            if (t != .string) break :blk null;
            if (std.mem.eql(u8, t.string, "NaN")) break :blk std.math.nan(f64);
            if (std.mem.eql(u8, t.string, "Infinity")) break :blk std.math.inf(f64);
            if (std.mem.eql(u8, t.string, "-Infinity")) break :blk -std.math.inf(f64);
            break :blk null;
        },
        else => null,
    };
}

fn isNumeric(v: json.Value) bool {
    return switch (v) {
        .integer, .float, .number_string => true,
        .object => asNumber(v) != null,
        else => false,
    };
}

fn integerText(v: json.Value, buf: *[21]u8) ?[]const u8 {
    return switch (v) {
        .integer => |i| std.fmt.bufPrint(buf, "{d}", .{i}) catch unreachable,
        .number_string => |s| if (json.isNumberFormattedLikeAnInteger(s)) s else null,
        else => null,
    };
}

fn integerEqualsFloat(integer: []const u8, float: f64) bool {
    if (!std.math.isFinite(float) or @trunc(float) != float) return false;
    if (float >= -0x1p63 and float < 0x1p63) {
        const exact = std.fmt.parseInt(i64, integer, 10) catch return false;
        return exact == @as(i64, @intFromFloat(float));
    }
    // A finite f64 has at most 309 decimal integer digits.
    const max_len = 310; // Including the sign.
    if (integer.len > max_len) return false;
    const big = std.math.big;
    const limbs = comptime big.int.calcSetStringLimbCount(10, max_len);
    var int_buf: [limbs]big.Limb = undefined;
    var float_buf: [limbs]big.Limb = undefined;
    var exact: big.int.Mutable = .init(&int_buf, 0);
    exact.setString(10, integer) catch return false;
    var from_float: big.int.Mutable = .init(&float_buf, 0);
    _ = from_float.setFloat(float, .trunc);
    return exact.toConst().eql(from_float.toConst());
}

fn numbersEqual(a: f64, b: f64, tol: f64) bool {
    if (std.math.isNan(a) or std.math.isNan(b)) return std.math.isNan(a) and std.math.isNan(b);
    if (a == b) return true;
    if (tol == 0 or std.math.isInf(a) or std.math.isInf(b)) return false;
    const diff = @abs(a - b);
    return diff <= tol or diff <= tol * @max(@abs(a), @abs(b));
}

/// Semantic equality: numbers compare by value (so `1`, `1.0` and `1e0` are
/// equal), objects compare without regard to key order, and arrays compare
/// element-wise.
pub fn equal(a: json.Value, b: json.Value, opts: CompareOptions) bool {
    if (isNumeric(a) and isNumeric(b)) {
        if (a == .integer and b == .integer) {
            if (opts.doubles) return @as(f64, @floatFromInt(a.integer)) == @as(f64, @floatFromInt(b.integer));
            return a.integer == b.integer;
        }
        if (!opts.doubles) {
            var a_buf: [21]u8 = undefined;
            var b_buf: [21]u8 = undefined;
            const ai = integerText(a, &a_buf);
            const bi = integerText(b, &b_buf);
            if (ai != null and bi != null) return std.mem.eql(u8, ai.?, bi.?);
            if (opts.tolerance == 0) {
                if (ai) |s| return integerEqualsFloat(s, asNumber(b).?);
                if (bi) |s| return integerEqualsFloat(s, asNumber(a).?);
            }
        }
        return numbersEqual(asNumber(a).?, asNumber(b).?, opts.tolerance);
    }
    return switch (a) {
        .null => b == .null,
        .bool => |x| b == .bool and b.bool == x,
        .string => |x| b == .string and std.mem.eql(u8, x, b.string),
        .array => |x| blk: {
            if (b != .array or b.array.items.len != x.items.len) break :blk false;
            for (x.items, b.array.items) |l, r| {
                if (!equal(l, r, opts)) break :blk false;
            }
            break :blk true;
        },
        .object => |x| blk: {
            if (b != .object or b.object.count() != x.count()) break :blk false;
            var it = x.iterator();
            while (it.next()) |entry| {
                const other = b.object.get(entry.key_ptr.*) orelse break :blk false;
                if (!equal(entry.value_ptr.*, other, opts)) break :blk false;
            }
            break :blk true;
        },
        .integer, .float, .number_string => false,
    };
}

/// Writes `s` as a JSON string literal (UTF-8 passed through).
pub fn writeString(w: *Io.Writer, s: []const u8) Io.Writer.Error!void {
    try w.writeByte('"');
    var start: usize = 0;
    for (s, 0..) |c, i| {
        if (c >= 0x20 and c != '"' and c != '\\') continue;
        try w.writeAll(s[start..i]);
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => try w.print("\\u{x:0>4}", .{c}),
        }
        start = i + 1;
    }
    try w.writeAll(s[start..]);
    try w.writeByte('"');
}

/// Stringifies a value compactly into `a`.
pub fn stringify(a: Allocator, v: json.Value) ![]u8 {
    return json.Stringify.valueAlloc(a, v, .{});
}

/// Returns `s` shortened to at most `max` bytes (on a UTF-8 boundary) with an
/// ellipsis appended when truncated.
pub fn truncate(a: Allocator, s: []const u8, max: usize) ![]const u8 {
    if (s.len <= max) return s;
    var end = max;
    while (end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
    return std.fmt.allocPrint(a, "{s}…", .{s[0..end]});
}

/// A short type label used in record summaries.
pub fn kindName(v: json.Value) []const u8 {
    return switch (v) {
        .null => "null",
        .bool => "bool",
        .integer, .float, .number_string => "number",
        .string => "string",
        .array => "array",
        .object => if (asNumber(v) != null) "number" else "object",
    };
}

// ---------------------------------------------------------------- tests

fn p(a: Allocator, s: []const u8) !json.Value {
    return json.parseFromSliceLeaky(json.Value, a, s, .{});
}

test "numbers compare by value" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(equal(try p(a, "1"), try p(a, "1.0"), .{}));
    try std.testing.expect(equal(try p(a, "1e2"), try p(a, "100"), .{}));
    try std.testing.expect(!equal(try p(a, "0.1"), try p(a, "0.10000000000000002"), .{}));
    try std.testing.expect(equal(try p(a, "0.1"), try p(a, "0.10000000000000002"), .{ .tolerance = 1e-12 }));
    try std.testing.expect(equal(try p(a, "{\"$num\":\"NaN\"}"), try p(a, "{\"$num\":\"NaN\"}"), .{}));
    try std.testing.expect(!equal(try p(a, "{\"$num\":\"Infinity\"}"), try p(a, "1e308"), .{ .tolerance = 1 }));
    try std.testing.expect(equal(try p(a, "123456789012345678901234567890"), try p(a, "123456789012345678901234567890"), .{}));
    try std.testing.expect(!equal(try p(a, "9007199254740993"), try p(a, "9007199254740992"), .{}));
}

test "structural comparison" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(equal(try p(a, "{\"a\":1,\"b\":[true,null]}"), try p(a, "{\"b\":[true,null],\"a\":1.0}"), .{}));
    try std.testing.expect(!equal(try p(a, "{\"a\":1}"), try p(a, "{\"a\":1,\"b\":2}"), .{}));
    try std.testing.expect(!equal(try p(a, "[1,2]"), try p(a, "[2,1]"), .{}));
    try std.testing.expect(!equal(try p(a, "\"1\""), try p(a, "1"), .{}));
    try std.testing.expect(!equal(try p(a, "null"), try p(a, "false"), .{}));
    try std.testing.expect(equal(try p(a, "\"héllo\""), try p(a, "\"h\\u00e9llo\""), .{}));
}

test "writeString escapes control characters" {
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try writeString(&aw.writer, "a\"b\\c\nd\x01é");
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\nd\\u0001é\"", aw.written());
}

test "truncate respects UTF-8 boundaries" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("abc", try truncate(a, "abc", 10));
    try std.testing.expectEqualStrings("é…", try truncate(a, "éé", 3));
}

test "integers compare as doubles for JavaScript" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // JSON.stringify(2**56 - 8) and the exact value a Zig port prints.
    const js = try json.parseFromSliceLeaky(json.Value, a, "72057594037927930", .{});
    const zig = try json.parseFromSliceLeaky(json.Value, a, "72057594037927928", .{});
    try std.testing.expect(equal(js, zig, .{ .doubles = true }));
    try std.testing.expect(!equal(js, zig, .{}));
    const one = try json.parseFromSliceLeaky(json.Value, a, "1", .{});
    const two = try json.parseFromSliceLeaky(json.Value, a, "2", .{});
    try std.testing.expect(!equal(one, two, .{ .doubles = true }));
}

test "Python integers keep their precision at the i64 boundary and beyond" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const wide = try p(a, "9223372036854775808");
    const next = try p(a, "9223372036854775809");
    const largest_i64 = try p(a, "9223372036854775807");
    const as_float = try p(a, "9223372036854775808.0");
    try std.testing.expect(!equal(wide, next, .{}));
    try std.testing.expect(!equal(wide, largest_i64, .{}));
    try std.testing.expect(!equal(next, as_float, .{}));
    try std.testing.expect(equal(as_float, wide, .{}));
    try std.testing.expect(!equal(try p(a, "-9223372036854775810"), try p(a, "-9223372036854775809"), .{}));
    try std.testing.expect(equal(wide, next, .{ .doubles = true }));
    const power = @as(u256, 1) << 200;
    const floored: json.Value = .{ .float = 0x1p200 };
    try std.testing.expect(equal(try p(a, std.fmt.comptimePrint("{d}", .{power})), floored, .{}));
    try std.testing.expect(!equal(try p(a, std.fmt.comptimePrint("{d}", .{power + 1})), floored, .{}));
}
