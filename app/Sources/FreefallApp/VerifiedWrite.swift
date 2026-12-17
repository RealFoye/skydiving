import Foundation

/// The UI adapter returns nil when the original window, recipient or editor
/// is gone. Only reads can repeat. A timeout is not permission to post again.
enum VerifiedWrite {
    enum Issue: Error { case changed, uncertain }

    static func fill(_ body: String, read: () throws -> String?,
                     claim: () async -> Bool, submit: () -> Bool,
                     wait: () async throws -> Void = { try await Task.sleep(for: .milliseconds(100)) }) async throws {
        guard !body.isEmpty, try read() == "" else { throw Issue.changed }
        try Task.checkCancellation()
        guard await claim() else { throw Issue.changed }
        try Task.checkCancellation()
        guard try read() == "" else { throw Issue.changed }
        try Task.checkCancellation()
        guard submit() else { throw Issue.uncertain }
        // A successful AXSetValue only means the app accepted the request.
        // Wait through transient empty reads, never through a different value.
        for attempt in 0...10 {
            if attempt > 0 { try await wait() }
            try Task.checkCancellation()
            guard let value = try read() else { throw Issue.uncertain }
            if value == body { return }
            if !value.isEmpty { throw Issue.uncertain }
        }
        throw Issue.uncertain
    }
}
