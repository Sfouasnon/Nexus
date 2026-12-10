import Foundation

/// One `key: value` line from a multi-line HyperDeck response.
public struct HyperDeckField: Equatable, Sendable {
    public var key: String
    public var value: String

    public init(_ key: String, _ value: String) {
        self.key = key
        self.value = value
    }
}

/// One complete response from a HyperDeck, framed per the HyperDeck Ethernet Protocol.
///
/// The protocol frames responses two ways, and getting this wrong is the bug that
/// made Nexus's first HyperDeck client misreport errors:
///
/// - A **simple** response is one line, `200 ok` or `100 syntax error`, ended by a
///   single newline. Nothing follows it.
/// - A **multi-line** response has a header line that ends in a colon,
///   `208 transport info:`, then `key: value` lines, ended by a blank line.
public struct HyperDeckResponse: Equatable, Sendable {
    public enum Category: Equatable, Sendable {
        /// 1xx: the command failed.
        case failure
        /// 2xx: the command succeeded, with or without data.
        case success
        /// 5xx: an asynchronous message the deck sent on its own (notify, connection info).
        case asynchronous
        /// Any other code. The protocol reserves these; treat them as informational.
        case other
    }

    public var code: Int
    /// The header text after the code, without the trailing colon: `transport info`.
    public var text: String
    /// The body lines in order. Empty for a simple response.
    public var fields: [HyperDeckField]

    public init(code: Int, text: String, fields: [HyperDeckField] = []) {
        self.code = code
        self.text = text
        self.fields = fields
    }

    public var category: Category {
        switch code {
        case 100...199: return .failure
        case 200...299: return .success
        case 500...599: return .asynchronous
        default: return .other
        }
    }

    /// The first value for `key`, compared case-insensitively.
    public func value(_ key: String) -> String? {
        let wanted = key.lowercased()
        return fields.first { $0.key.lowercased() == wanted }?.value
    }

    /// All fields as a dictionary with lower-cased keys. Later duplicates win.
    public var dictionary: [String: String] {
        var result: [String: String] = [:]
        for field in fields { result[field.key.lowercased()] = field.value }
        return result
    }
}

public enum HyperDeckParserEvent: Equatable, Sendable {
    case response(HyperDeckResponse)
    /// A header line that does not start with a three-digit code. Reported, never fatal.
    case malformed(String)
}

/// Incremental parser: feed bytes as they arrive, collect complete responses.
///
/// Pure value type with no I/O, so every framing rule is unit-testable.
public struct HyperDeckProtocolParser: Sendable {
    private var pending = Data()
    private var header: (code: Int, text: String)?
    private var fields: [HyperDeckField] = []

    /// Guards against a peer that never sends a newline.
    public static let maximumLineLength = 64 * 1024

    public init() {}

    public mutating func feed(_ data: Data) -> [HyperDeckParserEvent] {
        pending.append(data)
        var events: [HyperDeckParserEvent] = []
        while let newline = pending.firstIndex(of: 0x0A) {
            var lineData = pending[pending.startIndex..<newline]
            if lineData.last == 0x0D { lineData = lineData.dropLast() }
            pending.removeSubrange(pending.startIndex...newline)
            let line = String(decoding: lineData, as: UTF8.self)
            if let event = consume(line: line) { events.append(event) }
        }
        if pending.count > Self.maximumLineLength {
            events.append(.malformed(String(decoding: pending.prefix(80), as: UTF8.self)))
            pending.removeAll()
        }
        return events
    }

    /// Ends the stream. A multi-line response cut off by a disconnect is delivered
    /// with what arrived, because its fields are still true.
    public mutating func finish() -> [HyperDeckParserEvent] {
        var events: [HyperDeckParserEvent] = []
        if !pending.isEmpty {
            let line = String(decoding: pending, as: UTF8.self)
            pending.removeAll()
            if let event = consume(line: line) { events.append(event) }
        }
        if let header {
            events.append(.response(HyperDeckResponse(code: header.code, text: header.text, fields: fields)))
            self.header = nil
            fields = []
        }
        return events
    }

    public mutating func reset() {
        pending.removeAll()
        header = nil
        fields = []
    }

    private mutating func consume(line: String) -> HyperDeckParserEvent? {
        if let current = header {
            if line.isEmpty {
                let response = HyperDeckResponse(code: current.code, text: current.text, fields: fields)
                header = nil
                fields = []
                return .response(response)
            }
            fields.append(Self.field(from: line))
            return nil
        }

        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return nil }
        guard let (code, rest) = Self.splitCode(trimmed) else { return .malformed(trimmed) }
        if rest.hasSuffix(":") {
            header = (code, String(rest.dropLast()).trimmingCharacters(in: .whitespaces))
            fields = []
            return nil
        }
        return .response(HyperDeckResponse(code: code, text: rest))
    }

    private static func splitCode(_ line: String) -> (Int, String)? {
        let digits = line.prefix(3)
        guard digits.count == 3, digits.allSatisfy(\.isASCII), let code = Int(digits) else { return nil }
        let rest = line.dropFirst(3)
        guard rest.isEmpty || rest.first == " " else { return nil }
        return (code, rest.trimmingCharacters(in: .whitespaces))
    }

    private static func field(from line: String) -> HyperDeckField {
        guard let colon = line.firstIndex(of: ":") else { return HyperDeckField(line, "") }
        let key = line[..<colon].trimmingCharacters(in: .whitespaces)
        let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        return HyperDeckField(key, value)
    }
}
