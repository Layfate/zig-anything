//! `gate`: the definition of done for a port unit. `status`: an overview of
//! every unit under a directory.

const std = @import("std");
const json = std.json;
const cli = @import("../cli.zig");
const config = @import("../config.zig");
const cases_mod = @import("../cases.zig");
const unit_mod = @import("../unit.zig");
const runtime = @import("../runtime.zig");
const diff = @import("diff.zig");
const bench = @import("bench.zig");
const program = @import("program.zig");
const integrate = @import("integrate.zig");
const coverage = @import("coverage.zig");
const record = @import("record.zig");
const Io = std.Io;

pub const gate_flags = [_]cli.Flag{
    .{ .name = "all", .help = "check every port unit under the configured units directory or the given directory" },
    .{ .name = "check-original", .help = "require the current original to reproduce the recording" },
    .{ .name = "bench", .help = "also require the port to be at least as fast as the original" },
    .{ .name = "tolerance", .value = "X", .help = "float tolerance for the diff check" },
    .{ .name = "strict-errors", .help = "error names must match exactly" },
    .{ .name = "min-coverage", .value = "PCT", .help = "also require the cases to execute this percentage of the original's reached lines" },
    .{ .name = "json", .help = "machine-readable result" },
};

pub const status_flags = [_]cli.Flag{
    .{ .name = "json", .help = "machine-readable output" },
};

const Check = struct {
    name: []const u8,
    state: enum { pass, fail, skip },
    detail: []const u8,
};

const GateResult = struct {
    unit: []const u8,
    passed: bool,
    checks: []const Check,
};

pub fn runGate(c: *cli.Ctx, args: cli.Parsed) !u8 {
    if (args.positional.len > 1) return c.fail("pass one unit or use `gate --all [dir]`", .{});
    if (args.has("all")) return runAll(c, args);
    const u = try unit_mod.load(c, args.pos(0));
    const result = try checkUnit(c, u, args);
    if (args.has("json")) {
        try json.Stringify.value(result, .{}, c.out);
        try c.out.writeByte('\n');
    }
    return if (result.passed) 0 else 1;
}

fn checkUnit(c: *cli.Ctx, u: unit_mod.Unit, args: cli.Parsed) !GateResult {
    const json_out = args.has("json");
    var checks: std.ArrayList(Check) = .empty;
    const add = struct {
        fn f(cc: *cli.Ctx, list: *std.ArrayList(Check), ch: Check, quiet: bool) void {
            list.append(cc.arena, ch) catch {};
            if (quiet) return;
            const tag = switch (ch.state) {
                .pass => .{ cc.s(.green), "[ok]  " },
                .fail => .{ cc.s(.red), "[FAIL]" },
                .skip => .{ cc.s(.dim), "[skip]" },
            };
            cc.print("{s}{s}{s} {s: <14} {s}\n", .{ tag[0], tag[1], cc.s(.reset), ch.name, ch.detail });
            cc.out.flush() catch {};
        }
    }.f;
    if (!json_out) c.print("{s}gate {s}{s}\n", .{ c.s(.bold), c.rel(u.dir), c.s(.reset) });

    add(c, &checks, .{ .name = "manifest", .state = .pass, .detail = u.manifest.name }, json_out);

    const stub = unit_mod.portIsStub(c, u);
    add(c, &checks, .{
        .name = "port written",
        .state = if (stub) .fail else .pass,
        .detail = if (stub) std.fmt.allocPrint(c.arena, "{s} still contains " ++ unit_mod.todo_marker, .{u.portFile()}) catch "" else "no TODO marker",
    }, json_out);

    // Cases (load directly so a missing file is a failed check, not an abort).
    const cases_text = Io.Dir.cwd().readFileAlloc(c.io, u.path(c.arena, unit_mod.cases_name), c.arena, .unlimited) catch null;
    const cs: []const cases_mod.Case = if (cases_text) |t| cases_mod.parseCases(c.arena, t) catch &.{} else &.{};
    var stable: usize = 0;
    for (cs) |case| {
        if (!case.flaky) stable += 1;
    }
    add(c, &checks, .{
        .name = "cases recorded",
        .state = if (stable > 0) .pass else .fail,
        .detail = if (stable > 0) std.fmt.allocPrint(c.arena, "{d} deterministic case(s)", .{stable}) catch "" else "run `zig-anything record` first",
    }, json_out);

    if (args.has("check-original")) {
        const ch: Check = if (stable == 0)
            .{ .name = "original", .state = .skip, .detail = "needs recorded cases" }
        else if (integrate.isIntegrated(c, u.dir))
            .{ .name = "original", .state = .fail, .detail = "roll back integration before checking the original" }
        else if (record.checkOriginal(c, u) catch |err| switch (err) {
            error.Reported => false,
            else => return err,
        })
            .{ .name = "original", .state = .pass, .detail = "the current original reproduces the recording" }
        else
            .{ .name = "original", .state = .fail, .detail = "could not reproduce the recording. Run `zig-anything record --check` for details" };
        add(c, &checks, ch, json_out);
    }

    const built = try unit_mod.build(c, u, .safe, "zig-out", null);
    add(c, &checks, .{ .name = "builds", .state = if (built) .pass else .fail, .detail = if (built) "-Doptimize=safe" else "compile errors above" }, json_out);

    if (built) {
        const tests_ok = try unit_mod.build(c, u, .debug, "zig-out", "test");
        add(c, &checks, .{ .name = "port tests", .state = if (tests_ok) .pass else .fail, .detail = if (tests_ok) "zig build test" else "failures above" }, json_out);
    } else add(c, &checks, .{ .name = "port tests", .state = .skip, .detail = "build failed" }, json_out);

    var diff_ok = false;
    if (built and stable > 0) {
        const o = if (u.isCli())
            try program.replay(c, u, cs, "zig-out", .{})
        else
            try diff.replay(c, u, cs, .{
                .tolerance = try cli.parseFloat(c, args, "tolerance", u.cfg.config.tolerance),
                .strict_errors = args.has("strict-errors"),
                .effects = diff.effectsWanted(c, u, args),
                .jobs = try cli.jobCount(c, args, u.cfg.config.jobs),
                .doubles = runtime.adapterOf(u).numbers_are_doubles,
            });
        diff_ok = o.passed();
        add(c, &checks, .{
            .name = "behavior",
            .state = if (diff_ok) .pass else .fail,
            .detail = std.fmt.allocPrint(c.arena, "{d}/{d} cases match{s}", .{ o.matched, o.compared, if (diff_ok) "" else "; run `zig-anything diff` for details" }) catch "",
        }, json_out);
    } else add(c, &checks, .{ .name = "behavior", .state = .skip, .detail = "needs a build and recorded cases" }, json_out);

    const min_coverage = try cli.parseFloat(c, args, "min-coverage", u.cfg.config.min_coverage);
    if (min_coverage > 0 and !u.isCli()) {
        if (!runtime.adapterOf(u).cover) {
            add(c, &checks, .{
                .name = "coverage",
                .state = .fail,
                .detail = std.fmt.allocPrint(c.arena, "line coverage is not available for {s}; drop --min-coverage", .{u.manifest.lang_().displayName()}) catch "",
            }, json_out);
        } else if (stable > 0) {
            const s = try coverage.measure(c, u, try cli.jobCount(c, args, u.cfg.config.jobs));
            const pct = s.percent();
            const ok = pct + 1e-9 >= min_coverage;
            add(c, &checks, .{
                .name = "coverage",
                .state = if (ok) .pass else .fail,
                .detail = std.fmt.allocPrint(c.arena, "{d:.1}% of reached lines (minimum {d:.1}%){s}", .{ pct, min_coverage, if (ok) "" else "; `zig-anything coverage` lists the rest" }) catch "",
            }, json_out);
        } else add(c, &checks, .{ .name = "coverage", .state = .skip, .detail = "needs recorded cases" }, json_out);
    }

    if (args.has("bench")) {
        if (diff_ok) {
            const r = if (u.isCli()) try program.measure(c, u, 3, true, true) else try bench.measure(c, u, 3, 200, true, true);
            add(c, &checks, .{
                .name = "performance",
                .state = if (r.speedup >= 1.0) .pass else .fail,
                .detail = std.fmt.allocPrint(c.arena, "{d:.2}x per call vs original", .{r.speedup}) catch "",
            }, json_out);
        } else add(c, &checks, .{ .name = "performance", .state = .skip, .detail = "behavior must match first" }, json_out);
    }

    var failed: usize = 0;
    for (checks.items) |ch| {
        if (ch.state != .pass) failed += 1;
    }
    if (!json_out) {
        if (failed == 0) {
            c.print("{s}PASSED{s}: {s} is a faithful port\n", .{ c.s(.green), c.s(.reset), u.manifest.name });
        } else {
            c.print("{s}NOT DONE{s}: {d} check(s) did not pass\n", .{ c.s(.red), c.s(.reset), failed });
        }
    }
    return .{ .unit = u.manifest.name, .passed = failed == 0, .checks = checks.items };
}

fn runAll(c: *cli.Ctx, args: cli.Parsed) !u8 {
    const root = try unitsRoot(c, args.pos(0));
    const dirs = try discoverUnits(c, root, null);
    const json_out = args.has("json");
    var writer: json.Stringify = .{ .writer = c.out };
    if (json_out) {
        try writer.beginObject();
        try writer.objectField("units");
        try writer.beginArray();
    }

    var passing: usize = 0;
    var errors: usize = 0;
    for (dirs) |dir| {
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        var ctx = c.*;
        ctx.arena = arena.allocator();
        const result: ?GateResult = blk: {
            const u = unit_mod.load(&ctx, dir) catch break :blk null;
            break :blk checkUnit(&ctx, u, args) catch |err| switch (err) {
                error.Reported => null,
                else => return err,
            };
        };
        if (result) |r| {
            if (r.passed) passing += 1;
        } else {
            errors += 1;
            if (!json_out) c.print("could not check {s}\n", .{ctx.rel(dir)});
        }
        if (json_out) try writer.write(.{
            .path = ctx.rel(dir),
            .unit = if (result) |r| r.unit else std.fs.path.basename(dir),
            .passed = if (result) |r| r.passed else false,
            .checks = if (result) |r| r.checks else &[_]Check{.{ .name = "gate", .state = .fail, .detail = "could not run checks. See stderr" }},
        });
    }
    const passed = dirs.len > 0 and passing == dirs.len;
    if (json_out) {
        try writer.endArray();
        try writer.objectField("passed");
        try writer.write(passed);
        try writer.objectField("total");
        try writer.write(dirs.len);
        try writer.objectField("passing");
        try writer.write(passing);
        try writer.endObject();
        try c.out.writeByte('\n');
    } else if (dirs.len == 0) {
        c.print("no port units under {s}\n", .{c.rel(root)});
    } else {
        c.print("\n{d}/{d} unit(s) passed\n", .{ passing, dirs.len });
    }
    if (errors != 0) return 3;
    return if (passed) 0 else 1;
}

// ---------------------------------------------------------------- status

pub const UnitStatus = struct {
    name: []const u8,
    dir: []const u8,
    language: []const u8,
    cases: usize,
    state: []const u8,
    matched: ?usize = null,
    compared: ?usize = null,
    speedup: ?f64 = null,
    /// Line coverage of the original by the recorded cases, when measured.
    coverage: ?f64 = null,
    /// The port is wired into the original source (`integrate`).
    integrated: bool = false,
};

fn countLines(text: []const u8) usize {
    var it: cases_mod.LineIterator = .{ .rest = text };
    var n: usize = 0;
    while (it.next()) |_| n += 1;
    return n;
}

fn mtime(c: *cli.Ctx, p: []const u8) ?i96 {
    const st = Io.Dir.cwd().statFile(c.io, p, .{}) catch return null;
    return st.mtime.nanoseconds;
}

pub fn inspect(c: *cli.Ctx, dir: []const u8) ?UnitStatus {
    const a = c.arena;
    const text = Io.Dir.cwd().readFileAlloc(c.io, std.fs.path.join(a, &.{ dir, unit_mod.manifest_name }) catch return null, a, .limited(1 << 20)) catch return null;
    const m = json.parseFromSliceLeaky(unit_mod.Manifest, a, text, .{ .allocate = .alloc_always, .ignore_unknown_fields = true }) catch return null;
    var s: UnitStatus = .{ .name = m.name, .dir = c.rel(dir), .language = if (m.kind == .cli) "cli" else @tagName(m.lang_()), .cases = 0, .state = "" };
    s.integrated = integrate.isIntegrated(c, dir);
    s.coverage = coverage.lastPercent(c, dir);
    const port_path = std.fs.path.join(a, &.{ dir, "src", if (m.kind == .cli) "main.zig" else "port.zig" }) catch return null;
    const cases_path = std.fs.path.join(a, &.{ dir, unit_mod.cases_name }) catch return null;
    const diff_path = std.fs.path.join(a, &.{ dir, unit_mod.work_dir, "last-diff.json" }) catch return null;
    const port_text = Io.Dir.cwd().readFileAlloc(c.io, port_path, a, .limited(16 << 20)) catch "";
    const stub = std.mem.indexOf(u8, port_text, unit_mod.todo_marker) != null;
    if (Io.Dir.cwd().readFileAlloc(c.io, cases_path, a, .unlimited)) |ct| s.cases = countLines(ct) else |_| {}
    if (Io.Dir.cwd().readFileAlloc(c.io, std.fs.path.join(a, &.{ dir, unit_mod.work_dir, "bench.json" }) catch return null, a, .limited(1 << 16))) |bt| {
        if (json.parseFromSliceLeaky(json.Value, a, bt, .{})) |bv| {
            if (bv == .object) if (bv.object.get("speedup")) |sp| switch (sp) {
                .float => |f| s.speedup = f,
                .integer => |i| s.speedup = @floatFromInt(i),
                else => {},
            };
        } else |_| {}
    } else |_| {}
    var last_passed: ?bool = null;
    if (Io.Dir.cwd().readFileAlloc(c.io, diff_path, a, .limited(1 << 16))) |dt| {
        if (json.parseFromSliceLeaky(json.Value, a, dt, .{})) |dv| {
            if (dv == .object) {
                if (dv.object.get("matched")) |x| if (x == .integer) {
                    s.matched = @intCast(x.integer);
                };
                if (dv.object.get("compared")) |x| if (x == .integer) {
                    s.compared = @intCast(x.integer);
                };
                if (dv.object.get("passed")) |x| if (x == .bool) {
                    last_passed = x.bool;
                };
            }
        } else |_| {}
    } else |_| {}
    const stale = blk: {
        const dm = mtime(c, diff_path) orelse break :blk false;
        const pm = mtime(c, port_path) orelse 0;
        const cm = mtime(c, cases_path) orelse 0;
        break :blk pm > dm or cm > dm;
    };
    s.state = if (stub)
        "stub"
    else if (s.cases == 0)
        "unrecorded"
    else if (last_passed == null)
        "untested"
    else if (stale)
        "stale"
    else if (last_passed.?)
        "passing"
    else
        "failing";
    return s;
}

fn unitsRoot(c: *cli.Ctx, given: ?[]const u8) cli.Reported![]const u8 {
    if (given) |p| return c.abs(p) catch return c.fail("out of memory", .{});
    const cfg = try config.load(c, c.cwd);
    const units = std.fs.path.join(c.arena, &.{ cfg.root, cfg.config.units_dir }) catch return c.fail("out of memory", .{});
    Io.Dir.cwd().access(c.io, units, .{}) catch return c.cwd;
    return units;
}

fn hasManifest(c: *cli.Ctx, dir: []const u8) cli.Reported!bool {
    const path = std.fs.path.join(c.arena, &.{ dir, unit_mod.manifest_name }) catch return c.fail("out of memory", .{});
    return unit_mod.exists(c, path);
}

fn discoverUnits(c: *cli.Ctx, root: []const u8, max_depth: ?usize) cli.Reported![][]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    if (try hasManifest(c, root)) list.append(c.arena, root) catch return c.fail("out of memory", .{});
    var dir = Io.Dir.cwd().openDir(c.io, root, .{ .iterate = true }) catch return c.fail("cannot open {s}", .{c.rel(root)});
    defer dir.close(c.io);
    var walker = dir.walkSelectively(c.gpa) catch return c.fail("out of memory", .{});
    defer walker.deinit();
    while (walker.next(c.io) catch |err| return c.fail("cannot list units in {s}: {s}", .{ c.rel(root), @errorName(err) })) |entry| {
        if (entry.kind != .directory) continue;
        const name = entry.basename;
        if (name[0] == '.' or std.mem.eql(u8, name, "node_modules") or std.mem.eql(u8, name, "zig-out") or
            std.mem.eql(u8, name, "zig-out-fast") or std.mem.eql(u8, name, "src")) continue;
        const full = std.fs.path.join(c.arena, &.{ root, entry.path }) catch return c.fail("out of memory", .{});
        if (try hasManifest(c, full)) {
            list.append(c.arena, full) catch return c.fail("out of memory", .{});
            continue; // units don't nest
        }
        if (max_depth == null or entry.depth() < max_depth.?)
            walker.enter(c.io, entry) catch |err| return c.fail("cannot open {s}: {s}", .{ c.rel(full), @errorName(err) });
    }
    std.mem.sort([]const u8, list.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    return list.items;
}

pub fn runStatus(c: *cli.Ctx, args: cli.Parsed) !u8 {
    const root = try unitsRoot(c, args.pos(0));
    const dirs = try discoverUnits(c, root, 4);
    var list: std.ArrayList(UnitStatus) = .empty;
    for (dirs) |dir| {
        if (inspect(c, dir)) |s| list.append(c.arena, s) catch return c.fail("out of memory", .{});
    }

    if (args.has("json")) {
        std.json.Stringify.value(list.items, .{}, c.out) catch {};
        c.print("\n", .{});
        return 0;
    }
    if (list.items.len == 0) {
        c.print("no port units under {s}\n", .{c.rel(root)});
        c.hint("create one with `zig-anything init <source-file> <function>`", .{});
        return 0;
    }
    c.print("{s}{s: <24} {s: <11} {s: >6}  {s: <11} {s: <12} {s: <9} {s}{s}\n", .{ c.s(.bold), "UNIT", "LANGUAGE", "CASES", "STATE", "LAST DIFF", "COVERAGE", "SPEEDUP", c.s(.reset) });
    var passing: usize = 0;
    for (list.items) |s| {
        if (std.mem.eql(u8, s.state, "passing")) passing += 1;
        var db: [32]u8 = undefined;
        var sb: [32]u8 = undefined;
        const d = if (s.matched != null and s.compared != null) std.fmt.bufPrint(&db, "{d}/{d}", .{ s.matched.?, s.compared.? }) catch "-" else "-";
        const sp = if (s.speedup) |x| std.fmt.bufPrint(&sb, "{d:.1}x", .{x}) catch "-" else "-";
        var cb: [32]u8 = undefined;
        const cov = if (s.coverage) |x| std.fmt.bufPrint(&cb, "{d:.1}%", .{x}) catch "-" else "-";
        const color = if (std.mem.eql(u8, s.state, "passing")) c.s(.green) else if (std.mem.eql(u8, s.state, "failing")) c.s(.red) else c.s(.yellow);
        c.print("{s: <24} {s: <11} {d: >6}  {s}{s: <11}{s} {s: <12} {s: <9} {s: <8}{s}\n", .{ s.dir, s.language, s.cases, color, s.state, c.s(.reset), d, cov, sp, if (s.integrated) "  integrated" else "" });
    }
    c.print("\n{d}/{d} unit(s) passing\n", .{ passing, list.items.len });
    return 0;
}
