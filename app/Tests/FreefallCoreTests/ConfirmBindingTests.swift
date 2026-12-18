import Testing
import FreefallCore

@Test func rejectMissingReplayedCancelledOrUnboundConfirmation() {
    var gate = ConfirmBindingGuard()
    let first = ConfirmContext(frontmostApp: "Notes", focusTitle: "Draft")
    let decision1 = gate.approve(confirmID: "missing", current: first)
    #expect(!decision1)
    gate.propose(confirmID: "empty", cmdID: "c", context: ConfirmContext())
    let decision2 = gate.approve(confirmID: "empty", current: first)
    #expect(!decision2)
    gate.propose(confirmID: "cancel", cmdID: "c", context: first)
    gate.cancel(confirmID: "cancel")
    let decision3 = gate.approve(confirmID: "cancel", current: first)
    #expect(!decision3)
    gate.propose(confirmID: "valid", cmdID: "c", context: first)
    let decision4 = gate.approve(confirmID: "valid", current: first)
    #expect(decision4)
    #expect(gate.hasApproval(for: "c") && !gate.hasApproval(for: "other"))
    #expect(gate.verifyAndConsume(cmdID: "c", current: first) == nil)
    #expect(!gate.hasApproval(for: "c"))
    let decision5 = gate.approve(confirmID: "valid", current: first)
    #expect(!decision5)
}

@Test func rejectNewDialogDuringEitherApprovalInterval() {
    let first = ConfirmContext(frontmostApp: "Notes", focusTitle: "Draft")
    let changed = ConfirmContext(frontmostApp: "Notes", focusTitle: "Draft", focusContext: "Replace?")
    var gate = ConfirmBindingGuard()
    gate.propose(confirmID: "a", cmdID: "c", context: first)
    let decision6 = gate.approve(confirmID: "a", current: changed)
    #expect(!decision6)
    gate.propose(confirmID: "b", cmdID: "c", context: first)
    let decision7 = gate.approve(confirmID: "b", current: first)
    #expect(decision7)
    #expect(gate.verifyAndConsume(cmdID: "c", current: changed)?.hasPrefix("confirm_stale:") == true)
    #expect(!gate.hasApproval(for: "c"))
}

@Test func aCommandIDCannotAuthorizeAReplacementOperationOrTable() {
    let ctx = ConfirmContext(frontmostApp: "Notes")
    var gate = ConfirmBindingGuard()
    for (line, table, allowed) in [("press #2", "A", false), ("press #1", "B", false), ("press #1", "A", true)] {
        gate.propose(confirmID: "review", cmdID: "c", context: ctx, operation: "press #1", table: "A")
        let approved = gate.approve(confirmID: "review", current: ctx)
        #expect(approved)
        let failure = gate.verifyAndConsume(cmdID: "c", current: ctx, operation: line, table: table)
        #expect((failure == nil) == allowed)
        #expect(!gate.hasApproval(for: "c"))
    }
}
