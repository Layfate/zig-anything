// Sample functions, the same in every language under tests/langs.

enum StatsError: Error {
    case empty
    case tooLong(Int)
}

/// ASCII letters and digits in lower case; everything else becomes one dash.
public func slugify(_ text: String) -> String {
    var out: [UInt8] = []
    let dash = UInt8(ascii: "-")
    for b in text.utf8 {
        switch b {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"): out.append(b)
        case UInt8(ascii: "A")...UInt8(ascii: "Z"): out.append(b + 32)
        default: if let last = out.last, last != dash { out.append(dash) }
        }
    }
    if out.last == dash { out.removeLast() }
    return String(decoding: out, as: UTF8.self)
}

public func mean(_ xs: [Double]) throws -> Double {
    if xs.isEmpty { throw StatsError.empty }
    var sum = 0.0
    for x in xs { sum += x }
    return sum / Double(xs.count)
}

func scale(_ xs: inout [Double], by factor: Double) {
    for i in xs.indices { xs[i] *= factor }
}

func longest(in words: [String], limit: Int? = nil) -> String? {
    words.prefix(limit.map { max(0, $0) } ?? words.count).max { $0.utf8.count < $1.utf8.count }
}

func countChar(_ text: String, _ wanted: Character, ignoringCase: Bool) -> Int {
    text.filter { $0 == wanted || ignoringCase && $0.lowercased() == wanted.lowercased() }.count
}

/// Traps when the sum does not fit a byte.
func checksum(_ bytes: [UInt8]) -> UInt8 {
    bytes.reduce(0, +)
}

struct Range2 { let low: Int; let high: Int? }

func range(of xs: [Int]) -> Range2? {
    guard let low = xs.min() else { return nil }
    return Range2(low: low, high: xs.max())
}
