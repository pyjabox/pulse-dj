import Foundation
import PulseJSMath

// JavaScript semantics the analysis port relies on: V8's Math functions (bit-exact), Math.round / min / max,
// stable sorting like Array.prototype.sort, and JSON.stringify's number and string formatting.

enum JS {
    @inline(__always) static func cos(_ x: Double) -> Double { pulse_js_cos(x) }
    @inline(__always) static func sin(_ x: Double) -> Double { pulse_js_sin(x) }
    @inline(__always) static func exp(_ x: Double) -> Double { pulse_js_exp(x) }
    @inline(__always) static func log(_ x: Double) -> Double { pulse_js_log(x) }
    @inline(__always) static func log1p(_ x: Double) -> Double { pulse_js_log1p(x) }
    @inline(__always) static func log2(_ x: Double) -> Double { pulse_js_log2(x) }
    @inline(__always) static func log10(_ x: Double) -> Double { pulse_js_log10(x) }
    /// V8's Math.pow agrees with Darwin's pow (checked on 100k arguments)
    @inline(__always) static func pow(_ x: Double, _ y: Double) -> Double { Foundation.pow(x, y) }

    /// Math.round: nearest integer, halves towards +∞, -0 for [-0.5, 0)
    @inline(__always) static func round(_ x: Double) -> Double {
        let f = x.rounded(.down)
        let r = x - f >= 0.5 ? f + 1 : f
        return r == 0 && x < 0 ? -0.0 : r
    }

    /// Math.max(a, b): NaN wins, +0 > -0
    @inline(__always) static func max(_ a: Double, _ b: Double) -> Double {
        if a > b { return a }
        if b > a { return b }
        if a.isNaN || b.isNaN { return .nan }
        return a.sign == .minus ? b : a
    }

    /// Math.min(a, b): NaN wins, -0 < +0
    @inline(__always) static func min(_ a: Double, _ b: Double) -> Double {
        if a < b { return a }
        if b < a { return b }
        if a.isNaN || b.isNaN { return .nan }
        return a.sign == .minus ? a : b
    }

    static func max(_ values: [Double]) -> Double { values.reduce(-Double.infinity) { max($0, $1) } }
    static func min(_ values: [Double]) -> Double { values.reduce(Double.infinity) { min($0, $1) } }

    /// `x || fallback` for numbers (0 and NaN are falsy)
    @inline(__always) static func or(_ x: Double, _ fallback: Double) -> Double { x == 0 || x.isNaN ? fallback : x }

    /// An integer-valued double as an index, or nil when it is not one (NaN, ±∞, fractional, huge)
    @inline(__always) static func index(_ x: Double) -> Int? {
        guard x.isFinite, x == x.rounded(.down), abs(x) < 9e15 else { return nil }
        return Int(x)
    }
}

extension Array {
    /// Array.prototype.sort with a comparator returning a number (stable; NaN counts as 0)
    func jsSorted(_ compare: (Element, Element) -> Double) -> [Element] {
        enumerated().sorted { a, b in
            let c = compare(a.element, b.element)
            return c < 0 || (!(c > 0) && a.offset < b.offset)
        }.map(\.element)
    }
}

extension Array where Element == Double {
    /// `[...values].sort((a, b) => a - b)`
    func jsSortedAscending() -> [Double] { sorted { $0 < $1 } }
}

/// Pointer into an array's storage shared by `concurrentPerform` iterations that each touch their own elements
struct SharedPointer<T>: @unchecked Sendable {
    let base: UnsafeMutablePointer<T>

    init(_ base: UnsafeMutablePointer<T>) { self.base = base }
    init(_ base: UnsafePointer<T>) { self.base = UnsafeMutablePointer(mutating: base) }

    subscript(i: Int) -> T {
        get { base[i] }
        nonmutating set { base[i] = newValue }
    }
}

// MARK: - JSON.stringify

/// A JSON value with ordered object keys, serialised exactly like JavaScript's JSON.stringify
indirect enum JSONValue {
    case null
    case bool(Bool)
    case number(Double)
    case int(Int)
    case string(String)
    case array([JSONValue])
    case object([(String, JSONValue)])

    static func numbers(_ values: [Double]) -> JSONValue { .array(values.map { .number($0) }) }

    func serialized() -> Data {
        var out: [UInt8] = []
        out.reserveCapacity(1 << 16)
        write(into: &out)
        return Data(out)
    }

    func write(into out: inout [UInt8]) {
        switch self {
        case .null: out.append(contentsOf: "null".utf8)
        case .bool(let b): out.append(contentsOf: (b ? "true" : "false").utf8)
        case .number(let x): out.append(contentsOf: JSONValue.format(x).utf8)
        case .int(let i): out.append(contentsOf: String(i).utf8)
        case .string(let s): JSONValue.quote(s, into: &out)
        case .array(let items):
            out.append(UInt8(ascii: "["))
            for (i, v) in items.enumerated() {
                if i > 0 { out.append(UInt8(ascii: ",")) }
                v.write(into: &out)
            }
            out.append(UInt8(ascii: "]"))
        case .object(let fields):
            out.append(UInt8(ascii: "{"))
            for (i, (k, v)) in fields.enumerated() {
                if i > 0 { out.append(UInt8(ascii: ",")) }
                JSONValue.quote(k, into: &out)
                out.append(UInt8(ascii: ":"))
                v.write(into: &out)
            }
            out.append(UInt8(ascii: "}"))
        }
    }

    /// QuoteJSONString: escapes `"`, `\` and control characters only
    static func quote(_ s: String, into out: inout [UInt8]) {
        out.append(UInt8(ascii: "\""))
        for b in s.utf8 {
            switch b {
            case 0x22: out.append(contentsOf: [0x5C, 0x22])
            case 0x5C: out.append(contentsOf: [0x5C, 0x5C])
            case 0x08: out.append(contentsOf: [0x5C, UInt8(ascii: "b")])
            case 0x0C: out.append(contentsOf: [0x5C, UInt8(ascii: "f")])
            case 0x0A: out.append(contentsOf: [0x5C, UInt8(ascii: "n")])
            case 0x0D: out.append(contentsOf: [0x5C, UInt8(ascii: "r")])
            case 0x09: out.append(contentsOf: [0x5C, UInt8(ascii: "t")])
            case 0..<0x20: out.append(contentsOf: String(format: "\\u%04x", b).utf8)
            default: out.append(b)
            }
        }
        out.append(UInt8(ascii: "\""))
    }

    /// Number::toString (shortest round-trip digits, JavaScript's exponent rules); NaN / ±∞ → null
    static func format(_ x: Double) -> String {
        guard x.isFinite else { return "null" }
        if x == 0 { return "0" }
        // Swift's description gives the shortest round-trip digits; only the layout differs
        var text = abs(x).description
        var exp10 = 0
        if let e = text.firstIndex(where: { $0 == "e" || $0 == "E" }) {
            exp10 = Int(text[text.index(after: e)...])!
            text = String(text[..<e])
        }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        let intPart = String(parts[0])
        let fracPart = parts.count > 1 ? String(parts[1]) : ""
        var digits = Array(intPart + fracPart)
        var n = intPart.count + exp10 // decimal point position relative to the digits
        while digits.first == "0" {
            digits.removeFirst()
            n -= 1
        }
        while digits.last == "0" { digits.removeLast() }
        let k = digits.count
        let s = String(digits)
        var r: String
        if k <= n && n <= 21 {
            r = s + String(repeating: "0", count: n - k)
        } else if 0 < n && n <= 21 {
            r = String(digits[0..<n]) + "." + String(digits[n...])
        } else if -6 < n && n <= 0 {
            r = "0." + String(repeating: "0", count: -n) + s
        } else {
            let e = n - 1
            let sign = e < 0 ? "-" : "+"
            r = k == 1 ? s : String(digits[0]) + "." + String(digits[1...])
            r += "e" + sign + String(abs(e))
        }
        return x < 0 ? "-" + r : r
    }
}

enum JSBase64 {
    static func encode(_ floats: [Float]) -> String {
        floats.withUnsafeBufferPointer { Data(buffer: $0).base64EncodedString() }
    }

    static func encode(_ bytes: [UInt8]) -> String { Data(bytes).base64EncodedString() }
}
