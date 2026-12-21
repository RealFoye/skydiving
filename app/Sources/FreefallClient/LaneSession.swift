import AppKit
import FreefallCore

/// One card per independent connection. Only these local, in-memory
/// snapshots reach the panel. Lane replies never enter regular task history.
public struct LaneProgress: Equatable {
    public enum Stage: Equatable {
        case connecting, running, paused, checking, confirming, applying, done, stopped, failed
    }

    public struct Review: Equatable {
        public let id: String
        public let control: String
        public let operation: String
        public let detail: String?
        public let expires: Date
    }

    public internal(set) var stage: Stage = .connecting
    public internal(set) var review: Review?
    public internal(set) var reply: String?
    public internal(set) var reason: String?
    public internal(set) var actions = 0
    public var ended: Bool { [.done, .stopped, .failed].contains(stage) }
    public init() {}
}

/// Owns a dedicated ClientSession, socket, AX queue, table store and approval
/// guard. It never calls the regular client's start, handle or pump: they
/// negotiate other capabilities and can post physical input. All control
/// state lives on the main queue. Every AX read and write runs off it.
public final class LaneSession {
    public let lane: LaneIdentity
    public var onProgress: (LaneProgress) -> Void = { _ in }
    public var onCursor: (CGPoint?) -> Void = { _ in }
    public private(set) var progress = LaneProgress() {
        didSet { if oldValue != progress { onProgress(progress) } }
    }

    private let client: ClientSession
    private let window: LaneWindow
    private let goal: String
    private let gate: LaneGate
    /// Full authority: each review is answered yes as soon as it is checked.
    private let fullAuthority: Bool
    /// Read-only seams for the offline socket tests. Even a synthetic
    /// preflight cannot bypass the executor's real, final window check.
    var readWindow: (() -> Bool) -> LaneWindow.Read?
    var inspectControl: (ElementEntry<AXNode>, Command) -> LaneWindow.Check?
    private var timer: Timer?
    private var sentGoal = false
    private var reading = false
    private var resuming = false
    private var nextRead = 0.0
    private var table = LaneTableSequence()
    private var taskID: String?
    private var seen = Set<String>()
    private var confirmations = Set<String>()
    private var deferred: (Envelope, Double)?
    private var deadline = 0.0
    private var current: String?
    private var pending: Proposal?
    private var approved: Proposal?
    private var attempted: [(AXNode, Command)] = []

    private struct Proposal {
        let wire: WireCommand
        let action: Command
        let entry: ElementEntry<AXNode>
        let check: LaneWindow.Check
        let id: String
        let remote: Bool
    }

    public init?(lane: LaneIdentity, window: LaneWindow, goal: String, url: URL, gate: LaneGate, countdown: Int,
                 fullAuthority: Bool = false) {
        guard lane.window == window.identity, LanePlan.validGoal(goal) else { return nil }
        self.lane = lane
        self.window = window
        readWindow = window.read(continueReading:)
        inspectControl = window.check(_:action:)
        self.goal = goal
        self.gate = gate
        self.fullAuthority = fullAuthority
        var config = SessionConfig()
        config.brainURL = url
        config.mode = .background
        config.targetApp = window.identity.app
        config.captureMode = .app
        config.captureEnabled = false
        config.inputTap = false
        config.confirmations = true
        config.confirmCountdown = Double(min(10, max(1, countdown)))
        client = ClientSession(config: config)
        client.tables = ElementTableStore(capacity: 1, namespace: lane.namespace)
    }

    private var now: Double { client.clock.now() }
    private var live: Bool { !progress.ended && gate.ticket(lane.id) != nil }

    public func start() { start(using: { $0.connectOnce() }) }

    func start(using open: (BrainConnection) -> Void) {
        guard live, timer == nil else { return }
        let socket = client.connection
        socket.onOpen = { [weak self] in
            guard let self, self.live else { return }
            self.client.send(EventType.sessionCreate, self.lane.create)
        }
        socket.onEvent = { [weak self] event in self?.receive(event) }
        socket.onMedia = { [weak self] _ in self?.invalid() }
        socket.onClose = { [weak self] _ in
            self?.fail(tr("连接中断，请核对窗口中的结果。", "Connection lost. Check the window for changes."))
        }
        deadline = now + 15
        let t = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in self?.tick() }
        timer = t
        RunLoop.main.add(t, forMode: .common)
        open(socket)
    }

    private func tick() {
        guard !progress.ended else { return }
        if now >= deadline {
            if let proposal = pending, proposal.remote { deny(proposal.id) }
            fail(tr("等待超时，已停止。请先核对窗口。", "Timed out and stopped. Check the window first."))
        } else if live, sentGoal, progress.stage == .running, now >= nextRead {
            refresh()
        }
    }

    private func refresh() {
        guard let ticket = gate.ticket(lane.id), !reading, !progress.ended else { return }
        reading = true
        client.axWork.async { [weak self, gate, readWindow] in
            let read = readWindow { gate.accepts(ticket) }
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.progress.ended else { return }
                self.reading = false
                guard gate.accepts(ticket) else {
                    if self.resuming { self.refresh() }
                    return
                }
                // Never swap out a table in the middle of approval.
                guard self.current == nil, self.now < self.deadline else { return }
                guard let read else { self.stale(); return }
                self.publish(read)
            }
        }
    }

    private func publish(_ read: LaneWindow.Read) {
        let entries = read.entries
        guard !entries.isEmpty else {
            fail(tr("这个窗口没有可用的具名控件。", "No accessible named controls in this window."))
            return
        }
        let size = [Int(ceil(read.frame.width)), Int(ceil(read.frame.height))]
        let id: String
        if let last = client.lastTable, last.size == size, ElementOrdering.sameTable(last.entries, entries),
           zip(last.entries, entries).allSatisfy({ a, b in a.snapshot == b.snapshot && CFEqual(a.ref.element, b.ref.element) }) {
            id = last.id
        } else {
            id = client.tables.add(entries)
            client.lastTable = (id, entries, size)
        }
        guard let payload = table.publish(table: id, size: size, entries: entries.map(\.info), truncated: read.truncated)
        else { invalid(); return }
        client.send(EventType.axElements, payload)
        nextRead = now + 0.8
        if (!sentGoal || resuming), let point = entries.first?.snapshot.center {
            onCursor(CGPoint(x: point.x, y: point.y))
        }
        if !sentGoal {
            sentGoal = true
            progress.stage = .running
            deadline = now + 60
            client.send(EventType.inputTextAppend, InputTextAppend(text: goal))
        } else if resuming {
            resuming = false
            progress.stage = .running
            client.send(EventType.clientState, LaneIdentity.state(paused: false))
            if let (event, received) = deferred {
                deferred = nil
                receive(event, received: received)
            }
        }
    }

    public func togglePause() {
        guard !progress.ended else { return }
        if progress.stage == .paused {
            guard now < deadline, gate.resume(lane.id) else { stale(); return }
            resuming = true
            progress.stage = .checking
            refresh()  // resolve and republish before the server may continue
        } else if progress.stage == .running, current == nil, gate.pause(lane.id) {
            progress.stage = .paused
            deadline = now + 50
            onCursor(nil)
            client.send(EventType.clientState, LaneIdentity.state(paused: true))
        }
    }

    private func receive(_ event: Envelope, received: Double? = nil) {
        guard !progress.ended else { return }
        guard lane.accepts(event, session: client.sessionID), now < deadline else { invalid(); return }
        let arrival = received ?? now
        if event.type == EventType.sessionCreated {
            guard let created = try? event.payload(SessionCreated.self), live else { invalid(); return }
            client.acceptLane(created)
            refresh()
            return
        }
        if [EventType.commands, EventType.confirmRequest].contains(event.type) {
            guard sentGoal else { invalid(); return }
            if progress.stage == .paused || resuming {
                guard deferred == nil else { invalid(); return }
                deferred = (event, arrival)
                deadline = min(deadline, arrival + 22)
                return
            }
            guard live else { return }
        }
        switch event.type {
        case EventType.commands:
            guard let payload = try? event.payload(CommandsEvent.self), payload.cmds.count == 1,
                  var wire = payload.cmds.first else { invalid(); return }
            if wire.frame_seq == nil { wire.frame_seq = payload.frame_seq }
            receiveCommand(wire, received: arrival)
        case EventType.confirmRequest:
            guard let request = try? event.payload(ConfirmRequest.self) else { invalid(); return }
            receiveReview(request, received: arrival)
        case EventType.taskUpdated:
            guard sentGoal, let task = try? event.payload(TaskUpdated.self), !task.task_id.isEmpty,
                  taskID == nil || task.task_id == taskID else { invalid(); return }
            taskID = task.task_id
            if task.state == "done" || task.state == "stopped" {
                if let note = task.notes?.last, progress.reply == nil { progress.reply = String(note.prefix(4000)) }
                end(task.state == "done" && current == nil ? .done : .stopped)
            }
        case EventType.say:
            if let say = try? event.payload(SayEvent.self) { progress.reply = String(say.text.prefix(4000)) }
        case EventType.error:
            fail(tr("服务未能完成这项任务，请核对目标应用。", "The task could not finish. Check the target app."))
        case EventType.inkDraw:
            // Lane ink has no trusted coordinate mapping. Only a checked
            // point #N can move the cursor. Raw drawing requests are inert.
            if let ink = try? event.payload(InkDraw.self), ink.shape == "clear" { onCursor(nil) }
        default: break  // no live, dictation, memory, capture, AX query or speaker
        }
    }

    private func receiveReview(_ request: ConfirmRequest, received: Double) {
        guard current == nil, !request.confirm_id.isEmpty, confirmations.insert(request.confirm_id).inserted,
              let commandID = request.cmd_id, !seen.contains(commandID),
              let line = request.operation, let id = request.element_table, id == table.table,
              let n = LaneIdentity.parseCommand(line)?.element, request.countdown_s.isFinite, request.countdown_s > 0
        else { invalid(); return }
        let wire = WireCommand(cmdID: commandID, line: line, frameSeq: table.seq, mode: "background",
                               element: .init(table: id, n: n), axOnly: true)
        guard let action = lane.command(wire), action.isMutating else { invalid(); return }
        deadline = received + min(50, request.countdown_s)
        present(wire, action: action, request: request)
    }

    private func receiveCommand(_ wire: WireCommand, received: Double) {
        guard let action = lane.command(wire), table.accepts(wire), seen.insert(wire.cmd_id).inserted,
              seen.count <= 256 else { invalid(); return }
        if let proposal = approved {
            guard current == wire.cmd_id, proposal.wire.cmd_id == wire.cmd_id,
                  proposal.wire.line.utf8.elementsEqual(wire.line.utf8), proposal.wire.element == wire.element,
                  action == proposal.action else { stale(); return }
            approved = nil
            deadline = min(deadline, received + 22)
            execute(wire, action: action, entry: proposal.entry, check: proposal.check)
            return
        }
        guard current == nil else { invalid(); return }
        deadline = received + 22
        guard now < deadline else { stale(); return }
        if action.isMutating {
            // The server need not request a review for a low-risk action.
            // Locally every write or press still needs an explicit decision.
            present(wire, action: action, request: nil)
            return
        }
        current = wire.cmd_id
        progress.stage = .checking
        switch action {
        case .pointElement:
            guard let ref = wire.element, let entry = client.tables.lookup(table: ref.table, n: ref.n) else { stale(); return }
            execute(wire, action: action, entry: entry, check: nil)
        case .wait(let ms):
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms)) { [weak self] in
                self?.finish(wire, outcome: ExecOutcome(ok: true, via: "noop"))
            }
        case .done(let text), .say(let text), .note(let text):
            if !text.isEmpty { progress.reply = String(text.prefix(4000)) }
            finish(wire, outcome: ExecOutcome(ok: true, via: "noop"))
        default: invalid()
        }
    }

    private func present(_ wire: WireCommand, action: Command, request: ConfirmRequest?) {
        guard now < deadline, let ref = wire.element, let entry = client.tables.lookup(table: ref.table, n: ref.n),
              let ticket = gate.ticket(lane.id) else { stale(); return }
        current = wire.cmd_id
        progress.stage = .checking
        client.axWork.async { [weak self, gate, inspectControl] in
            guard gate.accepts(ticket) else { return }
            let check = inspectControl(entry, action)
            DispatchQueue.main.async { [weak self] in
                guard let self, gate.accepts(ticket), self.current == wire.cmd_id else { return }
                guard let check, self.now < self.deadline else { self.stale(); return }
                // Start the local countdown when the user can see the
                // operation. A slow AX read never extends the wire deadline.
                self.deadline = min(self.deadline, self.now + self.client.confirmCountdown)
                let id = request?.confirm_id ?? UUID().uuidString
                self.client.confirmGuard.propose(confirmID: id, cmdID: wire.cmd_id, context: check.context,
                                                 operation: wire.line, table: ref.table)
                self.pending = Proposal(wire: wire, action: action, entry: entry, check: check, id: id, remote: request != nil)
                let operation: String
                if case .typeElement(_, let text) = action {
                    operation = tr("填入空白输入框", "Fill empty field") + "\n" + text
                } else {
                    operation = tr("按下此控件", "Press this control")
                }
                self.onCursor(check.center)
                self.progress.review = .init(id: id, control: check.label, operation: operation, detail: request?.summary,
                                             expires: Date().addingTimeInterval(self.deadline - self.now))
                self.progress.stage = .confirming
                if self.fullAuthority { self.answer(id: id, approved: true) }
            }
        }
    }

    public func answer(id: String, approved allow: Bool) {
        guard let proposal = pending, progress.stage == .confirming, proposal.id == id, live else { return }
        guard allow, now < deadline, let ticket = gate.ticket(lane.id) else {
            if proposal.remote { deny(id) }
            end(.stopped)
            return
        }
        progress.review = nil
        progress.stage = .checking
        client.axWork.async { [weak self, gate, inspectControl] in
            guard gate.accepts(ticket) else { return }
            let fresh = inspectControl(proposal.entry, proposal.action)
            DispatchQueue.main.async { [weak self] in
                guard let self, gate.accepts(ticket), self.pending?.id == id else { return }
                guard self.now < self.deadline, let fresh, proposal.check.sameFocus(as: fresh),
                      self.client.confirmGuard.approve(confirmID: id, current: fresh.context)
                else {
                    if proposal.remote { self.deny(id) }
                    self.stale()
                    return
                }
                self.pending = nil
                self.deadline = self.now + 8
                if proposal.remote {
                    self.approved = proposal
                    self.client.send(EventType.confirmReply, ConfirmReply(confirmID: id, approved: true))
                } else {
                    self.execute(proposal.wire, action: proposal.action, entry: proposal.entry, check: proposal.check)
                }
            }
        }
    }

    private func execute(_ wire: WireCommand, action: Command, entry: ElementEntry<AXNode>, check: LaneWindow.Check?) {
        guard let ticket = gate.ticket(lane.id), now < deadline else { stale(); return }
        if action.isMutating {
            guard check != nil, !attempted.contains(where: { CFEqual($0.0.element, entry.ref.element) && $0.1.verb == action.verb })
            else { stale(); return }
            attempted.append((entry.ref, action))
        }
        let binding = client.confirmGuard
        client.confirmGuard.clear()  // exactly one use, including failed checks
        progress.stage = .applying
        let executor = client.executor, expires = deadline
        client.axWork.async { [weak self, gate, window] in
            let result = executor.executeLane(wire, action: action, entry: entry, window: window, approved: check,
                                              binding: binding, permitted: { gate.accepts(ticket) && executor.clock.now() < expires })
            DispatchQueue.main.async { [weak self] in
                guard gate.accepts(ticket) else { return }
                self?.finish(wire, outcome: result)
            }
        }
    }

    private func finish(_ wire: WireCommand, outcome: ExecOutcome) {
        guard live, current == wire.cmd_id else { return }
        guard now < deadline, outcome.ok else {
            if outcome.error == "unverified" {
                fail(tr("操作可能已提交，未重试。请检查窗口。", "The action may have run. Check the window. No retry was made."))
            } else { stale() }
            return
        }
        if let point = outcome.cursor { onCursor(point) }
        if wire.element != nil { progress.actions += 1 }
        current = nil
        progress.stage = .running
        deadline = now + 60
        client.send(EventType.commandResults, CommandResults(results: [client.commandResult(wire, outcome)]))
        refresh()
    }

    private func deny(_ id: String) {
        client.confirmGuard.cancel(confirmID: id)
        client.send(EventType.confirmReply, ConfirmReply(confirmID: id, approved: false))
    }

    private func invalid() {
        fail(tr("连接或指令与本窗口不符，已停止。", "Unexpected session or operation. This task stopped."))
    }
    private func stale() {
        fail(tr("窗口、焦点或控件已改变，或不支持安全后台操作。请检查应用。",
                "The target changed or could not be operated safely in the background. Check the app."))
    }
    private func fail(_ message: String) { end(.failed, reason: message) }
    public func stop() { end(.stopped) }

    private func end(_ stage: LaneProgress.Stage, reason: String? = nil) {
        guard !progress.ended else { return }
        gate.stop(lane.id)
        timer?.invalidate()
        timer = nil
        if stage != .done { onCursor(nil) }
        if client.sessionID != nil, stage != .done {
            client.send(EventType.inputNack, InputNack(scope: .escape, cmdIDs: current.map { [$0] } ?? [], released: []))
        }
        deferred = nil
        pending = nil
        approved = nil
        attempted.removeAll()
        client.lastTable = nil
        client.tables.removeAll()
        client.connection.onMedia = nil
        // The ordinary input queue is unused. close() never joins axWork.
        client.close()
        progress.review = nil
        progress.reason = reason
        progress.stage = stage
    }
}
