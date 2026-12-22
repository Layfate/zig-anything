pub fn mean(xs: []const f64) !f64 {
    if (xs.len == 0) return error.Empty;
    var sum: f64 = 0;
    for (xs) |x| sum += x;
    return sum / @as(f64, @floatFromInt(xs.len));
}
