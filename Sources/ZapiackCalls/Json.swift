import Foundation
import ZapiackCore

// The mediasoup protocol is JSON: what the server sends and what the client sends back are objects and lists, and the negotiation reads
// and rewrites them in place. They are kept as small reference types (the same shapes the web client uses), so an edit made deep in the
// negotiation is seen by whoever holds the object, and an object keeps the order its keys were added in, which is the order the SDP is
// written in. Whole numbers are Ints.

final class JObj {
    private(set) var keys: [String] = []
    private var dict: [String: Any] = [:]

    init() {}

    init(_ pairs: [(String, Any?)]) {
        for (k, v) in pairs where v != nil { self[k] = v }
    }

    subscript(key: String) -> Any? {
        get { dict[key] }
        set {
            if let v = newValue {
                if dict[key] == nil { keys.append(key) }
                dict[key] = v
            } else if dict[key] != nil {
                dict[key] = nil
                keys.removeAll { $0 == key }
            }
        }
    }

    var isEmpty: Bool { keys.isEmpty }
    func remove(_ key: String) { self[key] = nil }
    var entries: [(key: String, value: Any)] { keys.map { ($0, dict[$0]!) } }

    /// Keys that hold null are kept out, as JSON has no "undefined" and an absent key is how the protocol says it.
    func has(_ key: String) -> Bool { dict[key] != nil }

    // Typed reads.
    func str(_ k: String) -> String? { dict[k] as? String }
    func int(_ k: String) -> Int? { (dict[k] as? Int) ?? (dict[k] as? Double).map { Int($0) } }
    func bool(_ k: String) -> Bool? { dict[k] as? Bool }
    func obj(_ k: String) -> JObj? { dict[k] as? JObj }
    func list(_ k: String) -> JList? { dict[k] as? JList }
    func objs(_ k: String) -> [JObj] { list(k)?.objs ?? [] }

    /// The list under `key`, made if it is not there yet.
    func ensureList(_ k: String) -> JList {
        if let l = list(k) { return l }
        let l = JList()
        self[k] = l
        return l
    }

    func deepCopy() -> JObj {
        let o = JObj()
        for (k, v) in entries { o[k] = copyJSON(v) }
        return o
    }
}

final class JList {
    var items: [Any]
    init(_ items: [Any] = []) { self.items = items }
    func append(_ x: Any) { items.append(x) }
    var objs: [JObj] { items.compactMap { $0 as? JObj } }
    var count: Int { items.count }
    subscript(i: Int) -> Any {
        get { items[i] }
        set { items[i] = newValue }
    }
    func deepCopy() -> JList { JList(items.map(copyJSON)) }
}

func copyJSON(_ v: Any) -> Any {
    switch v {
    case let o as JObj: return o.deepCopy()
    case let l as JList: return l.deepCopy()
    default: return v
    }
}

/// Reads parsed JSON (from JSONSerialization or ZapiackCore's `JSONValue`) into objects with their keys in a steady order.
func toJ(_ a: Any?) -> Any? {
    switch a {
    case nil, is NSNull: return nil
    case let v as JSONValue:
        switch v {
        case .null: return nil
        case .string(let s): return s
        case .bool(let b): return b
        case .number(let n): return n.truncatingRemainder(dividingBy: 1) == 0 && abs(n) < 9e15 ? Int(n) : n
        case .array(let arr): return JList(arr.compactMap { toJ($0) })
        case .object(let o):
            let j = JObj()
            for k in o.keys.sorted() { if let x = toJ(o[k]) { j[k] = x } }
            return j
        }
    case let s as String: return s
    case let n as NSNumber:
        if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue }
        let d = n.doubleValue
        return d.truncatingRemainder(dividingBy: 1) == 0 && abs(d) < 9e15 ? Int(d) : d
    case let arr as [Any]: return JList(arr.compactMap { toJ($0) })
    case let obj as [String: Any]:
        let j = JObj()
        for k in obj.keys.sorted() { if let x = toJ(obj[k]) { j[k] = x } }
        return j
    case let o as JObj: return o
    case let l as JList: return l
    default: return a
    }
}

/// Back to what JSONSerialization and `JSONValue` take.
func fromJ(_ a: Any?) -> Any {
    switch a {
    case let o as JObj: return Dictionary(uniqueKeysWithValues: o.entries.map { ($0.key, fromJ($0.value)) })
    case let l as JList: return l.items.map(fromJ)
    case nil: return NSNull()
    default: return a!
    }
}

func toJSONValue(_ a: Any?) -> JSONValue {
    switch a {
    case let o as JObj: return .object(Dictionary(uniqueKeysWithValues: o.entries.map { ($0.key, toJSONValue($0.value)) }))
    case let l as JList: return .array(l.items.map { toJSONValue($0) })
    case let s as String: return .string(s)
    case let b as Bool: return .bool(b)
    case let i as Int: return .number(Double(i))
    case let d as Double: return .number(d)
    default: return .null
    }
}

/// True for what JavaScript would call falsy: missing, empty, false or zero.
func falsy(_ v: Any?) -> Bool {
    switch v {
    case nil: return true
    case let s as String: return s.isEmpty
    case let b as Bool: return !b
    case let i as Int: return i == 0
    case let d as Double: return d == 0
    default: return false
    }
}

/// Equality of two JSON-shaped values, key order aside: how a test says two objects are the same.
func sameJSON(_ a: Any?, _ b: Any?) -> Bool {
    switch (a, b) {
    case (nil, nil): return true
    case let (x as JObj, y as JObj): return Set(x.keys) == Set(y.keys) && x.keys.allSatisfy { sameJSON(x[$0], y[$0]) }
    case let (x as JList, y as JList): return x.count == y.count && zip(x.items, y.items).allSatisfy { sameJSON($0, $1) }
    case let (x as String, y as String): return x == y
    case let (x as Bool, y as Bool): return x == y
    case let (x as Int, y as Int): return x == y
    case let (x as Double, y as Double): return x == y
    case let (x as Int, y as Double): return Double(x) == y
    case let (x as Double, y as Int): return x == Double(y)
    default: return false
    }
}

/// An error that carries the service's word for what went wrong.
public struct CallError: Error, LocalizedError, Equatable, Sendable {
    public var message: String
    /// When the server refused: `forbidden`, `invalid`, `rate_limited`...
    public var reason: String?
    public init(_ message: String, reason: String? = nil) { self.message = message; self.reason = reason }
    public var errorDescription: String? { message }
}
