import Foundation

/// Snapshot of the active app and focus context captured when the user approves
/// a confirmation prompt. If the target shifts before the confirmed command runs,
/// the approval is invalidated (`confirm_stale`) instead of executing blindly.
public struct ConfirmContext: Equatable, Sendable {
    public var frontmostApp: String?
    public var focusRole: String?
    public var focusTitle: String?
    public var focusContext: String?

    public init(
        frontmostApp: String? = nil,
        focusRole: String? = nil,
        focusTitle: String? = nil,
        focusContext: String? = nil
    ) {
        self.frontmostApp = frontmostApp?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.focusRole = focusRole?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.focusTitle = focusTitle?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.focusContext = focusContext?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    public var isEmpty: Bool {
        frontmostApp == nil && focusRole == nil && focusTitle == nil && focusContext == nil
    }

    public func driftReason(comparedTo current: ConfirmContext, stage: String = "after confirmation") -> String? {
        if current.frontmostApp != frontmostApp {
            return "confirm_stale: frontmost app changed \(stage)"
        }
        if current.focusContext != focusContext {
            return "confirm_stale: window or dialog context changed \(stage)"
        }
        if current.focusTitle != focusTitle {
            return "confirm_stale: focused target changed \(stage)"
        }
        if current.focusRole != focusRole {
            return "confirm_stale: focused control changed \(stage)"
        }
        return nil
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// Tracks 3-point execution context bindings (prompt -> approval -> execution)
/// for confirmed commands so a window or focus shift at any stage aborts safely.
public struct ConfirmBindingGuard: Sendable {
    private struct Proposed: Sendable {
        var cmdID: String
        var context: ConfirmContext
        var operation: String?
        var table: String?
    }

    private var proposed: [String: Proposed] = [:]
    private var bindings: [String: Proposed] = [:]

    public init() {}

    /// Capture the active context when the confirmation prompt is first shown.
    public mutating func propose(confirmID: String, cmdID: String, context: ConfirmContext,
                                 operation: String? = nil, table: String? = nil) {
        guard !confirmID.isEmpty else { return }
        proposed[confirmID] = Proposed(cmdID: cmdID, context: context, operation: operation, table: table)
    }

    /// Verify that the context did not drift between prompt presentation and
    /// user approval. Returns true and binds `cmdID` when safe; returns false
    /// when the target shifted so the client must deny instead of approving.
    public mutating func approve(confirmID: String, current: ConfirmContext) -> Bool {
        guard let item = proposed.removeValue(forKey: confirmID), !item.cmdID.isEmpty,
              !item.context.isEmpty, bindings[item.cmdID] == nil,
              item.context.driftReason(comparedTo: current, stage: "before approval") == nil else {
            return false
        }
        bindings[item.cmdID] = item
        return true
    }

    public func hasApproval(for cmdID: String) -> Bool { bindings[cmdID] != nil }

    public mutating func cancel(confirmID: String) {
        proposed.removeValue(forKey: confirmID)
    }

    public mutating func bind(cmdID: String, context: ConfirmContext) {
        guard !cmdID.isEmpty, !context.isEmpty else { return }
        bindings[cmdID] = Proposed(cmdID: cmdID, context: context, operation: nil, table: nil)
    }

    /// Consume and verify the saved context for `cmdID`.
    /// Returns nil when allowed, or a non-recoverable `confirm_stale` error if the
    /// frontmost app, dialog context, or focused element shifted after approval.
    public mutating func verifyAndConsume(cmdID: String, current: ConfirmContext,
                                          operation: String? = nil, table: String? = nil) -> String? {
        guard let saved = bindings.removeValue(forKey: cmdID) else { return nil }
        if let line = saved.operation, line.utf8.elementsEqual((operation ?? "").utf8) == false {
            return "confirm_stale: approved operation changed"
        }
        if let id = saved.table, id != table { return "confirm_stale: approved table changed" }
        return saved.context.driftReason(comparedTo: current, stage: "after confirmation")
    }

    public mutating func clear() {
        proposed.removeAll()
        bindings.removeAll()
    }
}
