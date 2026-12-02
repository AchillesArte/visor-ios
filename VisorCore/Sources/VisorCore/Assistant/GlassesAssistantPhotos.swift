import Foundation

/// Service 53 delivers the image ID, HEIC chunks, and a close in separate messages.
public final class GlassesPhotos: Responder {
    public static let service = 53
    private let lock = NSLock()
    private var parts: [UInt8] = []
    private var id = ""
    private var recent = KMap<[UInt8]>()
    private let arrived: (String, [UInt8]) -> Void

    public init(arrived: @escaping (String, [UInt8]) -> Void = { _, _ in }) {
        self.arrived = arrived
    }

    public func respond(_ message: DataXMessage, _ connection: DataXConnection) async throws {
        receive(message.info.messageType, message.payload)
    }

    public func receive(_ type: Int, _ payload: [UInt8]) {
        let finished: (String, [UInt8])? = lock.withLock {
            switch type {
            case 1:
                let raw = try? Wire.parse(payload).bytes(1)
                id = raw?.count == 16 ? uuidText(raw!) : ""
                parts.removeAll(keepingCapacity: true)
            case 2: parts.append(contentsOf: payload)
            case 3:
                guard !parts.isEmpty else { break }
                let photo = parts
                parts.removeAll(keepingCapacity: true)
                if !id.isEmpty {
                    recent[id] = photo
                    if recent.count > 4, let first = recent.keys.first { recent[first] = nil }
                }
                return (id, photo)
            default: break
            }
            return nil
        }
        if let (id, photo) = finished { arrived(id, photo) }
    }

    public func take(_ id: String) -> [UInt8]? {
        lock.withLock { defer { recent[id] = nil }; return recent[id] }
    }
}
