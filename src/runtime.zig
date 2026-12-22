//! Running the original function through its language runtime via the
//! embedded recorders. Everything language-specific comes from the unit's
//! adapter (adapter.zig).
//!
//! Recorder protocol: `<command> <mode> <source> <function> <cases> <out> <iterations>`
//! where command is the runtime and the recorder script, or the program
//! built from a compiled original and its recorder, and mode is `run`,
//! `bench` or `cover`. A recorder that fails exits with 86. Optional behavior is switched on
//! with environment variables so the positional protocol never changes:
//!
//!   ZA_SANDBOX=1        block writes outside ZA_WRITABLE, subprocesses and
//!                       network access while user code runs
//!   ZA_WRITABLE=<dir>   the one directory the recorder may write to
//!   ZA_EFFECTS=1        also record argument mutation and printed output
//!   ZA_COVER_LINES=<f>  `cover` mode: also write line coverage to <f>
//!   ZA_START=<n>        skip the first n cases and append to the output
//!                       (set after a case ended the process)
//!   ZA_PARAM_TYPES=<l>  declared parameter types, `;`-separated, to pick
//!                       the right overload

const std = @import("std");
const builtin = @import("builtin");
const cli = @import("cli.zig");
const proc = @import("proc.zig");
const adapter = @import("adapter.zig");
const unit_mod = @import("unit.zig");
const Io = std.Io;

pub const Mode = enum { run, bench, cover };

pub const InvokeOptions = struct {
    /// Load the function from this file instead of the unit's source (used to
    /// replay cases through a generated bridge or an integrated source).
    source: ?[]const u8 = null,
    iterations: u64 = 1,
    sandbox: bool = false,
    effects: bool = false,
    /// `cover` mode: also write line coverage of the original to this file.
    cover_lines: ?[]const u8 = null,
};

pub fn adapterOf(u: unit_mod.Unit) *const adapter.Adapter {
    return adapter.forLanguage(u.manifest.lang_());
}

pub fn runtimeLabel(u: unit_mod.Unit) []const u8 {
    return adapterOf(u).runtime;
}

/// Writes the embedded recorder into the unit's scratch directory and
/// returns the process job that runs it. Nothing is started yet, so several
/// jobs can be run concurrently with `proc.runMany`.
pub fn prepare(c: *cli.Ctx, u: unit_mod.Unit, mode: Mode, cases_path: []const u8, out_path: []const u8, o: InvokeOptions) cli.Reported!proc.Job {
    try u.ensureWorkDir(c);
    const ad = adapterOf(u);
    const source = o.source orelse u.source_abs;
    const name = u.manifest.lang_().displayName();
    if (o.sandbox and ad.sandbox_args == null) {
        c.hint("record without --sandbox (and without \"sandbox\" in zig-anything.json), or run zig-anything inside a container", .{});
        return c.fail("the sandbox is not available for {s}: only JavaScript, TypeScript and Python originals can be guarded", .{name});
    }
    if (mode == .cover) try requireCover(c, u);
    Io.Dir.cwd().access(c.io, source, .{}) catch
        return c.fail("source file {s} does not exist", .{c.rel(source)});

    const work = u.path(c.arena, unit_mod.work_dir);
    const iters = std.fmt.allocPrint(c.arena, "{d}", .{o.iterations}) catch return c.fail("out of memory", .{});
    const tail = [_][]const u8{ @tagName(mode), source, u.manifest.function, cases_path, out_path, iters };
    const command: []const []const u8 = if (ad.launch) |launch| try launch(c, u, ad, source) else blk: {
        const script_path = u.workPath(c.arena, ad.recorder_name);
        try writeIfChanged(c, script_path, ad.recorder);
        const sandbox_args: []const []const u8 = if (o.sandbox)
            ad.sandbox_args.?(c.arena, work) catch return c.fail("out of memory", .{})
        else
            &.{};
        const prefix = ad.command(u.cfg.config);
        break :blk std.mem.concat(c.arena, []const u8, &.{ prefix[0..1], sandbox_args, prefix[1..], &.{script_path} }) catch return c.fail("out of memory", .{});
    };
    const argv = std.mem.concat(c.arena, []const u8, &.{ command, &tail }) catch return c.fail("out of memory", .{});

    const env = c.arena.create(std.process.Environ.Map) catch return c.fail("out of memory", .{});
    env.* = c.env.clone(c.arena) catch return c.fail("out of memory", .{});
    for (ad.env) |e| env.put(e.name, e.value) catch {};
    for (u.cfg.config.env.map.keys(), u.cfg.config.env.map.values()) |k, v| env.put(k, v) catch {};
    if (o.sandbox) {
        env.put("ZA_SANDBOX", "1") catch {};
        env.put("ZA_WRITABLE", work) catch {};
    }
    if (o.effects) env.put("ZA_EFFECTS", "1") catch {};
    if (o.cover_lines) |p| env.put("ZA_COVER_LINES", p) catch {};
    _ = env.swapRemove("ZA_START");
    if (ad.typed) {
        var types: std.ArrayList(u8) = .empty;
        for (u.manifest.params, 0..) |p, i| {
            if (i > 0) types.append(c.arena, ';') catch {};
            types.appendSlice(c.arena, p.native orelse "") catch {};
        }
        env.put("ZA_PARAM_TYPES", types.items) catch {};
    }
    return .{ .argv = argv, .opts = .{
        .cwd = std.fs.path.dirname(source),
        .timeout_s = u.cfg.config.timeout,
        .environ_map = env,
        .missing_hint = ad.missing_hint,
    } };
}

/// Rewrites `p` only when its content changed: concurrent jobs share it.
pub fn writeIfChanged(c: *cli.Ctx, p: []const u8, data: []const u8) cli.Reported!void {
    const current = Io.Dir.cwd().readFileAlloc(c.io, p, c.arena, .limited(1 << 20)) catch "";
    if (std.mem.eql(u8, current, data)) return;
    Io.Dir.cwd().writeFile(c.io, .{ .sub_path = p, .data = data }) catch |err|
        return c.fail("cannot write {s}: {s}", .{ p, @errorName(err) });
}

/// Line coverage needs the language's own tracing; not every one has it.
pub fn requireCover(c: *cli.Ctx, u: unit_mod.Unit) cli.Reported!void {
    if (adapterOf(u).cover) return;
    return c.fail("line coverage of {s} originals is not supported (it works for JavaScript, TypeScript, Python and Ruby)", .{u.manifest.lang_().displayName()});
}

/// `bridge` and `integrate` replace the original for its callers, which
/// takes a binding in their language.
pub fn requireBridge(c: *cli.Ctx, u: unit_mod.Unit, command: []const u8) cli.Reported!adapter.BridgeKind {
    if (u.isCli()) return .node; // reported by the caller
    if (adapterOf(u).bridge) |kind| return kind;
    c.hint("the finished port is plain Zig in {s}; export it with a C ABI to call it from {s}", .{ c.rel(u.path(c.arena, "src/port.zig")), u.manifest.lang_().displayName() });
    return c.fail("{s} does not support {s} (it works for JavaScript, TypeScript and Python)", .{ command, u.manifest.lang_().displayName() });
}

/// Recorded for a call that ended the process: a trap, a segmentation
/// fault, `exit()`. The text is constant so recordings stay reproducible.
pub const crash_line = "{\"err\":\"Crash\",\"msg\":\"the original ended the process\"}\n";
pub const crash_name = "Crash";
const recorder_failed = 86;
/// Restarts after crashes, per recorder process.
const max_restarts = 500;

/// Runs recorder jobs made by `prepare(.run)` concurrently until every one
/// has a result line for each of its `counts[i]` cases, or fails.
pub fn runRecorders(c: *cli.Ctx, u: unit_mod.Unit, jobs: []const proc.Job, outs: []const []const u8, counts: []const usize) cli.Reported!void {
    const resumable = adapterOf(u).resumable;
    if (!resumable) {
        for (try proc.runMany(c, jobs)) |r| if (!r.ok) return reportFailure(c, u, r);
        return;
    }
    quietCrashes();
    var pending: std.ArrayList(proc.Job) = .empty;
    var index: std.ArrayList(usize) = .empty;
    for (jobs, outs, 0..) |job, out, i| {
        // Its presence afterwards proves that the recorder itself started.
        Io.Dir.cwd().deleteFile(c.io, out) catch {};
        pending.append(c.arena, job) catch return c.fail("out of memory", .{});
        index.append(c.arena, i) catch return c.fail("out of memory", .{});
    }
    var round: usize = 0;
    while (pending.items.len > 0) : (round += 1) {
        const results = try proc.runMany(c, pending.items);
        var next: std.ArrayList(proc.Job) = .empty;
        var next_index: std.ArrayList(usize) = .empty;
        for (results, index.items) |r, i| {
            if (r.exit_code == recorder_failed) return reportFailure(c, u, r);
            const text = Io.Dir.cwd().readFileAlloc(c.io, outs[i], c.arena, .unlimited) catch return reportFailure(c, u, r);
            const done = std.mem.countScalar(u8, text, '\n');
            if (done >= counts[i]) continue;
            if (round >= max_restarts)
                return c.fail("the original ended the process in more than {d} cases; narrow its inputs with \"min\"/\"max\" in unit.json, or use inputs.jsonl and --no-generate", .{max_restarts});
            Io.Dir.cwd().writeFile(c.io, .{ .sub_path = outs[i], .data = std.mem.concat(c.arena, u8, &.{ text, crash_line }) catch return c.fail("out of memory", .{}) }) catch |err|
                return c.fail("cannot write {s}: {s}", .{ outs[i], @errorName(err) });
            if (done + 1 >= counts[i]) continue;
            var job = jobs[i];
            const env = c.arena.create(std.process.Environ.Map) catch return c.fail("out of memory", .{});
            env.* = job.opts.environ_map.?.clone(c.arena) catch return c.fail("out of memory", .{});
            env.put("ZA_START", std.fmt.allocPrint(c.arena, "{d}", .{done + 1}) catch return c.fail("out of memory", .{})) catch return c.fail("out of memory", .{});
            job.opts.environ_map = env;
            next.append(c.arena, job) catch return c.fail("out of memory", .{});
            next_index.append(c.arena, i) catch return c.fail("out of memory", .{});
        }
        pending = next;
        index = next_index;
    }
}

/// Windows: child processes inherit this mode, so a crashing original ends
/// at once instead of opening an error dialog.
fn quietCrashes() void {
    if (builtin.os.tag != .windows) return;
    const kernel32 = struct {
        extern "kernel32" fn SetErrorMode(mode: c_uint) callconv(.winapi) c_uint;
    };
    _ = kernel32.SetErrorMode(0x8003); // no critical-error, GP-fault or open-file boxes
}

/// Runs the recorder for `u` over `cases_path`, writing results to
/// `out_path`. Returns the process result (stderr is useful on failure).
pub fn invoke(c: *cli.Ctx, u: unit_mod.Unit, mode: Mode, cases_path: []const u8, out_path: []const u8, o: InvokeOptions) cli.Reported!proc.Result {
    const job = try prepare(c, u, mode, cases_path, out_path, o);
    return proc.run(c, job.argv, job.opts);
}

/// Prints the tail of a failed recorder run and returns error.Reported.
pub fn reportFailure(c: *cli.Ctx, u: unit_mod.Unit, r: proc.Result) cli.Reported {
    const tail_len = @min(r.stderr.len, 4000);
    c.out.flush() catch {};
    c.err.writeAll(r.stderr[r.stderr.len - tail_len ..]) catch {};
    if (tail_len > 0 and r.stderr[r.stderr.len - 1] != '\n') c.err.writeByte('\n') catch {};
    if (std.mem.indexOf(u8, r.stderr, "bad option: --permission") != null or std.mem.indexOf(u8, r.stderr, "--allow-fs-") != null)
        c.hint("the sandbox needs Node.js 22+ (its permission model); upgrade Node or record without --sandbox", .{});
    return c.fail("{s} recorder failed (exit code {?d}) for {s}", .{ runtimeLabel(u), r.exit_code, c.rel(u.source_abs) });
}
