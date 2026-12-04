import Foundation

/// A fast path for the canonical envelope. Anything ambiguous reaches the regular JSON parser.
enum CodexEnvelope {
    static func canSkip(_ data: Data, from start: Int, to end: Int) -> Bool {
        let limit = min(end, start + 384)
        var cursor = start

        func whitespace() {
            while cursor < limit && [9, 10, 13, 32].contains(data[cursor]) { cursor += 1 }
        }

        func consume(_ byte: UInt8) -> Bool {
            whitespace()
            guard cursor < limit, data[cursor] == byte else { return false }
            cursor += 1
            return true
        }

        func string() -> String? {
            guard consume(34) else { return nil }
            let begin = cursor
            while cursor < limit {
                let byte = data[cursor]
                if byte == 34 {
                    let result = String(bytes: data[begin..<cursor], encoding: .utf8)
                    cursor += 1
                    return result
                }
                // A quoted escape may hide a structural character. Defer those cases.
                if byte == 92 || byte < 32 { return nil }
                cursor += 1
            }
            return nil
        }

        guard consume(123), var key = string(), consume(58) else { return false }
        if key == "timestamp" {
            guard string() != nil, consume(44), let next = string(), consume(58) else { return false }
            key = next
        }
        guard key == "type", let type = string() else { return false }
        // Exclude only the known content envelope. Usage and unknown versions take the full path.
        return type == "response_item"
    }
}
