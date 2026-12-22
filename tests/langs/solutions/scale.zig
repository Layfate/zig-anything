pub fn scale(xs: []f64, by: f64) void {
    for (xs) |*x| x.* *= by;
}
