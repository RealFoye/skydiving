import Foundation

/// A single submission followed only by observations. Even a failed AXPress
/// can have reached the app, so never turn a timeout into another press.
enum VerifiedDelivery {
    enum Issue: Error { case notSubmitted, uncertain }
    struct Observation: Equatable {
        let editor: String
        let outgoing: Int
    }

    static func submit(_ body: String, read: () -> Observation?, authorize: () async -> Bool,
                       press: () -> Bool,
                       wait: () async throws -> Void = { try await Task.sleep(for: .milliseconds(150)) }) async throws {
        guard !body.isEmpty, !Task.isCancelled, let baseline = read(), baseline.editor == body,
              await authorize(), !Task.isCancelled, read() == baseline, !Task.isCancelled else {
            throw Issue.notSubmitted
        }
        guard press() else { throw Issue.uncertain }
        for _ in 0..<16 {
            try await wait()
            guard !Task.isCancelled, let after = read() else { throw Issue.uncertain }
            if after.editor.isEmpty && after.outgoing > baseline.outgoing { return }
            if !after.editor.isEmpty && after.editor != body { break }
        }
        throw Issue.uncertain
    }
}
