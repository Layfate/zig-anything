//! Source languages, parameter types and their Zig spellings.

const std = @import("std");

pub const Language = enum {
    javascript,
    typescript,
    python,
    rust,
    ruby,
    java,
    c,
    php,
    csharp,
    kotlin,
    powershell,
    swift,

    /// Every file extension with a scanner, for messages.
    pub const extensions = ".js .mjs .cjs .jsx .ts .mts .cts .tsx .py .rs .rb .java .c .php .cs .kt .ps1 .psm1 .swift";

    pub fn fromPath(path: []const u8) ?Language {
        const ext = std.fs.path.extension(path);
        const table = .{
            .{ ".js", Language.javascript },  .{ ".mjs", Language.javascript },
            .{ ".cjs", Language.javascript }, .{ ".jsx", Language.javascript },
            .{ ".ts", Language.typescript },  .{ ".mts", Language.typescript },
            .{ ".cts", Language.typescript }, .{ ".tsx", Language.typescript },
            .{ ".py", Language.python },      .{ ".rs", Language.rust },
            .{ ".rb", Language.ruby },        .{ ".java", Language.java },
            .{ ".c", Language.c },            .{ ".php", Language.php },
            .{ ".cs", Language.csharp },      .{ ".kt", Language.kotlin },
            .{ ".ps1", Language.powershell }, .{ ".psm1", Language.powershell },
            .{ ".swift", Language.swift },
        };
        inline for (table) |entry| {
            if (std.ascii.eqlIgnoreCase(ext, entry[0])) return entry[1];
        }
        return null;
    }

    pub fn isJs(l: Language) bool {
        return l == .javascript or l == .typescript;
    }

    /// The name people write: "C#", not "csharp".
    pub fn displayName(l: Language) []const u8 {
        return switch (l) {
            .javascript => "JavaScript",
            .typescript => "TypeScript",
            .python => "Python",
            .rust => "Rust",
            .ruby => "Ruby",
            .java => "Java",
            .c => "C",
            .php => "PHP",
            .csharp => "C#",
            .kotlin => "Kotlin",
            .powershell => "PowerShell",
            .swift => "Swift",
        };
    }

    /// Code in one language can call the other directly: JavaScript with
    /// TypeScript, Java with Kotlin.
    pub fn interoperates(l: Language, other: Language) bool {
        const jvm = l == .java or l == .kotlin;
        return l == other or (l.isJs() and other.isJs()) or (jvm and (other == .java or other == .kotlin));
    }
};

/// The value shapes ZigAnything can generate inputs for and map to Zig.
pub const ParamType = enum {
    number,
    int,
    string,
    bool,
    number_array,
    int_array,
    string_array,
    /// One character, as a string of length one (`char` in Rust, Java, C#,
    /// Kotlin; `Character` in Swift).
    char,
    any,

    pub fn zigType(t: ParamType) []const u8 {
        return switch (t) {
            .number => "f64",
            .int => "i64",
            .string, .char => "[]const u8",
            .bool => "bool",
            .number_array => "[]const f64",
            .int_array => "[]const i64",
            .string_array => "[]const []const u8",
            .any => "std.json.Value",
        };
    }
};

pub const Param = struct {
    name: []const u8,
    type: ParamType = .any,
    optional: bool = false,
    /// The type as the source spells it ("&[f64]", "List<String>"), for
    /// languages whose recorder needs it to pass the argument.
    native: ?[]const u8 = null,
    /// Swift argument label, when the call must spell one.
    label: ?[]const u8 = null,
    /// Bounds for generated integers (and the elements of integer arrays),
    /// set from fixed-width types such as `u8`; edit them to narrow a domain.
    min: ?i64 = null,
    max: ?i64 = null,
};

pub const Function = struct {
    name: []const u8,
    params: []const Param,
    returns: ?ParamType = null,
    line: u32 = 0,
    exported: bool = true,
    is_async: bool = false,
    /// Has rest/variadic parameters, which are never passed by the recorder.
    variadic: bool = false,
    /// The return type as the source spells it, when the recorder needs it.
    returns_native: ?[]const u8 = null,
    /// Why this function cannot be a unit as written, if it cannot.
    unsupported: ?[]const u8 = null,
};

const zig_keywords = std.StaticStringMap(void).initComptime(.{
    .{"addrspace"}, .{"align"},    .{"allowzero"},   .{"and"},      .{"anyframe"},
    .{"anytype"},   .{"asm"},      .{"break"},       .{"callconv"}, .{"catch"},
    .{"comptime"},  .{"const"},    .{"continue"},    .{"defer"},    .{"else"},
    .{"enum"},      .{"errdefer"}, .{"error"},       .{"export"},   .{"extern"},
    .{"fn"},        .{"for"},      .{"if"},          .{"inline"},   .{"linksection"},
    .{"noalias"},   .{"noinline"}, .{"nosuspend"},   .{"opaque"},   .{"or"},
    .{"orelse"},    .{"packed"},   .{"pub"},         .{"resume"},   .{"return"},
    .{"struct"},    .{"suspend"},  .{"switch"},      .{"test"},     .{"threadlocal"},
    .{"try"},       .{"union"},    .{"unreachable"}, .{"var"},      .{"volatile"},
    .{"while"},     .{"type"},     .{"true"},        .{"false"},    .{"null"},
    .{"undefined"}, .{"std"},      .{"allocator"},
});

/// Writes `name` as a valid Zig identifier, quoting it when needed.
pub fn writeZigIdent(w: *std.Io.Writer, name: []const u8) std.Io.Writer.Error!void {
    var plain = name.len > 0 and !std.ascii.isDigit(name[0]) and !zig_keywords.has(name);
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') plain = false;
    }
    if (plain) return w.writeAll(name);
    try w.writeAll("@\"");
    for (name) |c| {
        if (c == '"' or c == '\\') try w.writeByte('\\');
        try w.writeByte(c);
    }
    try w.writeByte('"');
}

test "language from path" {
    try std.testing.expectEqual(Language.typescript, Language.fromPath("src/a.TS").?);
    try std.testing.expectEqual(Language.javascript, Language.fromPath("x.mjs").?);
    try std.testing.expectEqual(Language.python, Language.fromPath("pkg/mod.py").?);
    try std.testing.expectEqual(Language.csharp, Language.fromPath("Text.cs").?);
    try std.testing.expectEqual(Language.powershell, Language.fromPath("tools/mod.psm1").?);
    try std.testing.expectEqual(@as(?Language, null), Language.fromPath("main.go"));
    // The list shown to users covers exactly what fromPath accepts.
    var it = std.mem.tokenizeScalar(u8, Language.extensions, ' ');
    var seen: std.EnumSet(Language) = .empty;
    while (it.next()) |ext| {
        var buf: [16]u8 = undefined;
        seen.insert(Language.fromPath(try std.fmt.bufPrint(&buf, "x{s}", .{ext})).?);
    }
    try std.testing.expectEqual(@typeInfo(Language).@"enum".field_names.len, seen.count());
}

test "zig identifiers are quoted when needed" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try writeZigIdent(&aw.writer, "type");
    try aw.writer.writeByte(' ');
    try writeZigIdent(&aw.writer, "fooBar");
    try aw.writer.writeByte(' ');
    try writeZigIdent(&aw.writer, "$el");
    try std.testing.expectEqualStrings("@\"type\" fooBar @\"$el\"", aw.written());
}
