// ZigAnything recorder for Swift 5.5+, compiled in one module with the
// original. zig-anything appends the typed call (`ZaArgs`, `zaDecode`,
// `zaCall`, `zaAfter`) and names the result main.swift.
// usage: recorder <run|bench> <source> <function> <cases.jsonl> <out> [iterations]
// The protocol and the ZA_* variables are described in docs/ARCHITECTURE.md.
import Dispatch
import Foundation

func zaFail(_ msg: String) -> Never {
    FileHandle.standardError.write("zig-anything recorder: \(msg)\n".data(using: .utf8)!)
    exit(86)
}

// ------------------------------------------------------------- JSON input

indirect enum ZaJson {
    case null
    case bool(Bool)
    case int(Int64)
    case big(UInt64)
    case num(Double)
    case str(String)
    case arr([ZaJson])
    case obj([(String, ZaJson)])
}

struct ZaParser {
    let s: [UInt8]
    var i = 0

    init(_ bytes: [UInt8]) { s = bytes + [0] }

    mutating func ws() { while s[i] != 0 && s[i] <= 32 { i += 1 } }

    mutating func value() -> ZaJson {
        ws()
        switch s[i] {
        case UInt8(ascii: "{"):
            var o: [(String, ZaJson)] = []
            i += 1
            while true {
                ws()
                if s[i] == UInt8(ascii: "}") { break }
                if s[i] == UInt8(ascii: ",") { i += 1; continue }
                let k = string()
                ws()
                i += 1 // ':'
                o.append((k, value()))
            }
            i += 1
            if o.count == 1, o[0].0 == "$num", case .str(let t) = o[0].1 {
                return .num(t == "NaN" ? .nan : t == "Infinity" ? .infinity : -.infinity)
            }
            return .obj(o)
        case UInt8(ascii: "["):
            var a: [ZaJson] = []
            i += 1
            while true {
                ws()
                if s[i] == UInt8(ascii: "]") { break }
                if s[i] == UInt8(ascii: ",") { i += 1; continue }
                a.append(value())
            }
            i += 1
            return .arr(a)
        case UInt8(ascii: "\""): return .str(string())
        case UInt8(ascii: "t"): i += 4; return .bool(true)
        case UInt8(ascii: "f"): i += 5; return .bool(false)
        case UInt8(ascii: "n"): i += 4; return .null
        default:
            let from = i
            while "+-0123456789.eE".utf8.contains(s[i]) { i += 1 }
            let t = String(decoding: s[from..<i], as: UTF8.self)
            if let n = Int64(t) { return .int(n) }
            if let n = UInt64(t) { return .big(n) }
            if let d = Double(t) { return .num(d) }
            zaFail("a case is not valid JSON")
        }
    }

    mutating func hex4() -> UInt32 {
        defer { i += 4 }
        return UInt32(String(decoding: s[i..<(i + 4)], as: UTF8.self), radix: 16) ?? 0xFFFD
    }

    mutating func string() -> String {
        var out: [UInt8] = []
        i += 1
        while s[i] != UInt8(ascii: "\"") {
            let c = s[i]
            if c == 0 { zaFail("a case is not valid JSON") }
            i += 1
            if c != UInt8(ascii: "\\") { out.append(c); continue }
            let e = s[i]
            i += 1
            switch e {
            case UInt8(ascii: "n"): out.append(10)
            case UInt8(ascii: "t"): out.append(9)
            case UInt8(ascii: "r"): out.append(13)
            case UInt8(ascii: "b"): out.append(8)
            case UInt8(ascii: "f"): out.append(12)
            case UInt8(ascii: "u"):
                var n = hex4()
                if n >= 0xD800 && n < 0xDC00 && s[i] == UInt8(ascii: "\\") && s[i + 1] == UInt8(ascii: "u") {
                    i += 2
                    n = 0x10000 + ((n - 0xD800) << 10) + (hex4() & 0x3FF)
                }
                out.append(contentsOf: String(Character(Unicode.Scalar(n) ?? "\u{FFFD}")).utf8)
            default: out.append(e)
            }
        }
        i += 1
        return String(decoding: out, as: UTF8.self)
    }
}

// -------------------------------------------------------------- arguments

struct ZaTypeError: Error { let text: String }

protocol ZaDecodable { static func za(_ v: ZaJson) throws -> Self }

func zaArg<T: ZaDecodable>(_ v: [ZaJson], _ i: Int, _ line: Int) -> T {
    guard i < v.count else { zaFail("case \(line): argument \(i + 1) is missing") }
    do { return try T.za(v[i]) } catch { zaFail("case \(line), argument \(i + 1): \((error as? ZaTypeError)?.text ?? "\(error)")") }
}

extension FixedWidthInteger {
    static func zaInt(_ v: ZaJson) throws -> Self {
        let r: Self?
        switch v {
        case .int(let n): r = Self(exactly: n)
        case .big(let n): r = Self(exactly: n)
        case .num(let d): r = Self(exactly: d)
        default: throw ZaTypeError(text: "cannot pass \(zaEncode(v)) as \(Self.self)")
        }
        guard let x = r else { throw ZaTypeError(text: "\(zaEncode(v)) does not fit \(Self.self)") }
        return x
    }
}
extension Int: ZaDecodable { static func za(_ v: ZaJson) throws -> Int { try zaInt(v) } }
extension Int8: ZaDecodable { static func za(_ v: ZaJson) throws -> Int8 { try zaInt(v) } }
extension Int16: ZaDecodable { static func za(_ v: ZaJson) throws -> Int16 { try zaInt(v) } }
extension Int32: ZaDecodable { static func za(_ v: ZaJson) throws -> Int32 { try zaInt(v) } }
extension Int64: ZaDecodable { static func za(_ v: ZaJson) throws -> Int64 { try zaInt(v) } }
extension UInt: ZaDecodable { static func za(_ v: ZaJson) throws -> UInt { try zaInt(v) } }
extension UInt8: ZaDecodable { static func za(_ v: ZaJson) throws -> UInt8 { try zaInt(v) } }
extension UInt16: ZaDecodable { static func za(_ v: ZaJson) throws -> UInt16 { try zaInt(v) } }
extension UInt32: ZaDecodable { static func za(_ v: ZaJson) throws -> UInt32 { try zaInt(v) } }
extension UInt64: ZaDecodable { static func za(_ v: ZaJson) throws -> UInt64 { try zaInt(v) } }

extension Double: ZaDecodable {
    static func za(_ v: ZaJson) throws -> Double {
        switch v {
        case .int(let n): return Double(n)
        case .big(let n): return Double(n)
        case .num(let d): return d
        default: throw ZaTypeError(text: "cannot pass \(zaEncode(v)) as Double")
        }
    }
}
extension Float: ZaDecodable { static func za(_ v: ZaJson) throws -> Float { Float(try Double.za(v)) } }
extension Bool: ZaDecodable {
    static func za(_ v: ZaJson) throws -> Bool {
        if case .bool(let b) = v { return b }
        throw ZaTypeError(text: "cannot pass \(zaEncode(v)) as Bool")
    }
}
extension String: ZaDecodable {
    static func za(_ v: ZaJson) throws -> String {
        if case .str(let s) = v { return s }
        throw ZaTypeError(text: "cannot pass \(zaEncode(v)) as String")
    }
}
extension Character: ZaDecodable {
    static func za(_ v: ZaJson) throws -> Character {
        if case .str(let s) = v, s.count == 1 { return s.first! }
        throw ZaTypeError(text: "cannot pass \(zaEncode(v)) as Character")
    }
}
extension Array: ZaDecodable where Element: ZaDecodable {
    static func za(_ v: ZaJson) throws -> [Element] {
        if case .arr(let a) = v { return try a.map { try Element.za($0) } }
        throw ZaTypeError(text: "cannot pass \(zaEncode(v)) as an array")
    }
}
extension Optional: ZaDecodable where Wrapped: ZaDecodable {
    static func za(_ v: ZaJson) throws -> Wrapped? {
        if case .null = v { return nil }
        return try Wrapped.za(v)
    }
}
extension Dictionary: ZaDecodable where Key == String, Value: ZaDecodable {
    static func za(_ v: ZaJson) throws -> [String: Value] {
        guard case .obj(let o) = v else { throw ZaTypeError(text: "cannot pass \(zaEncode(v)) as a dictionary") }
        var d: [String: Value] = [:]
        for (k, x) in o { d[k] = try Value.za(x) }
        return d
    }
}

// ---------------------------------------------------------------- results

func zaText(_ s: String) -> String {
    var o = "\""
    for u in s.unicodeScalars {
        switch u {
        case "\"": o += "\\\""
        case "\\": o += "\\\\"
        case _ where u.value < 32:
            let h = String(u.value, radix: 16)
            o += "\\u" + String(repeating: "0", count: 4 - h.count) + h
        default: o.unicodeScalars.append(u)
        }
    }
    return o + "\""
}

func zaEncode(_ v: ZaJson) -> String {
    switch v {
    case .null: return "null"
    case .bool(let b): return zaEncode(b)
    case .int(let n): return "\(n)"
    case .big(let n): return "\(n)"
    case .num(let d): return zaEncode(d)
    case .str(let s): return zaText(s)
    case .arr(let a): return "[" + a.map { zaEncode($0) }.joined(separator: ",") + "]"
    case .obj(let o): return "{" + o.map { zaText($0.0) + ":" + zaEncode($0.1) }.joined(separator: ",") + "}"
    }
}

func zaEncode(_ v: Any, _ depth: Int = 0) -> String {
    if depth > 200 { return "{\"$opaque\":\"depth\"}" }
    switch v {
    case is Void: return "null"
    case let x as Bool: return x ? "true" : "false"
    case let x as String: return zaText(x)
    case let x as Character: return zaText(String(x))
    case let x as Substring: return zaText(String(x))
    case let x as Float: return zaEncode(Double(x), depth)
    case let x as Double:
        if x.isNaN { return "{\"$num\":\"NaN\"}" }
        if x.isInfinite { return x > 0 ? "{\"$num\":\"Infinity\"}" : "{\"$num\":\"-Infinity\"}" }
        return "\(x)"
    case let x as any FixedWidthInteger: return "\(x)"
    default: break
    }
    let m = Mirror(reflecting: v)
    let items = m.children.map { $0.value }
    switch m.displayStyle {
    case .optional: return items.isEmpty ? "null" : zaEncode(items[0], depth + 1)
    case .collection, .tuple: return "[" + items.map { zaEncode($0, depth + 1) }.joined(separator: ",") + "]"
    case .set: return "[" + items.map { zaEncode($0, depth + 1) }.sorted().joined(separator: ",") + "]"
    case .dictionary:
        let pairs = items.map { pair -> String in
            let kv = Array(Mirror(reflecting: pair).children)
            let k = zaEncode(kv[0].value, depth + 1)
            return (k.hasPrefix("\"") ? k : zaText(k)) + ":" + zaEncode(kv[1].value, depth + 1)
        }
        return "{" + pairs.sorted().joined(separator: ",") + "}" // hash order changes between runs
    case .enum: return items.isEmpty ? zaText("\(v)") : "{" + zaText(m.children.first!.label ?? "") + ":" + zaEncode(items[0], depth + 1) + "}"
    case .struct, .class:
        return "{" + m.children.map { zaText($0.label ?? "") + ":" + zaEncode($0.value, depth + 1) }.joined(separator: ",") + "}"
    default: return "{\"$opaque\":\(zaText("\(type(of: v))"))}"
    }
}

/// `ParseError.empty` and `ParseError.bad(3)` are named after the case;
/// other errors after their type.
func zaErrorRecord(_ e: Error) -> String {
    let m = Mirror(reflecting: e)
    var name = "\(type(of: e))"
    if m.displayStyle == .enum { name = m.children.first?.label ?? "\(e)" }
    return "{\"err\":\(zaText(name)),\"msg\":\(zaText(String("\(e)".prefix(200))))"
}

// ------------------------------------------------------------------- main

func zaMain() {
    let argv = CommandLine.arguments
    guard argv.count >= 6 else { zaFail("usage: recorder <run|bench> <source> <function> <cases> <out> [iterations]") }
    guard let text = FileManager.default.contents(atPath: argv[4]) else { zaFail("cannot read \(argv[4])") }
    var raws: [[ZaJson]] = []
    for line in text.split(separator: 10) where line.contains(where: { $0 > 32 }) {
        var p = ZaParser(Array(line))
        guard case .obj(let o) = p.value(), let (_, v) = o.first(where: { $0.0 == "args" }), case .arr(let a) = v else { zaFail("case \(raws.count + 1) has no \"args\"") }
        raws.append(a)
    }
    let env = ProcessInfo.processInfo.environment
    if argv[1] == "run" {
        let effects = env["ZA_EFFECTS"] == "1"
        let first = Int(env["ZA_START"] ?? "") ?? 0
        guard let out = fopen(argv[5], first > 0 ? "ab" : "wb") else { zaFail("cannot write \(argv[5])") }
        for i in raws.indices.dropFirst(first) {
            var a = zaDecode(raws[i], i + 1)
            let before = effects ? zaAfter(a) : ""
            var rec: String
            do { rec = "{\"ok\":" + (try zaCall(&a)) } catch { rec = zaErrorRecord(error) }
            if effects {
                let after = zaAfter(a)
                if after != before { rec += ",\"mut\":" + after }
            }
            fputs(rec + "}\n", out)
            fflush(out) // a trap must not lose finished cases
        }
        fclose(out)
    } else if argv[1] == "bench" {
        let iters = argv.count > 6 ? Int(argv[6]) ?? 1 : 1
        var cases = raws.indices.map { zaDecode(raws[$0], $0 + 1) }
        for i in cases.indices { zaBench(&cases[i]) } // untimed warm-up
        let t0 = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<iters { for i in cases.indices { zaBench(&cases[i]) } }
        let ns = DispatchTime.now().uptimeNanoseconds - t0
        guard let out = fopen(argv[5], "wb") else { zaFail("cannot write \(argv[5])") }
        fputs("{\"cases\":\(cases.count),\"iterations\":\(iters),\"ns\":\(ns)}\n", out)
        fclose(out)
    } else {
        zaFail("unknown mode '\(argv[1])'")
    }
    exit(0)
}

/// Keeps the optimizer from dropping a call whose result is not used.
@inline(never) @_optimize(none) func zaSink<T>(_ x: T) {}

// ------------------------------------------ generated for this function
