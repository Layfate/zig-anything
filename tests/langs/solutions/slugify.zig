const std = @import("std");

/// ASCII letters and digits in lower case; everything else becomes one dash.
pub fn slugify(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    const out = try allocator.alloc(u8, text.len);
    var n: usize = 0;
    for (text) |ch| {
        if (std.ascii.isAlphanumeric(ch)) {
            out[n] = std.ascii.toLower(ch);
            n += 1;
        } else if (n > 0 and out[n - 1] != '-') {
            out[n] = '-';
            n += 1;
        }
    }
    if (n > 0 and out[n - 1] == '-') n -= 1;
    return out[0..n];
}
