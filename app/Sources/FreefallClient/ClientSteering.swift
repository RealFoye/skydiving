import Foundation
import FreefallCore

public struct SteeringReview: Equatable, Sendable {
    public let phase: TaskSteering.Phase
    public let app: String
    public let window: String
    public let seconds: Int
    public let observations: Int
}

/// Owned by exactly one ClientSession. Never transfer this state on
/// reconnect, persist a ticket, or enqueue it with regular user requests.
final class SteeringState {
    var supported = false
    var flow = TaskSteering()
    var epoch = UUID()
    var pin: SteeringWindow?
    var binding = false
    var checking = false
    var checked = false
    var verifyingFrame = false
    var lastWindows: Int?
    var started = Date()
    var timer: Timer?
    var restrictedTask: String?
    var wrote = false
    var table: String?
    var reading: SteeringReading?
    var size: [Int]?
    var proposal: String?
    var firstTableFrame: UInt32 = 0
    var approvalDeadline = 0.0

    // Deterministic loopback fixtures, without ScreenCaptureKit or AX.
    var simulatedWindow: (() -> SteeringWindow?)?
    var simulatedClock: (() -> Double)?

    deinit { timer?.invalidate() }
}

extension ClientSession {
    public var steeringInProgress: Bool { steering.timer != nil || steering.restrictedTask != nil }
    public var steeringTaskID: String? {
        steering.flow.phase == .running && steering.restrictedTask == nil ? steering.flow.task : nil
    }

    var offersSteering: Bool {
        TaskSteering.eligible(mode: config.mode, capture: config.captureMode, target: config.targetApp,
                              enabled: config.captureEnabled, blank: config.blankFrames) &&
            (config.capture.targetApp == nil || config.capture.targetApp == config.targetApp)
    }

    var steeringConnected: Bool {
        steering.supported && offersSteering && live == nil && sessionID == steering.flow.session &&
            (connection.isOpen || (steering.simulatedWindow != nil && onSendMedia != nil))
    }

    var steeringNow: Double { steering.simulatedClock?() ?? clock.now() }
    var steeringAlive: Bool {
        let elapsed = Date().timeIntervalSince(steering.started)
        return steeringConnected && elapsed >= 0 && elapsed < 75 && steering.flow.remaining(now: steeringNow) > 0
    }

    public var steeringReview: SteeringReview? {
        guard steeringAlive, let identity = steering.pin?.identity else { return nil }
        let phase = steering.flow.phase == .review && !steering.checked ? .awaitingStop : steering.flow.phase
        return SteeringReview(phase: phase, app: identity.app, window: identity.title,
                              seconds: steering.flow.remaining(now: steeringNow), observations: steering.flow.completed)
    }

    func resetSteering() {
        let notified = steering.timer != nil
        steering.timer?.invalidate()
        steering.timer = nil
        steering.flow.clear()
        steering.epoch = UUID()
        steering.pin = nil
        steering.binding = false
        steering.checking = false
        steering.checked = false
        steering.verifyingFrame = false
        steering.restrictedTask = nil
        steering.wrote = false
        steering.table = nil
        steering.reading = nil
        steering.size = nil
        steering.proposal = nil
        steering.firstTableFrame = 0
        steering.approvalDeadline = 0
        if notified { events.steeringChanged(nil) }
    }

    /// If an append may already have reached the server, an ordinary
    /// escape also cancels that turn. There is no retry on this path.
    public func cancelSteering() {
        guard steering.timer != nil else { return }
        let sent = steering.flow.phase == .awaitingStart
        resetSteering()
        if sent { userStop() }
        scheduleIdleCaptureStop()
    }

    func steeringLostTarget() {
        if steering.restrictedTask != nil {
            userStop()
        } else if steering.timer != nil {
            cancelSteering()
        } else {
            resetSteering()
        }
    }

    func setSteeringOrigin(trusted: Bool) {
        resetSteering()
        guard let sessionID, steering.supported else { return }
        steering.flow.sent(session: sessionID, trusted: trusted && live == nil)
        bindSteeringWindow()
    }

    /// Bind during the original direct request, never by discovering a
    /// replacement window after the user has already interrupted.
    func bindSteeringWindow() {
        guard steeringConnected, !stopped, [.awaitingTask, .running].contains(steering.flow.phase),
              steering.pin == nil, !steering.binding, steering.lastWindows == 1,
              let target = config.targetApp else { return }
        if let mock = steering.simulatedWindow {
            steering.pin = mock()
            if steering.pin == nil { resetSteering() }
            return
        }
        guard let bound = capturer?.bound else { return }
        let epoch = steering.epoch
        steering.binding = true
        axWork.async { [weak self] in
            guard let self else { return }
            let pin = SteeringWindow.pin(target: target, process: bound)
            DispatchQueue.main.async {
                guard self.steering.epoch == epoch else { return }
                self.steering.binding = false
                guard let pin, self.capturer?.bound == bound, self.steeringConnected,
                      self.steering.lastWindows == 1, !self.stopped else { self.resetSteering(); return }
                self.steering.pin = pin
            }
        }
    }

    func steeringTargetBound(_ window: SteeringWindow) -> Bool {
        guard steeringConnected, window.identity == steering.pin?.identity else { return false }
        if let mock = steering.simulatedWindow { return mock()?.identity == window.identity }
        return capturer?.bound == window.identity.process
    }

    func steeringNack(task: String?, clean: Bool) -> InputNack? {
        guard clean, steering.restrictedTask == nil, let pin = steering.pin, steeringTargetBound(pin),
              steering.lastWindows == 1, highestFrameSeq > 0,
              let nack = steering.flow.interrupt(task: task, clean: true, now: steeringNow) else {
            resetSteering()
            return nil
        }
        steering.started = Date()
        steering.timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.steeringTick()
        }
        return nack
    }

    /// AX can block. Never delay the local kill switch or the ordered
    /// escape behind a focus lookup. Ignore old completions by epoch.
    private func checkSteering(_ pin: SteeringWindow, mapping: Mapping? = nil,
                               done: @escaping (ClientSession, Bool, SteeringReading?) -> Void) {
        if steering.simulatedWindow != nil { done(self, pin.matches(), mapping.flatMap(pin.read)); return }
        let epoch = steering.epoch
        axWork.async { [weak self] in
            guard let self else { return }
            let reading = mapping.flatMap(pin.read)
            let valid = pin.matches()
            DispatchQueue.main.async {
                guard self.steering.epoch == epoch else { return }
                done(self, valid, reading)
            }
        }
    }

    func steeringTick() {
        guard steering.flow.pending else { return }
        guard steeringAlive, let pin = steering.pin else { cancelSteering(); return }
        events.steeringChanged(steeringReview)
        guard !steering.checking, !steering.verifyingFrame else { return }
        steering.checking = true
        checkSteering(pin) { client, valid, _ in
            client.steering.checking = false
            guard client.steering.flow.pending else { return }
            guard valid, client.steeringAlive else { client.cancelSteering(); return }
            client.steering.checked = true
            client.events.steeringChanged(client.steeringReview)
        }
    }

    /// Called only by the explicit correction button. This frame barrier
    /// has no timeout fallback and never uses the ordinary deferred queue.
    @discardableResult
    public func submitSteering(_ text: String) -> Bool {
        guard !GuideRequest.matches(text), stopped, steering.checked, steeringAlive, steering.flow.phase == .review,
              steering.flow.approve(text: text, after: highestFrameSeq, now: steeringNow) else { return false }
        events.steeringChanged(steeringReview)
        stopCapture()
        ensureCaptureRunning(forSteering: true)
        return true
    }

    /// Freeze an exact private frame and its numbered AX table together.
    /// The first table always gets a new ID, even for identical controls.
    func steeringFrame(_ frame: CapturedFrame) {
        let first = steering.flow.phase == .awaitingFrame
        guard first || steering.restrictedTask != nil, !steering.verifyingFrame, !first || frame.complete else { return }
        guard !first || steeringAlive, let pin = steering.pin, steeringTargetBound(pin),
              frame.windows == 1, frame.seq > highestFrameSeq, !frame.jpeg.isEmpty,
              frame.width > 0, frame.height > 0 else { steeringLostTarget(); return }
        steering.verifyingFrame = true
        checkSteering(pin, mapping: frame.mapping) { client, valid, reading in
            client.steering.verifyingFrame = false
            guard client.stopped == first, !first || client.steering.flow.phase == .awaitingFrame else { return }
            guard valid, let reading, !reading.elements.isEmpty, client.steeringTargetBound(pin),
                  !first || client.steeringAlive else { client.steeringLostTarget(); return }
            let epoch = client.steering.epoch
            let append = first ? client.steering.flow.append(frame: frame.seq, captured: frame.ts, now: client.steeringNow) : nil
            guard !first || append != nil else { client.cancelSteering(); return }
            let size = [frame.width, frame.height]
            let same = !first && client.steering.reading?.elements == reading.elements &&
                client.steering.reading?.focused == reading.focused && client.steering.size == size
            if !same {
                client.steering.table = client.tables.add(reading.entries)
                client.steering.firstTableFrame = frame.seq
            }
            guard let table = client.steering.table else { client.steeringLostTarget(); return }
            client.steering.size = size
            client.steering.reading = reading
            client.publishFrame(frame)
            guard client.steering.epoch == epoch, client.steeringTargetBound(pin) else { return }
            client.send(EventType.axElements, AXElements(table: table, frameSeq: frame.seq, frame: size,
                elements: same ? nil : reading.elements, truncated: !same && reading.truncated ? true : nil,
                unchanged: same ? true : nil))
            guard let append else { return }
            guard client.steering.epoch == epoch, client.steeringAlive,
                  client.steering.flow.phase == .awaitingStart, client.steeringTargetBound(pin) else {
                client.cancelSteering()
                return
            }
            client.send(EventType.inputTextAppend, append)
            client.events.steeringChanged(client.steeringReview)
        }
    }

    /// Bind the literal operation and fresh table before presenting a
    /// confirmation. An old approval or unbound request cannot authorise it.
    func proposeSteeredWrite(_ request: ConfirmRequest) -> Bool {
        guard steering.restrictedTask != nil, steering.proposal == nil, !steering.wrote,
              let pin = steering.pin, steeringTargetBound(pin),
              let id = request.cmd_id, !id.isEmpty, !request.confirm_id.isEmpty,
              let table = request.element_table, table == steering.table,
              let operation = request.operation,
              case .typeElement(let n, let text)? = CommandParser.parse(operation)?.command,
              n == steering.reading?.focused, TaskSteering.edit(text) != nil else { return false }
        steering.proposal = id
        steering.approvalDeadline = steeringNow + 30
        return true
    }

    /// The new active record is itself bound to this nonce. Until then the
    /// regular command receiver stays stopped, including during transcription.
    func steeringTask(_ task: TaskUpdated, session: String?) {
        if let restricted = steering.restrictedTask {
            if task.state == "active", task.task_id != restricted { userStop() }
            if task.task_id == restricted, task.state != "active" { finishSteeredInput() }
            return
        }
        let before = steering.flow.phase
        let pending = steering.flow.pending
        if pending && !steeringAlive { cancelSteering(); return }
        steering.flow.update(task, session: session, now: steeringNow)
        if before == .awaitingStart, steering.flow.phase == .running {
            guard let pin = steering.pin, steeringTargetBound(pin), stopped else { userStop(); return }
            steering.restrictedTask = task.task_id
            steering.timer?.invalidate()
            steering.timer = nil
            resumeSteeredInput()
            events.steeringChanged(nil)
            events.steeringStarted()
        } else if pending && !steering.flow.pending {
            resetSteering()
            if before == .awaitingStart { userStop() }
        } else if steering.flow.pending {
            steeringTick()
        } else if steering.flow.phase == .idle {
            resetSteering()
        } else {
            bindSteeringWindow()
        }
    }

    /// Revisions cannot enter the ordinary executor's click, open, clipboard
    /// or keyboard paths. A fresh approval is still handled by the normal
    /// confirmation guard. At most one direct AX write can be attempted.
    func restrictedCommand(_ wire: WireCommand, action: Command, approved: Bool) -> Bool {
        guard steering.restrictedTask != nil else { return true }
        guard let pin = steering.pin, steeringTargetBound(pin),
              wire.mode == InputMode.background.rawValue, wire.image == nil,
              let seq = wire.frame_seq, seq >= steering.firstTableFrame, seq <= highestFrameSeq,
              frames[seq] != nil else { return false }
        switch action {
        case .typeElement(let n, _):
            return approved && steering.proposal == wire.cmd_id && steeringNow < steering.approvalDeadline &&
                !steering.wrote && wire.ax_only == true &&
                wire.target == nil && wire.element?.table == steering.table && wire.element?.n == n &&
                steering.reading?.focused == n
        case .wait, .inspect, .pointAt, .pointElement, .say, .note, .done: return true
        default: return false
        }
    }
}
