//! Ruby, PHP and PowerShell: the recorder script loads the source file and
//! calls the function, as with JavaScript and Python.

const std = @import("std");
const Adapter = @import("../adapter.zig").Adapter;
const config = @import("../config.zig");
const scan = @import("../scan.zig");
const lang = @import("../lang.zig");
const Allocator = std.mem.Allocator;

/// The `scan` hook of a language with a scanner in scan.zig.
pub fn scanner(comptime l: lang.Language) *const fn (a: Allocator, src: []const u8) anyerror![]lang.Function {
    return struct {
        fn scanIt(a: Allocator, src: []const u8) anyerror![]lang.Function {
            return scan.scanSource(a, l, src);
        }
    }.scanIt;
}

/// The `command` hook that returns one config field.
pub fn configured(comptime field: []const u8) *const fn (cfg: config.Config) []const []const u8 {
    return struct {
        fn get(cfg: config.Config) []const []const u8 {
            return @field(cfg, field);
        }
    }.get;
}

pub const ruby: Adapter = .{
    .runtime = "ruby",
    .recorder_name = "record.rb",
    .recorder = @embedFile("../assets/record.rb"),
    .command = configured("ruby"),
    .env = &.{},
    .missing_hint = "install Ruby, or set ZIG_ANYTHING_RUBY / \"ruby\" in zig-anything.json",
    .scan = scanner(.ruby),
    .requires_export = false,
    .cover = true,
    .resumable = true,
};

pub const php: Adapter = .{
    .runtime = "php",
    .recorder_name = "record.php",
    .recorder = @embedFile("../assets/record.php"),
    .command = configured("php"),
    .env = &.{.{ .name = "XDEBUG_MODE", .value = "off" }},
    .missing_hint = "install PHP, or set ZIG_ANYTHING_PHP / \"php\" in zig-anything.json",
    .scan = scanner(.php),
    .requires_export = false,
    .resumable = true,
};

const ps_flags = [_][]const u8{ "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File" };

/// `-File` takes the recorder script, which `prepare` appends. The policy
/// applies to this one process.
fn powershellCommand(cfg: config.Config) []const []const u8 {
    const S = struct {
        var buf: [32][]const u8 = undefined;
    };
    const n = @min(cfg.powershell.len, S.buf.len - ps_flags.len);
    @memcpy(S.buf[0..n], cfg.powershell[0..n]);
    @memcpy(S.buf[n..][0..ps_flags.len], &ps_flags);
    return S.buf[0 .. n + ps_flags.len];
}

pub const powershell: Adapter = .{
    .captures_output = false,
    .runtime = "powershell",
    .recorder_name = "record.ps1",
    .recorder = @embedFile("../assets/record.ps1"),
    .command = powershellCommand,
    .env = &.{ .{ .name = "NO_COLOR", .value = "1" }, .{ .name = "POWERSHELL_TELEMETRY_OPTOUT", .value = "1" } },
    .missing_hint = "install PowerShell 7 (Windows PowerShell 5.1 works too), or set ZIG_ANYTHING_POWERSHELL / \"powershell\" in zig-anything.json",
    .scan = scanner(.powershell),
    .requires_export = false,
    .resumable = true,
};
