import Foundation

/// Incremental Okio readUtf8Line semantics. A lone carriage return is data.
public struct AssistantEventStream {
    private var partial: [UInt8] = []
    private var event = ""
    private var data: [String] = []
    private var stopped = false

    public init() {}

    public mutating func feed(_ bytes: Data, onEvent: (String, String) -> Bool) {
        for byte in bytes {
            guard !stopped else { return }
            if byte == 10 {
                if partial.last == 13 { partial.removeLast() }
                consume(onEvent)
            } else {
                partial.append(byte)
            }
        }
    }

    public mutating func finish(onEvent: (String, String) -> Bool) {
        guard !stopped else { return }
        if !partial.isEmpty { consume(onEvent) }
        if !stopped { dispatch(onEvent) }
        stopped = true
    }

    private mutating func consume(_ onEvent: (String, String) -> Bool) {
        defer { partial.removeAll(keepingCapacity: true) }
        if partial.isEmpty { dispatch(onEvent); return }
        let colon = partial.firstIndex(of: 58) ?? partial.count
        let field = String(decoding: partial[..<colon], as: UTF8.self)
        var start = min(colon + 1, partial.count)
        if start < partial.count && partial[start] == 32 { start += 1 }
        let value = String(decoding: partial[start...], as: UTF8.self)
        switch field {
        case "event": event = value
        case "data": data.append(value)
        default: break
        }
    }

    private mutating func dispatch(_ onEvent: (String, String) -> Bool) {
        if !data.isEmpty {
            stopped = !onEvent(event.isEmpty ? "message" : event, data.joined(separator: "\n"))
        }
        data.removeAll(keepingCapacity: true)
        event = ""
    }
}

