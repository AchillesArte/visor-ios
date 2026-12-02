import Foundation

/// Failure supplied by an I/O adapter before it has a usable HTTP response.
struct McpIOFailure: Error {
    enum Category { case interrupted, unknownHost, connect, noRoute, tls, other }
    let category: Category
    let message: String?
    let className: String

    var sessionError: McpSessionError {
        let text = message ?? ""
        if text.contains("EPERM") || text.range(of: "permission denied", options: .caseInsensitive) != nil {
            return McpSessionError(kind: .localNetwork, message: "Android refused the local network")
        }
        switch category {
        case .interrupted: return McpSessionError(kind: .timeout, message: "the server took too long")
        case .unknownHost: return McpSessionError(kind: .unreachable, message: "no such address (\(text))")
        case .connect, .noRoute: return McpSessionError(kind: .unreachable, message: "nothing answers there")
        case .tls: return McpSessionError(kind: .unreachable, message: "secure connection failed: \(text)")
        case .other: return McpSessionError(kind: .unreachable, message: message ?? className)
        }
    }
}

