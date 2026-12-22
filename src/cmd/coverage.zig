//! `coverage`: how much of the original's code the recorded cases execute.
//!
//! The original runs every recorded case in `cover` mode with line coverage
//! switched on (V8 block coverage in Node, a `sys.settrace` tracer in Python).
//! Only functions the cases reach count, in files under the source file's
//! directory: a helper the function never calls is not part of the port, but
//! a branch of a reached function that no case takes is behavior the port
//! was never checked against. Those lines are listed, so the next inputs can
//! be aimed at them (inputs.jsonl, or `fuzz`).

const std = @import("std");
const json = std.json;
const cli = @import("../cli.zig");
const jsonx = @import("../jsonx.zig");
const proc = @import("../proc.zig");
const cases_mod = @import("../cases.zig");
const runtime = @import("../runtime.zig");
const unit_mod = @import("../unit.zig");
const integrate = @import("integrate.zig");
const Io = std.Io;

pub const flags = [_]cli.Flag{
    .{ .name = "min", .value = "PCT", .help = "fail (exit 1) when coverage is below this percentage" },
    .{ .name = "limit", .value = "N", .help = "uncovered lines to show (default 10, 0 = all)" },
    .{ .name = "jobs", .value = "N", .help = "parallel processes (default: one per CPU core)" },
    .{ .name = "json", .help = "machine-readable result" },
};

/// Written to .za/coverage.json for `status` and `gate`.
pub const result_name = "coverage.json";

pub const Line = struct { file: []const u8, line: u32, text: []const u8 };

pub const Summary = struct {
    hit: usize,
    total: usize,
    files: usize,
    uncovered: []const Line,

    pub fn percent(s: Summary) f64 {
        if (s.total == 0) return 100;
        return @as(f64, @floatFromInt(s.hit)) * 100 / @as(f64, @floatFromInt(s.total));
    }
};

const FileLines = std.AutoArrayHashMapUnmanaged(u32, bool);

/// Runs the recorded cases through the original with line coverage and
/// returns what they executed. Reports and fails when the unit cannot be
/// measured.
pub fn measure(c: *cli.Ctx, u: unit_mod.Unit, jobs: usize) cli.Reported!Summary {
    if (u.isCli()) return c.fail("coverage is for function units (program units have no coverage hook)", .{});
    try runtime.requireCover(c, u);
    try integrate.refuseIfIntegrated(c, u, "measuring coverage");
    const cs = try cases_mod.load(c, u);
    if (cs.len == 0) return c.fail("no recorded cases; run `zig-anything record {s}` first", .{c.rel(u.dir)});
    try u.ensureWorkDir(c);

    const shards = std.math.clamp(cs.len / 128, 1, @max(jobs, 1));
    const per = (cs.len + shards - 1) / shards;
    const job_list = c.arena.alloc(proc.Job, shards) catch return c.fail("out of memory", .{});
    const lines_paths = c.arena.alloc([]const u8, shards) catch return c.fail("out of memory", .{});
    var scratch: std.ArrayList([]const u8) = .empty;
    defer for (scratch.items) |p| Io.Dir.cwd().deleteFile(c.io, p) catch {};
    for (job_list, lines_paths, 0..) |*job, *lines_path, k| {
        const lo = @min(k * per, cs.len);
        const hi = @min(lo + per, cs.len);
        var aw: Io.Writer.Allocating = .init(c.arena);
        for (cs[lo..hi]) |case| {
            aw.writer.writeAll("{\"args\":") catch return c.fail("out of memory", .{});
            json.Stringify.value(case.args, .{}, &aw.writer) catch return c.fail("out of memory", .{});
            aw.writer.writeAll("}\n") catch return c.fail("out of memory", .{});
        }
        const in_path = u.workPath(c.arena, std.fmt.allocPrint(c.arena, "coverage.{d}.in.jsonl", .{k}) catch return c.fail("out of memory", .{}));
        const out_path = u.workPath(c.arena, std.fmt.allocPrint(c.arena, "coverage.{d}.out.jsonl", .{k}) catch return c.fail("out of memory", .{}));
        lines_path.* = u.workPath(c.arena, std.fmt.allocPrint(c.arena, "coverage.{d}.lines.json", .{k}) catch return c.fail("out of memory", .{}));
        Io.Dir.cwd().writeFile(c.io, .{ .sub_path = in_path, .data = aw.written() }) catch |err|
            return c.fail("cannot write {s}: {s}", .{ in_path, @errorName(err) });
        Io.Dir.cwd().deleteFile(c.io, lines_path.*) catch {};
        scratch.appendSlice(c.arena, &.{ in_path, out_path, lines_path.* }) catch {};
        job.* = try runtime.prepare(c, u, .cover, in_path, out_path, .{ .cover_lines = lines_path.* });
    }
    const results = try proc.runMany(c, job_list);
    for (results) |r| if (!r.ok) return runtime.reportFailure(c, u, r);

    // Merge the shards: a line can run if any shard says so, and ran if any
    // shard ran it.
    var files: std.StringArrayHashMapUnmanaged(FileLines) = .empty;
    for (lines_paths) |p| {
        const text = Io.Dir.cwd().readFileAlloc(c.io, p, c.arena, .unlimited) catch
            return c.fail("the {s} recorder wrote no line coverage; is it older than this zig-anything?", .{runtime.runtimeLabel(u)});
        const v = json.parseFromSliceLeaky(json.Value, c.arena, text, .{}) catch return c.fail("line coverage is not JSON", .{});
        const fv = (if (v == .object) v.object.get("files") else null) orelse continue;
        if (fv != .object) continue;
        for (fv.object.keys(), fv.object.values()) |path, entry| {
            if (entry != .object) continue;
            const gop = files.getOrPut(c.arena, path) catch return c.fail("out of memory", .{});
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            for ([_][]const u8{ "lines", "hit" }) |key| {
                const arr = entry.object.get(key) orelse continue;
                if (arr != .array) continue;
                for (arr.array.items) |x| if (x == .integer) {
                    const line = std.math.cast(u32, x.integer) orelse continue;
                    const lg = gop.value_ptr.getOrPut(c.arena, line) catch return c.fail("out of memory", .{});
                    if (!lg.found_existing) lg.value_ptr.* = false;
                    if (std.mem.eql(u8, key, "hit")) lg.value_ptr.* = true;
                };
            }
        }
    }

    var s: Summary = .{ .hit = 0, .total = 0, .files = 0, .uncovered = &.{} };
    var uncovered: std.ArrayList(Line) = .empty;
    const paths = c.arena.dupe([]const u8, files.keys()) catch return c.fail("out of memory", .{});
    std.mem.sort([]const u8, paths, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    for (paths) |path| {
        const fl = files.getPtr(path).?;
        if (fl.count() == 0) continue;
        s.files += 1;
        const nums = c.arena.dupe(u32, fl.keys()) catch return c.fail("out of memory", .{});
        std.mem.sort(u32, nums, {}, std.sort.asc(u32));
        const source = Io.Dir.cwd().readFileAlloc(c.io, path, c.arena, .limited(16 << 20)) catch "";
        var source_lines: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, source, '\n');
        while (it.next()) |l| source_lines.append(c.arena, l) catch {};
        for (nums) |n| {
            s.total += 1;
            if (fl.get(n).?) {
                s.hit += 1;
                continue;
            }
            const text = if (n >= 1 and n <= source_lines.items.len) std.mem.trim(u8, source_lines.items[n - 1], " \t\r") else "";
            uncovered.append(c.arena, .{ .file = path, .line = n, .text = text }) catch {};
        }
    }
    s.uncovered = uncovered.items;

    // For `status` and `gate`.
    const saved = std.fmt.allocPrint(c.arena, "{{\"percent\":{d:.1},\"hit\":{d},\"total\":{d}}}\n", .{ s.percent(), s.hit, s.total }) catch "";
    Io.Dir.cwd().writeFile(c.io, .{ .sub_path = u.workPath(c.arena, result_name), .data = saved }) catch {};
    return s;
}

pub fn run(c: *cli.Ctx, args: cli.Parsed) !u8 {
    const u = try unit_mod.load(c, args.pos(0));
    const min = try cli.parseFloat(c, args, "min", u.cfg.config.min_coverage);
    const limit = try cli.parseInt(usize, c, args, "limit", 10);
    const jobs = try cli.jobCount(c, args, u.cfg.config.jobs);
    const json_out = args.has("json");
    if (!json_out) {
        c.print("measuring which lines of {s} the recorded cases execute...\n", .{c.rel(u.source_abs)});
        c.out.flush() catch {};
    }
    const s = try measure(c, u, jobs);
    const pct = s.percent();
    const ok = pct + 1e-9 >= min;

    if (json_out) {
        c.print("{{\"unit\":", .{});
        jsonx.writeString(c.out, u.manifest.name) catch {};
        c.print(",\"percent\":{d:.1},\"hit\":{d},\"total\":{d},\"files\":{d},\"passed\":{},\"uncovered\":[", .{ pct, s.hit, s.total, s.files, ok });
        for (s.uncovered, 0..) |l, i| {
            if (limit != 0 and i >= limit) break;
            if (i != 0) c.print(",", .{});
            c.print("{{\"file\":", .{});
            jsonx.writeString(c.out, c.rel(l.file)) catch {};
            c.print(",\"line\":{d},\"text\":", .{l.line});
            jsonx.writeString(c.out, l.text) catch {};
            c.print("}}", .{});
        }
        c.print("]}}\n", .{});
        return if (ok) 0 else 1;
    }

    const color = if (s.uncovered.len == 0) c.s(.green) else if (ok) c.s(.yellow) else c.s(.red);
    c.print("{s}coverage {d:.1}%{s}: the recorded cases execute {d} of {d} line(s) in the code they reach ({d} file(s))  [{s}]\n", .{ color, pct, c.s(.reset), s.hit, s.total, s.files, c.rel(u.dir) });
    if (s.uncovered.len > 0) {
        c.print("\nnever executed by a recorded case:\n", .{});
        var last_file: []const u8 = "";
        for (s.uncovered, 0..) |l, i| {
            if (limit != 0 and i >= limit) {
                c.print("  ... and {d} more (--limit 0 shows all)\n", .{s.uncovered.len - i});
                break;
            }
            if (!std.mem.eql(u8, l.file, last_file)) {
                c.print("  {s}\n", .{c.rel(l.file)});
                last_file = l.file;
            }
            c.print("  {s}{d: >5}{s}  {s}\n", .{ c.s(.dim), l.line, c.s(.reset), jsonx.truncate(c.arena, l.text, 100) catch l.text });
        }
        c.print("\nthe port is unchecked on these lines: add inputs that reach them to {s}, or run `zig-anything fuzz {s}`, then record again\n", .{ c.rel(u.path(c.arena, unit_mod.inputs_name)), c.rel(u.dir) });
    }
    if (!ok) {
        c.print("{s}below the required {d:.1}%{s}\n", .{ c.s(.red), min, c.s(.reset) });
        return 1;
    }
    return 0;
}

/// The last measured percentage (.za/coverage.json), if any.
pub fn lastPercent(c: *cli.Ctx, unit_dir: []const u8) ?f64 {
    const p = std.fs.path.join(c.arena, &.{ unit_dir, unit_mod.work_dir, result_name }) catch return null;
    const text = Io.Dir.cwd().readFileAlloc(c.io, p, c.arena, .limited(1 << 16)) catch return null;
    const v = json.parseFromSliceLeaky(json.Value, c.arena, text, .{}) catch return null;
    if (v != .object) return null;
    return switch (v.object.get("percent") orelse return null) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => null,
    };
}
