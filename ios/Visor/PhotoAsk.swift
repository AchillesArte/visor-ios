import Foundation
import VisorCore

struct PhotoProblem: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

@MainActor
protocol PlanProvider {
    func ask(_ text: String, imageJPEG: Data?) async throws -> String
}

extension ChatGptSession: PlanProvider {}

enum PhotoAsk {
    static func matching(_ rows: [Capture], excluding known: Set<String>, from start: Date, through end: Date) throws -> Capture? {
        let candidates = rows.filter { row in
            guard !known.contains(row.handle), row.type == .photo || row.type == .live,
                  let millis = row.takenAtMillis else { return false }
            let exposure = Date(timeIntervalSince1970: Double(millis) / 1000)
            return exposure >= start.addingTimeInterval(-1) && exposure <= end
        }
        guard candidates.count <= 1 else { throw PhotoProblem("Two photos match. Take one photo and ask again.") }
        return candidates.first
    }
}
