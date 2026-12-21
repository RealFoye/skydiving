import Foundation
import FreefallCore
import Testing
@testable import FreefallApp

private func step(_ id: String, _ line: String) -> Step {
    Step(id: id, line: line, text: line, status: .done)
}

@Test func runSummaryOmitsRawTextEvenInImportedHistory() throws {
    let secret = "private-not-for-the-summary"
    var input = step("1", "type \"\(secret)\"")
    input.via = secret
    input.elapsedMs = 1230
    input.frontAppCode = ReceiptApp.known("com.apple.Safari")?.rawValue
    var other = step("2", secret)
    other.frontAppCode = secret
    other.ok = false
    other.failureCode = secret
    let record = TaskRecord(id: secret, title: secret, state: "stopped", started: Date(), mode: "drive",
                            notes: [secret], steps: [input, other], stopReason: "user-input", questionWaitMs: 2550)
    let summary = record.receiptSummary
    #expect(!summary.contains(secret))
    #expect(summary.contains("Safari") && summary.contains("+1.2"))
    #expect(summary.contains(input.summaryAction) && summary.contains(other.failureText))
    #expect(ReceiptApp.known("com.apple.Safari.\(secret)") == nil)
    let old = step("3", "click 100 200")
    let roundTrip = try JSONDecoder().decode(Step.self, from: JSONEncoder().encode(old))
    #expect(roundTrip.receiptStamp.isEmpty)
}

@Test func userStopsAreSeparateFromErrorsAndArbitraryTextIsNotSaved() throws {
    var records: [TaskRecord] = []
    var t = TaskUpdated(taskID: "4", state: "stopped", title: "Draw", notes: ["detail"])
    t.stop_reason = "user-input"
    TaskBook.update(t, session: "s", mode: "drive", in: &records)
    #expect(records[0].userStopped && !records[0].landed)
    #expect(records[0].resultNote != "detail")
    t.stop_reason = "escape"
    TaskBook.update(t, session: "s", mode: "drive", in: &records)
    #expect(records[0].userStopped)
    t.stop_reason = "untrusted"
    TaskBook.update(t, session: "s", mode: "drive", in: &records)
    #expect(!records[0].userStopped && records[0].stopReason == nil)
    records[0].questionWaitMs = 1234
    let data = try JSONEncoder().encode(records)
    let restored = try JSONDecoder().decode([TaskRecord].self, from: data)
    #expect(restored[0].questionWaitMs == 1234)
}

@Test func aRestartedBrainStartsANewRecordForTheSameTaskID() {
    var tasks: [TaskRecord] = []
    let first = Date(timeIntervalSince1970: 1000)
    TaskBook.update(TaskUpdated(taskID: "1", state: "active", title: "open Google Chrome"), session: "s_a", mode: "background", in: &tasks, now: first)
    TaskBook.record(step("c_000000000001", "press cmd+space"), session: "s_a", in: &tasks)
    TaskBook.update(TaskUpdated(taskID: "1", state: "done", title: "open Google Chrome"), session: "s_a", mode: "background", in: &tasks, now: first.addingTimeInterval(5))

    // The brain restarts: task "1" and command c_000000000001 again.
    let second = Date(timeIntervalSince1970: 2000)
    TaskBook.update(TaskUpdated(taskID: "1", state: "active", title: "search YouTube"), session: "s_b", mode: "drive", in: &tasks, now: second)
    TaskBook.record(step("c_000000000001", "click 10 10"), session: "s_b", in: &tasks)
    TaskBook.update(TaskUpdated(taskID: "1", state: "done", title: "search YouTube"), session: "s_b", mode: "drive", in: &tasks, now: second.addingTimeInterval(3))

    #expect(tasks.count == 2)
    let new = tasks[0], old = tasks[1]
    #expect(new.id != old.id)
    #expect(new.title == "search YouTube" && new.mode == "drive" && new.started == second)
    #expect(new.ended == second.addingTimeInterval(3))
    #expect(new.steps.map(\.line) == ["click 10 10"])
    #expect(old.title == "open Google Chrome" && old.mode == "background" && old.started == first)
    #expect(old.ended == first.addingTimeInterval(5))
    #expect(old.steps.map(\.line) == ["press cmd+space"])
}

@Test func stepsAndClocksIgnoreStaleRecordsFromHistory() {
    // An older record (raw task id, no run) left "active" when the app quit.
    var tasks = [TaskRecord(id: "1", title: "old", state: "active", started: Date(timeIntervalSince1970: 0), mode: "background",
                            steps: [step("c_000000000001", "press cmd+space")])]
    TaskBook.record(step("c_000000000001", "type x"), session: "s_b", in: &tasks)
    #expect(tasks[0].steps.map(\.line) == ["press cmd+space"])
    #expect(TaskBook.stepIndex(cmd: "c_000000000001", session: "s_b", in: tasks) == nil)

    TaskBook.update(TaskUpdated(taskID: "1", state: "active", title: "new"), session: "s_b", mode: "drive", in: &tasks)
    TaskBook.record(step("c_000000000001", "type x"), session: "s_b", in: &tasks)
    #expect(tasks.count == 2)
    #expect(tasks[0].steps.map(\.line) == ["type x"])
    #expect(tasks[1].steps.map(\.line) == ["press cmd+space"])
    #expect(TaskBook.stepIndex(cmd: "c_000000000001", session: "s_b", in: tasks)! == (0, 0))
}

@Test func olderHistoryFilesStillLoad() throws {
    let json = """
    [{"id":"2","title":"open Google Chrome","state":"done","started":700000000,"ended":700000010,"mode":"background","notes":[],
      "steps":[{"id":"c_000000000001","line":"press cmd+space","text":"Pressed cmd+space","status":"done","ok":true,"via":"pid-events"}]}]
    """
    let tasks = try JSONDecoder().decode([TaskRecord].self, from: Data(json.utf8))
    #expect(tasks.count == 1 && tasks[0].id == "2" && tasks[0].run == nil && tasks[0].steps.count == 1)
}
