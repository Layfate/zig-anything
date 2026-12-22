func exclaim(_ times: Int) -> String {
    String(repeating: "\u{21}", count: min(max(times, 0), 3))
}
