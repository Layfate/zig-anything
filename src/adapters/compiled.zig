//! Rust, C, Java, Kotlin, C# and Swift: the original is compiled together
//! with its recorder into <unit>/.za/original/.
//!
//! The result is rebuilt by every zig-anything command that runs the
//! original (once per command), because the original may include, import or
//! link files zig-anything does not know about.

const std = @import("std");
const builtin = @import("builtin");
const Adapter = @import("../adapter.zig").Adapter;
const calls = @import("calls.zig");
const cli = @import("../cli.zig");
const config = @import("../config.zig");
const proc = @import("../proc.zig");
const unit_mod = @import("../unit.zig");
const scripts = @import("scripts.zig");
const Io = std.Io;
const Unit = unit_mod.Unit;

const scanner = scripts.scanner;
const configured = scripts.configured;

/// Units built by this process. Units outlive the per-unit arenas of
/// `gate --all`, so the keys do too.
var built: std.StringHashMapUnmanaged(void) = .empty;

const Build = struct {
    c: *cli.Ctx,
    u: Unit,
    ad: *const Adapter,
    /// Absolute path of the original.
    source: []const u8,
    /// <unit>/.za/original
    dir: []const u8,

    /// The second value is false when this process has already built it.
    fn start(c: *cli.Ctx, u: Unit, ad: *const Adapter, source: []const u8) cli.Reported!struct { Build, bool } {
        const dir = u.workPath(c.arena, "original");
        const b: Build = .{ .c = c, .u = u, .ad = ad, .source = source, .dir = dir };
        if (built.contains(dir)) return .{ b, false };
        // Nothing of an earlier build may be mistaken for this one.
        Io.Dir.cwd().deleteTree(c.io, dir) catch |err| return c.fail("cannot empty {s}: {s}", .{ c.rel(dir), @errorName(err) });
        Io.Dir.cwd().createDirPath(c.io, dir) catch |err| return c.fail("cannot create {s}: {s}", .{ dir, @errorName(err) });
        return .{ b, true };
    }

    fn finish(b: Build) cli.Reported!void {
        const gpa = std.heap.page_allocator;
        const key = gpa.dupe(u8, b.dir) catch return b.oom();
        built.put(gpa, key, {}) catch return b.oom();
    }

    fn oom(b: Build) cli.Reported {
        return b.c.fail("out of memory", .{});
    }

    fn path(b: Build, name: []const u8) cli.Reported![]const u8 {
        return std.fs.path.join(b.c.arena, &.{ b.dir, name }) catch b.oom();
    }

    fn write(b: Build, name: []const u8, parts: []const []const u8) cli.Reported![]const u8 {
        const p = try b.path(name);
        const data = std.mem.concat(b.c.arena, u8, parts) catch return b.oom();
        Io.Dir.cwd().writeFile(b.c.io, .{ .sub_path = p, .data = data }) catch |err|
            return b.c.fail("cannot write {s}: {s}", .{ p, @errorName(err) });
        return p;
    }

    fn fmt(b: Build, comptime f: []const u8, args: anytype) cli.Reported![]const u8 {
        return std.fmt.allocPrint(b.c.arena, f, args) catch b.oom();
    }

    fn concat(b: Build, parts: []const []const []const u8) cli.Reported![]const []const u8 {
        return std.mem.concat(b.c.arena, []const u8, parts) catch b.oom();
    }

    /// "sources" from zig-anything.json, without the original itself.
    fn extraSources(b: Build) cli.Reported![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (b.u.cfg.config.sources) |s| {
            const full = std.fs.path.resolveAlloc(b.c.arena, &.{ b.u.cfg.root, s }) catch return b.oom();
            const same_language = std.ascii.eqlIgnoreCase(std.fs.path.extension(full), std.fs.path.extension(b.source));
            if (std.mem.eql(u8, full, b.source) or !same_language) continue;
            Io.Dir.cwd().access(b.c.io, full, .{}) catch return b.c.fail("\"sources\" in {s} names {s}, which does not exist", .{ config.file_name, b.c.rel(full) });
            out.append(b.c.arena, full) catch return b.oom();
        }
        return out.items;
    }

    /// Runs one compiler step. `ours` says that the step compiles generated
    /// code, so an error there is about the function's types.
    fn step(b: Build, argv: []const []const u8, ours: bool, hint: []const u8) cli.Reported!proc.Result {
        const c = b.c;
        const env = c.arena.create(std.process.Environ.Map) catch return b.oom();
        env.* = c.env.clone(c.arena) catch return b.oom();
        for (b.ad.env) |e| env.put(e.name, e.value) catch return b.oom();
        const r = try proc.run(c, argv, .{ .cwd = b.dir, .timeout_s = b.u.cfg.config.timeout, .environ_map = env, .missing_hint = hint });
        if (r.ok) return r;
        c.out.flush() catch {};
        for ([_][]const u8{ r.stdout, r.stderr }) |text| {
            const shown = text[0..@min(text.len, 6000)];
            c.err.writeAll(shown) catch {};
            if (shown.len > 0 and shown[shown.len - 1] != '\n') c.err.writeByte('\n') catch {};
        }
        if (ours) c.hint("if the errors are in the generated call, '{s}' uses a type the recorder cannot pass or print; wrap it in a function that takes and returns plain values", .{b.u.manifest.function});
        return c.fail("could not compile {s} with `{s}`", .{ c.rel(b.source), argv[0] });
    }
};

// ------------------------------------------------------------------- Rust

fn launchRust(c: *cli.Ctx, u: Unit, ad: *const Adapter, source: []const u8) cli.Reported![]const []const u8 {
    const b, const needed = try Build.start(c, u, ad, source);
    const exe = try b.path("recorder" ++ proc.exe_suffix);
    if (needed) {
        const rustc = u.cfg.config.rustc;
        const own_edition = for (rustc) |x| {
            if (std.mem.startsWith(u8, x, "--edition")) break true;
        } else false;
        const base = try b.concat(&.{ rustc, if (own_edition) &.{} else &.{"--edition=2021"}, &.{ "-O", "--cap-lints", "allow", "--out-dir", "." } });
        const driver = try b.write(ad.recorder_name, &.{ ad.recorder, calls.rust(c.arena, u.manifest) catch return b.oom() });
        _ = try b.step(try b.concat(&.{ base, &.{ "--crate-type=rlib", "--crate-name=za_target", source } }), false, ad.missing_hint);
        // Link the C runtime the usual way; only the original is under test.
        _ = try b.step(try b.concat(&.{ base, &.{ "--crate-type=bin", "--crate-name=recorder", "--extern", "za_target=libza_target.rlib", driver } }), true, ad.missing_hint);
        try b.finish();
    }
    return b.concat(&.{&.{exe}});
}

pub const rust: Adapter = .{
    .captures_output = false,
    .runtime = "rust",
    .recorder_name = "record.rs",
    .recorder = @embedFile("../assets/record.rs"),
    .command = configured("rustc"),
    .env = &.{},
    .missing_hint = "install Rust from https://rustup.rs, or set ZIG_ANYTHING_RUSTC / \"rustc\" in zig-anything.json",
    .scan = scanner(.rust),
    .requires_export = true,
    .typed = true,
    .resumable = true,
    .launch = launchRust,
};

// ---------------------------------------------------------------------- C

fn launchC(c: *cli.Ctx, u: Unit, ad: *const Adapter, source: []const u8) cli.Reported![]const []const u8 {
    const b, const needed = try Build.start(c, u, ad, source);
    const exe = try b.path("recorder" ++ proc.exe_suffix);
    if (needed) {
        const cfg = u.cfg.config;
        const cc: []const []const u8 = if (cfg.cc.len > 0) cfg.cc else try b.concat(&.{ &.{ cfg.zig, "cc" }, &.{"-fno-sanitize=all"} });
        const include = c.arena.dupe(u8, source) catch return b.oom();
        std.mem.replaceScalar(u8, include, '\\', '/');
        const driver = try b.write(ad.recorder_name, &.{
            "#define main za_original_main\n#include \"", include,                                           "\"\n#undef main\n",
            ad.recorder,                                  calls.c(c.arena, u.manifest) catch return b.oom(),
        });
        const inc = try b.fmt("-I{s}", .{std.fs.path.dirname(source) orelse "."});
        _ = try b.step(try b.concat(&.{ cc, &.{ "-O2", "-w", inc, driver }, try b.extraSources(), &.{ "-o", exe }, if (builtin.os.tag == .windows) &.{} else &.{"-lm"} }), true, ad.missing_hint);
        try b.finish();
    }
    return b.concat(&.{&.{exe}});
}

fn cCommand(cfg: config.Config) []const []const u8 {
    return if (cfg.cc.len > 0) cfg.cc else &.{ "zig", "cc" };
}

pub const c_lang: Adapter = .{
    .captures_output = false,
    .runtime = "c",
    .recorder_name = "record.c",
    .recorder = @embedFile("../assets/record.c"),
    .command = cCommand,
    .env = &.{},
    .missing_hint = "set ZIG / \"zig\" (C is compiled with `zig cc`), or name a C compiler with ZIG_ANYTHING_CC / \"cc\" in zig-anything.json",
    .scan = scanner(.c),
    .requires_export = false,
    .typed = true,
    .resumable = true,
    .launch = launchC,
};

// --------------------------------------------------------- Java and Kotlin

const java_recorder = @embedFile("../assets/ZaRecord.java");
const javac_hint = "install a JDK 11+, or set ZIG_ANYTHING_JAVAC / \"javac\" in zig-anything.json";

/// The directory that holds the source's package tree.
fn sourceRoot(b: Build) []const u8 {
    const dir = std.fs.path.dirname(b.source) orelse ".";
    const text = Io.Dir.cwd().readFileAlloc(b.c.io, b.source, b.c.arena, .limited(64 << 20)) catch return dir;
    var lines = std.mem.splitScalar(u8, text, '\n');
    const package = while (lines.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r;");
        if (std.mem.startsWith(u8, t, "package ")) break std.mem.trim(u8, t["package ".len..], " ");
    } else return dir;
    // a.b.C lives in <root>/a/b: walk up while the names agree.
    var root = dir;
    var it = std.mem.splitBackwardsScalar(u8, package, '.');
    while (it.next()) |part| {
        if (!std.mem.eql(u8, std.fs.path.basename(root), part)) return dir;
        root = std.fs.path.dirname(root) orelse return dir;
    }
    return root;
}

fn javaCommand(b: Build, class_path: []const u8) cli.Reported![]const []const u8 {
    return b.concat(&.{ b.u.cfg.config.java, &.{ "-cp", class_path, "-Dfile.encoding=UTF-8", "-Dline.separator=\n", "ZaRecord" } });
}

fn launchJava(ctx: *cli.Ctx, u: Unit, ad: *const Adapter, source: []const u8) cli.Reported![]const []const u8 {
    const b, const needed = try Build.start(ctx, u, ad, source);
    const classes = try b.path("classes");
    if (needed) {
        const driver = try b.write("ZaRecord.java", &.{ad.recorder});
        const flags = [_][]const u8{ "-nowarn", "-proc:none", "-encoding", "UTF-8", "-d", classes, "-sourcepath", sourceRoot(b), driver, source };
        _ = try b.step(try b.concat(&.{ u.cfg.config.javac, &flags, try b.extraSources() }), false, javac_hint);
        try b.finish();
    }
    return javaCommand(b, classes);
}

pub const java: Adapter = .{
    .runtime = "java",
    .recorder_name = "ZaRecord.java",
    .recorder = java_recorder,
    .command = configured("java"),
    .env = &.{},
    .missing_hint = "install a JDK 11+, or set ZIG_ANYTHING_JAVA / \"java\" in zig-anything.json",
    .scan = scanner(.java),
    .requires_export = false,
    .typed = true,
    .resumable = true,
    .launch = launchJava,
};

fn launchKotlin(ctx: *cli.Ctx, u: Unit, ad: *const Adapter, source: []const u8) cli.Reported![]const []const u8 {
    const b, const needed = try Build.start(ctx, u, ad, source);
    const classes = try b.path("classes");
    const jar = try b.path("original.jar");
    if (needed) {
        const driver = try b.write("ZaRecord.java", &.{ad.recorder});
        _ = try b.step(try b.concat(&.{ u.cfg.config.kotlinc, &.{ "-nowarn", "-include-runtime", "-d", jar, source }, try b.extraSources() }), false, "install the Kotlin compiler (kotlinc), or set ZIG_ANYTHING_KOTLINC / \"kotlinc\" in zig-anything.json");
        _ = try b.step(try b.concat(&.{ u.cfg.config.javac, &.{ "-nowarn", "-proc:none", "-encoding", "UTF-8", "-d", classes, driver } }), false, javac_hint);
        try b.finish();
    }
    return javaCommand(b, try b.fmt("{s}{c}{s}", .{ classes, std.fs.path.delimiter, jar }));
}

pub const kotlin: Adapter = .{
    .runtime = "kotlin",
    .recorder_name = "ZaRecord.java",
    .recorder = java_recorder,
    .command = configured("java"),
    .env = &.{},
    .missing_hint = java.missing_hint,
    .scan = scanner(.kotlin),
    .requires_export = false,
    .typed = true,
    .resumable = true,
    .launch = launchKotlin,
};

// --------------------------------------------------------------------- C#

fn xmlEscape(b: Build, s: []const u8) cli.Reported![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |ch| switch (ch) {
        '&' => out.appendSlice(b.c.arena, "&amp;") catch return b.oom(),
        '<' => out.appendSlice(b.c.arena, "&lt;") catch return b.oom(),
        '"' => out.appendSlice(b.c.arena, "&quot;") catch return b.oom(),
        else => out.append(b.c.arena, ch) catch return b.oom(),
    };
    return out.items;
}

fn launchCsharp(ctx: *cli.Ctx, u: Unit, ad: *const Adapter, source: []const u8) cli.Reported![]const []const u8 {
    const b, const needed = try Build.start(ctx, u, ad, source);
    const dll = try b.path("out/recorder.dll");
    if (needed) {
        _ = try b.write("ZaRecord.cs", &.{ad.recorder});
        var items: std.ArrayList(u8) = .empty;
        for (try b.concat(&.{ &.{source}, try b.extraSources() })) |s|
            items.print(ctx.arena, "    <Compile Include=\"{s}\" />\n", .{try xmlEscape(b, s)}) catch return b.oom();
        const project = try b.write("recorder.csproj", &.{
            \\<Project Sdk="Microsoft.NET.Sdk">
            \\  <PropertyGroup>
            \\    <OutputType>Exe</OutputType>
            \\    <TargetFramework>net$(BundledNETCoreAppTargetFrameworkVersion)</TargetFramework>
            \\    <StartupObject>ZaRecord</StartupObject>
            \\    <EnableDefaultCompileItems>false</EnableDefaultCompileItems>
            \\    <ImplicitUsings>enable</ImplicitUsings>
            \\    <Nullable>annotations</Nullable>
            \\    <AllowUnsafeBlocks>true</AllowUnsafeBlocks>
            \\    <UseAppHost>false</UseAppHost>
            \\    <SatelliteResourceLanguages>en</SatelliteResourceLanguages>
            \\    <TreatWarningsAsErrors>false</TreatWarningsAsErrors>
            \\    <WarningLevel>0</WarningLevel>
            \\  </PropertyGroup>
            \\  <ItemGroup>
            \\    <Compile Include="ZaRecord.cs" />
            \\
            ,
            items.items,
            "  </ItemGroup>\n</Project>\n",
        });
        // Build settings of the surrounding repository do not apply here.
        for ([_][]const u8{ "Directory.Build.props", "Directory.Build.targets", "Directory.Packages.props" }) |name| _ = try b.write(name, &.{"<Project />\n"});
        // No build servers: they would outlive this command.
        _ = try b.step(try b.concat(&.{ u.cfg.config.dotnet, &.{
            "build",   project,            "-c",                            "Release",        "-o", try b.path("out"), "-v", "quiet",
            "-nologo", "-nodeReuse:false", "-p:UseSharedCompilation=false", "-clp:NoSummary",
        } }), false, ad.missing_hint);
        try b.finish();
    }
    return b.concat(&.{ u.cfg.config.dotnet, &.{ "exec", dll } });
}

pub const csharp: Adapter = .{
    .runtime = "dotnet",
    .recorder_name = "ZaRecord.cs",
    .recorder = @embedFile("../assets/ZaRecord.cs"),
    .command = configured("dotnet"),
    .env = &.{
        .{ .name = "DOTNET_CLI_TELEMETRY_OPTOUT", .value = "1" },
        .{ .name = "DOTNET_NOLOGO", .value = "1" },
        .{ .name = "DOTNET_CLI_USE_MSBUILD_SERVER", .value = "0" },
    },
    .missing_hint = "install the .NET SDK, or set ZIG_ANYTHING_DOTNET / \"dotnet\" in zig-anything.json",
    .scan = scanner(.csharp),
    .requires_export = false,
    .typed = true,
    .resumable = true,
    .launch = launchCsharp,
};

// ------------------------------------------------------------------- Swift

fn launchSwift(ctx: *cli.Ctx, u: Unit, ad: *const Adapter, source: []const u8) cli.Reported![]const []const u8 {
    const b, const needed = try Build.start(ctx, u, ad, source);
    const exe = try b.path("recorder" ++ proc.exe_suffix);
    if (needed) {
        if (std.mem.eql(u8, std.fs.path.basename(source), "main.swift"))
            return ctx.fail("functions in main.swift cannot be recorded, because the file is a program; move '{s}' to another file", .{u.manifest.function});
        const driver = try b.write("main.swift", &.{ ad.recorder, calls.swift(ctx.arena, u.manifest) catch return b.oom() });
        _ = try b.step(try b.concat(&.{ u.cfg.config.swiftc, &.{ "-O", "-suppress-warnings", "-module-name", "ZaOriginal", source }, try b.extraSources(), &.{ driver, "-o", exe } }), true, ad.missing_hint);
        try b.finish();
    }
    return b.concat(&.{&.{exe}});
}

pub const swift: Adapter = .{
    .captures_output = false,
    .runtime = "swift",
    .recorder_name = "record.swift",
    .recorder = @embedFile("../assets/record.swift"),
    .command = configured("swiftc"),
    .env = &.{},
    .missing_hint = "install Swift from https://www.swift.org/install, or set ZIG_ANYTHING_SWIFTC / \"swiftc\" in zig-anything.json",
    .scan = scanner(.swift),
    .requires_export = true,
    .typed = true,
    .resumable = true,
    .launch = launchSwift,
};
