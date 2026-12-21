import AppKit
import Foundation
import FreefallCore

public struct SessionConfig {
    public var brainURL = URL(string: Freefall.defaultBrainURL)!
    /// Background (acting, pointer untouched) by default; Dry-run on request.
    public var mode: InputMode = .background
    public var driveConsent = false
    public var targetApp: String?
    /// `screen` (default): stream the whole display. `app`: Private mode.
    public var captureMode: CaptureMode = .defaultMode
    /// Ask for optional low-risk cautions. High-risk confirmations remain mandatory.
    public var confirmations = true
    /// Full authority: the user's explicit choice to never be asked during a
    /// task. The brain runs what it would ask about; denials still deny.
    public var fullAuthority = false
    public var writingDrafts = false
    public var reviewDictation = false
    /// How long the confirmation pill waits before answering no. The brain's
    /// countdown is a backstop (it keeps the request open longer); Settings
    /// picks this shorter one. 10 matches the old hard cap.
    public var confirmCountdown: Double = 10
    public var capture = CaptureOptions()
    /// Private mode with a target app: frames, element tables, AX answers and
    /// the reported frontmost app stay limited to that app.
    public var isPrivate: Bool { captureMode.guardsFrames(targetApp: targetApp) }
    public var captureEnabled = true
    /// Pause screen capture while idle (no active task, Live session, or insert)
    /// and start it automatically when work begins.
    public var captureOnDemand = false
    /// Warm grace window (seconds) before stopping idle on-demand capture.
    public var idleCaptureGrace: Double = 2.0
    /// Without an overlay (freefall-client), confirmations are answered by this policy.
    public var autoConfirm: Bool? = nil
    public var staleMs: Double = 1500
    /// The companion flies to each pointer or element action. It flies
    /// alongside the action: the action never waits for it to land.
    public var flyToTargets = true
    /// Stop a running command when the user touches the mouse or keyboard.
    /// nil = by mode: on for drive and dry-run, off for background (the user
    /// keeps working while Freefall acts inside another app; Esc twice still
    /// stops everything).
    public var interruptOnUserInput: Bool? = nil
    /// Guide never acts, so the user's own clicks (following the pointer)
    /// never stop it.
    public var interruptsOnInput: Bool { interruptOnUserInput ?? (mode != .background && mode != .guide) }
    /// How much pointer motion counts as a takeover (Settings > Safety).
    /// Applies in Drive and Dry-run; Background keeps Standard.
    public var pointerTolerance: PointerTolerance = .standard
    public var takeoverTolerance: PointerTolerance { pointerTolerance.effective(for: mode) }
    /// Live mode: play the agent's voice (brain -> client PCM). Off for freefall-client.
    public var speakLive = false
    /// Spoken `say` lines (Settings > Voice). nil = silent (freefall-client default).
    public var speech: SpeechSettings?
    /// The OpenAI key for the optional cloud voice, read only when it is picked.
    public var speechKey: () -> String? = { nil }
    /// Install the listen-only takeover tap. Drive always installs it; only
    /// the app's `--self-test` (a dry run) turns it off, so the test never
    /// asks for Input Monitoring.
    public var inputTap = true
    /// With capture off: send a plain gray frame twice a second instead of
    /// the screen. Only the app's `--self-test` uses it, with the scripted
    /// Demo model (which never looks at the frame), so the test proves the
    /// brain and the session without recording anything.
    public var blankFrames = false
    /// The model sees its own drawings in the frames (Settings > Drawings,
    /// on by default). Full-screen capture only: Private mode frames never
    /// hold the drawing layer.
    public var drawingsVisible = true
    public init() {}
}

/// Where Guide showed something, in global points (for logs and tests).
public struct GuideMark: Equatable, Sendable {
    public var kind: String  // point | clear | a draw shape (box, circle, arrow, step, answer...)
    public var point: CGPoint?
    public var rect: CGRect?
    public var label: String?
    public init(kind: String, point: CGPoint? = nil, rect: CGRect? = nil, label: String? = nil) {
        self.kind = kind
        self.point = point
        self.rect = rect
        self.label = label
    }
}

/// What the UI (or freefall-client) hears about. All callbacks run on the main queue.
public struct SessionEvents {
    public var log: (String) -> Void = { _ in }
    public var connected: (SessionCreated) -> Void = { _ in }
    public var disconnected: (String) -> Void = { _ in }
    /// The wire label "Listening" is also the server's idle state.
    public var microphoneOpen: (() -> Bool)?
    public var cancelDictation: (_ notifyServer: Bool) -> Void = { _ in }
    public var label: (LabelUpdated) -> Void = { _ in }
    public var task: (TaskUpdated) -> Void = { _ in }
    /// Only clients with a dedicated reply UI negotiate this capability.
    public var question: ((TaskQuestion?) -> Void)?
    public var steeringChanged: (SteeringReview?) -> Void = { _ in }
    public var steeringStarted: () -> Void = {}
    public var clock: (ClockReport) -> Void = { _ in }
    public var say: (String) -> Void = { _ in }
    public var error: (ErrorEvent) -> Void = { _ in }
    public var commandDone: (WireCommand, ExecOutcome) -> Void = { _, _ in }
    public var safety: (SafetyEvent, Bool) -> Void = { _, _ in }  // (event, finished)
    public var frame: (CapturedFrame) -> Void = { _ in }
    public var liveState: (LiveState) -> Void = { _ in }
    public var liveTranscript: (LiveTranscript) -> Void = { _ in }
    public var writing: (WritingResult) -> Void = { _ in }
    public var dictation: (LiveTranscript) -> Void = { _ in }
    public var liveActivity: (LiveActivity) -> Void = { _ in }
    public var axQuery: (AXQuery, Int, Double) -> Void = { _, _, _ in }  // (query, elements, ms)
    /// A point or ink line was shown on the overlay.
    public var guide: (GuideMark) -> Void = { _ in }
    public init() {}
}

/// The client half of PROTOCOL.md: streams frames up, runs commands down,
/// acknowledges every line, NACKs on user input, releases held input on stop.
public final class ClientSession {
    public let config: SessionConfig
    /// Pill timeout, copied from `config` so Settings can change it on the
    /// session that is already open.
    public var confirmCountdown: Double
    /// Live voice playback, copied from `config` so turning spoken replies off
    /// in Settings silences the session that is already open.
    public var speakLive: Bool { didSet { if oldValue, !speakLive { voice.flush() } } }
    public var events = SessionEvents()
    public let clock = SessionClock()
    public let executor: Executor
    public let connection: BrainConnection
    public let overlay: OverlayController?
    public private(set) var sessionID: String?
    public private(set) var supportsWriting = false
    public private(set) var reviewsDictation = false
    public private(set) var busy = false
    public private(set) var stopped = false
    /// Stop is reversible when the user starts a new task. A closed socket,
    /// including any callbacks already queued on the main thread, is final.
    private var closed = false
    private var planning = false
    private var takeoverPending = false
    var acceptsTakeover: Bool {
        config.interruptsOnInput && !takeoverPending && !stopped &&
            (planning || busy || !executor.held.isEmpty)
    }
    var capturer: ScreenCapturer?
    var tap: UserInputTap?
    var history: FrameHistory
    var frames: [UInt32: Mapping] = [:]
    var latest: Mapping?
    var latestFrameJPEG: Data?
    /// Runs dry-run commands. Internal so tests can read what it recorded.
    let simulation = Executor(mode: .dryRun)
    /// The wire mode, target and consent stay fixed for this connection.
    /// Guide has a recording-only poster even in a full-authority session.
    private lazy var guideExecutor = Executor(mode: .guide, targetApp: config.targetApp)
    private enum Guidance: Equatable {
        case off, queued, waiting, task(String), finished
    }
    private var guidance = Guidance.off
    public var providingGuidance: Bool { !stopped && guidance != .off && guidance != .finished }

    /// A terminal record ends the status indication, but cannot authorize
    /// commands arriving late. Only a new local request can lift the guard.
    private var canBeginNewRequest: Bool {
        guidance == .off || (!providingGuidance && !busy && inFlight == nil && queue.isEmpty)
    }

    /// On-demand capture may delay a new request. Do not allow input during
    /// that delay, or let an old callback lift a newer teaching restriction.
    private func resumeOrdinaryRequest() -> Bool {
        guard !closed, !providingGuidance else { return false }
        guidance = .off
        return true
    }

    private func finishGuidance() {
        guidance = .finished
        awaitingActivity = false
        planning = false
        if live == nil { events.label(LabelUpdated(label: "Idle")) }
    }

    /// Unlike the persistent Guide mode, a teaching request may not create,
    /// reactivate or complete other tasks.
    private static func guideAllows(_ line: String) -> Bool {
        guard let command = CommandParser.parse(line)?.command, command.isGuideSafe else { return false }
        switch command {
        case .taskAdd, .taskActivate, .taskDone: return false
        default: return true
        }
    }
    /// Changes on every stop. A command checks it on the executor queue right
    /// before it runs, and `halt` changes it before it waits on that queue,
    /// so a command still queued when the user stops never posts input.
    private var generation: UUID {
        get { generationLock.withLock { _generation } }
        set { generationLock.withLock { _generation = newValue } }
    }
    private var _generation = UUID()
    private let generationLock = NSLock()

    func backend(for command: WireCommand) -> Executor? {
        guard !stopped else { return nil }
        if command.mode == InputMode.dryRun.rawValue { return simulation }
        guard command.mode == config.mode.rawValue,
              config.mode != .drive || config.driveConsent else { return nil }
        return guidance == .off ? executor : guideExecutor
    }

    var queue: [WireCommand] = []
    private var progressTask: String?
    private var taskBegan: Double?
    public var taskElapsedMs: Int? {
        taskBegan.map { max(0, Int((clock.now() - $0) * 1000)) }
    }
    private var canvasPin: CanvasPin?
    private var questionOwner: String?
    public private(set) var pendingQuestion: TaskQuestion?
    private var questionDeadline: Double?
    private var answeredQuestions: Set<String> = []
    let steering = SteeringState()
    private var captureEpoch = UUID()
    private var actionNumber = 0
    var inFlight: WireCommand?
    let work = DispatchQueue(label: "freefall.exec")
    let axWork = DispatchQueue(label: "freefall.ax")
    public private(set) var live: LiveState?
    lazy var voice = VoicePlayer()
    var lastState: ClientState?
    var lastFocus: (role: String, title: String, context: String)?
    var lastFocusAfter: String?  // the last command run when `lastFocus` was read
    var lastRanCmd: String?  // cmd_id of the last command this client finished
    var readingFocus = false
    var stateTimer: Timer?
    var idleCaptureTimer: Timer?
    var resumeFrameTimer: Timer?
    var awaitingActivity = false
    /// Strictly increasing frame sequence number across the entire session,
    /// including when on-demand capture stops while idle and restarts later.
    var highestFrameSeq: UInt32 = 0
    /// When on-demand capture restarts after an earlier frame, defer the
    /// triggering task event until the first fresh frame arrives (or a short timeout).
    var awaitingFreshFrameAfterResume = false
    private var deferredAfterResume: [() -> Void] = []
    /// Test hooks for deterministic on-demand capture, wire verification, and confirmation-binding tests.
    var captureStarter: (() -> Void)?
    var captureStopper: (() -> Void)?
    var confirmContextProvider: (() -> ConfirmContext)?
    var onSendEvent: ((String, JSONValue) -> Void)?
    var onSendMedia: ((MediaFrame) -> Void)?
    var confirmGuard = ConfirmBindingGuard()
    /// One yes to a pen stroke covers the rest of that drawing: the same
    /// task, the same app in front. A picture is dozens of strokes.
    private var drawingApproval: (task: String, app: String?)?
    private var strokeConfirms: Set<String> = []
    private var dictationWarm = false
    public var isDictationCaptureWarm: Bool { dictationWarm }
    public var captureActive: Bool { !closed && capturing }
    var captureNeeded: Bool {
        guard !closed, pendingQuestion == nil else { return false }
        return dictationWarm || awaitingActivity || planning || busy || live != nil || progressTask != nil || insertPending || !queue.isEmpty ||
        inFlight != nil || steering.flow.phase == .awaitingFrame || steering.flow.phase == .awaitingStart
    }

    /// Speaks `say` lines; nil = silent. Replaceable (tests use a fake).
    public var speaker: SpeechEngine?

    /// For a drawing at a point: the window under it (the drawing follows it)
    /// and the password fields of the app to check (frames only). Tests
    /// replace it so they never read the real screen.
    public var drawLookup: (_ at: CGPoint, _ pid: pid_t?, _ window: Bool) -> (window: (id: UInt32, origin: CGPoint, pid: pid_t)?, fields: [CGRect]) = { p, pid, window in
        let win = window ? DrawOverlayController.window(at: p) : nil
        let owner = pid ?? win?.pid
        return (win, owner.map { SecureFields.rects(pid: $0) } ?? [])
    }

    public init(config: SessionConfig, overlay: OverlayController? = nil) {
        self.config = config
        confirmCountdown = config.confirmCountdown
        speakLive = config.speakLive
        self.overlay = overlay
        executor = Executor(mode: config.mode, targetApp: config.targetApp, clock: clock)
        executor.restrictClicksToTarget = config.captureMode.restrictsClicks(targetApp: config.targetApp)
        simulation.targetApp = config.targetApp  // element commands check the target even in dry-run
        connection = BrainConnection(url: config.brainURL)
        history = FrameHistory(staleMs: config.staleMs)
        if let s = config.speech { setSpeech(s, key: config.speechKey) }
    }

    /// Swap the voice (Settings > Voice changed): stops the old one first.
    public func setSpeech(_ settings: SpeechSettings?, key: () -> String?) {
        speaker?.stop()
        speaker = settings.flatMap { Speech.make($0, openAIKey: key) }
        if let cloud = speaker as? OpenAISpeech {
            cloud.onError = { [weak self] m in DispatchQueue.main.async { self?.events.log(m) } }
        }
    }

    /// Silence now (talk shortcut, Esc). Queued lines are dropped too.
    public func stopSpeaking() { speaker?.stop() }

    /// One Esc: stop talking and wipe the drawings (the brain hears it).
    /// Esc twice still stops everything.
    func escapePressed() {
        stopSpeaking()
        overlay?.model.clearInk()
        overlay?.drawing.store.clear(byUser: true)
    }

    /// What this client tells the brain it can do.
    var capabilities: [String] {
        var c = Freefall.capabilities
        c.append("drag.path")  // one `drag` line draws a whole pen stroke
        if config.mode == .drive && config.driveConsent && config.captureEnabled && !config.blankFrames
            && config.captureMode == .screen && !config.isPrivate {
            c.append("canvas.identity")
        }
        if offersSteering { c.append("task.steer") }
        if events.question != nil && (config.mode == .drive || config.mode == .background) { c.append("task.questions") }
        if config.writingDrafts { c.append("writing.draft") }
        if config.reviewDictation { c.append("dictation.review") }
        if overlay != nil {
            c.append("draw")
            if config.drawingsVisible && config.captureMode == .screen && !config.isPrivate { c.append("draw.visible") }
        }
        if config.mode != .guide { c.append("window.tile") }
        return c
    }

    // MARK: - Lifecycle

    public func start() {
        guard !closed else { return }
        KeyboardLayout.shared.warmUp()
        connection.onOpen = { [weak self] in self?.opened() }
        connection.onEvent = { [weak self] in self?.handle($0) }
        connection.onMedia = { [weak self] m in
            guard let self, m.kind == .voice, self.speakLive, !self.stopped else { return }
            self.voice.play(m.payload)
        }
        connection.onClose = { [weak self] why in
            // Keep the client alive through teardown even if the app removes
            // its last reference inside the disconnection callback.
            guard let self, !self.closed else { return }
            self.events.disconnected(why)
            self.close()
        }
        // Connect only after the takeover tap is installed in drive mode.
        if config.inputTap || config.mode == .drive {
            let t = UserInputTap(clock: clock)
            t.tolerance = config.takeoverTolerance
            t.agentBusy = { [weak self] in self?.acceptsTakeover ?? false }
            t.onDecision = { [weak self] d, _ in
                DispatchQueue.main.async { self?.userInput(d) }
            }
            t.onEscape = { [weak self] in
                DispatchQueue.main.async {
                    guard let self, !self.closed else { return }
                    self.escapePressed()
                    self.events.cancelDictation(true)
                }
            }
            if !t.start() {
                if config.mode == .drive {
                    events.disconnected("Drive requires Input Monitoring")
                    return
                }
                events.log("input tap unavailable; user takeover detection is off")
            }
            tap = t
        } else {
            events.log("input tap off for this session")
        }
        connection.connectOnce()
        overlay?.model.onStop = { [weak self] in
            self?.userStop()
        }
        overlay?.model.onConfirm = { [weak self] id, ok in
            self?.replyConfirm(id: id, approved: ok)
        }
        overlay?.drawing.store.onEvent = { [weak self] e in
            guard let self, !self.stopped else { return }
            self.send(EventType.drawEvent, e)
        }
        installCrashRelease()
    }

    public func close() {
        guard !closed else { return }
        closed = true
        stopped = true
        guidance = .off
        canvasPin = nil
        steering.supported = false
        resetSteering()
        captureEpoch = UUID()
        connection.onEvent = nil
        connection.onMedia = nil
        connection.onOpen = nil
        connection.onClose = nil
        overlay?.model.confirm = nil
        halt(nack: nil)
        progressTask = nil
        taskBegan = nil
        questionOwner = nil
        answeredQuestions.removeAll()
        drawingApproval = nil
        strokeConfirms.removeAll()
        dictationWarm = false
        correctionClip = nil
        pendingElements = nil
        lastTable = nil
        tables.removeAll()
        frames.removeAll()
        latest = nil
        stopSpeaking()
        if live != nil { voice.stop() }
        live = nil
        appObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        appObservers.removeAll()
        capturing = true  // no more retries
        idleCaptureTimer?.invalidate()
        idleCaptureTimer = nil
        resumeFrameTimer?.invalidate()
        resumeFrameTimer = nil
        awaitingFreshFrameAfterResume = false
        deferredAfterResume.removeAll()
        awaitingActivity = false
        highestFrameSeq = 0
        latestFrameJPEG = nil
        confirmGuard.clear()
        capturer?.stop()
        tap?.stop()
        stateTimer?.invalidate()
        blankTimer?.invalidate()
        connection.close()
    }

    /// Called only after validating the echo of a lane's identity. Lanes
    /// bypass normal capture, state polling, speech and foreground dispatch.
    func acceptLane(_ created: SessionCreated) {
        sessionID = created.session
    }

    func opened() {
        guard !closed else { return }
        let displays = Displays.all().map(Displays.info)
        var create = SessionCreate(displays: displays, mode: config.mode, inputBackend: executor.inputBackend, targetApp: config.targetApp,
                                   capture: config.captureMode, confirmations: config.confirmations, capabilities: capabilities)
        if offersSteering { create.platform = "macos" }
        var data = (try? JSONValue.from(create)) ?? [:]
        if case .object(var o) = data {
            o["drive_consent"] = .bool(config.driveConsent)
            if config.fullAuthority { o["full_authority"] = .bool(true) }
            data = .object(o)
        }
        connection.send(Envelope(type: EventType.sessionCreate, ts: clock.now(), data: data))
        events.log("connected to brain, mode \(config.mode.rawValue)")
        if config.captureEnabled {
            if !config.captureOnDemand || captureNeeded {
                ensureCaptureRunning()
            }
        } else if config.blankFrames {
            startBlankFrames()
        }
        stateTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.publishState() }
    }

    public func warmCaptureForDictation() {
        guard !closed, config.captureEnabled, config.captureOnDemand, pendingQuestion == nil, !stopped else { return }
        dictationWarm = true
        ensureCaptureRunning()
    }

    public func endDictationCaptureWarm() {
        guard dictationWarm else { return }
        dictationWarm = false
        if !captureNeeded {
            scheduleIdleCaptureStop()
        }
    }

    func ensureCaptureRunning(forSteering: Bool = false) {
        guard pendingQuestion == nil, config.captureEnabled, !stopped || (forSteering && steering.flow.phase == .awaitingFrame) else { return }
        idleCaptureTimer?.invalidate()
        idleCaptureTimer = nil
        guard !capturing else { return }
        if !forSteering && config.captureOnDemand && highestFrameSeq > 0 {
            awaitingFreshFrameAfterResume = true
            resumeFrameTimer?.invalidate()
            resumeFrameTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: false) { [weak self] _ in
                self?.flushDeferredAfterResume()
            }
        }
        if let starter = captureStarter {
            capturing = true
            starter()
        } else {
            startCapture()
        }
    }

    func runAfterFreshFrame(_ action: @escaping () -> Void) {
        if awaitingFreshFrameAfterResume {
            deferredAfterResume.append(action)
        } else {
            action()
        }
    }

    func flushDeferredAfterResume() {
        resumeFrameTimer?.invalidate()
        resumeFrameTimer = nil
        awaitingFreshFrameAfterResume = false
        guard !deferredAfterResume.isEmpty else { return }
        let queued = deferredAfterResume
        deferredAfterResume.removeAll()
        guard !stopped else { return }
        for work in queued { work() }
    }

    func stopCapture() {
        idleCaptureTimer?.invalidate()
        idleCaptureTimer = nil
        guard capturing else { return }
        captureEpoch = UUID()
        steering.lastWindows = nil
        capturing = false
        latestFrameJPEG = nil
        if let stopper = captureStopper {
            stopper()
        } else {
            capturer?.stop()
            capturer = nil
        }
        events.log("capture paused while idle")
    }

    func scheduleIdleCaptureStop() {
        guard config.captureEnabled, config.captureOnDemand, !captureNeeded else { return }
        idleCaptureTimer?.invalidate()
        idleCaptureTimer = nil
        let grace = max(0, config.idleCaptureGrace)
        if grace == 0 {
            stopCapture()
            return
        }
        idleCaptureTimer = Timer.scheduledTimer(withTimeInterval: grace, repeats: false) { [weak self] _ in
            guard let self, !self.captureNeeded else { return }
            self.stopCapture()
        }
    }

    func startCapture() {
        let epoch = UUID()
        captureEpoch = epoch
        let c = ScreenCapturer(options: configCapture(), clock: clock, initialSeq: highestFrameSeq) { [weak self] f in
            DispatchQueue.main.async {
                guard let self, self.captureEpoch == epoch else { return }
                self.sendFrame(f)
            }
        }
        c.onLog = { [weak self] m in DispatchQueue.main.async { self?.events.log(m) } }
        c.onError = { [weak self] e in
            DispatchQueue.main.async {
                guard let self, self.captureEpoch == epoch else { return }
                self.events.log(e)
                self.steeringLostTarget()
                if e.contains("target app exited") { self.capturing = false }
            }
        }
        capturer = c
        capturing = true
        Task {
            do { try await c.start() } catch {
                await MainActor.run {
                    self.captureStartFailed(c, error: error, permitted: ScreenCapturer.hasPermission)
                }
            }
        }
        watchTargetApp()
    }

    private var lastCaptureFailure: String?

    /// The socket can be healthy even when capture never produced a frame.
    /// Keep system error text and private app names out of the overlay.
    func captureStartFailed(_ source: ScreenCapturer, error: Error, permitted: Bool) {
        guard capturer === source, !source.stopped else { return }
        steeringLostTarget()
        capturing = false
        flushDeferredAfterResume()
        let cause = error as NSError
        let message: String
        if !permitted {
            message = "Check Screen Recording permission"
        } else if cause.domain == "Skydiving", cause.code == 2 {
            message = source.options.targetApp == nil ? "Choose an app to share" : "Show the shared app's window"
        } else {
            message = "Screen capture failed. Try reconnecting."
        }
        events.log("capture failed: \(cause.domain) (\(cause.code))")
        // Launching any app can trigger a retry in Private mode.
        guard lastCaptureFailure != message else { return }
        lastCaptureFailure = message
        overlay?.model.showError(message)
        events.error(ErrorEvent(code: "capture_start", message: message))
    }

    /// False when target-app capture refused (app not on screen yet) or the
    /// bound process exited.
    var capturing = false
    var appObservers: [NSObjectProtocol] = []

    /// Private mode: when the target app launches (or relaunches) after the
    /// session started, or the user switches Space, try capture again. Each
    /// start() binds to the new process instance (pid + start time) from scratch.
    func watchTargetApp() {
        guard config.isPrivate, appObservers.isEmpty else { return }
        let ws = NSWorkspace.shared.notificationCenter
        let retry: (Notification) -> Void = { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                guard let self, self.connection.isOpen, !self.capturing, !self.stopped, self.pendingQuestion == nil else { return }
                self.capturer?.stop()
                self.events.log("capture: retrying target app")
                self.startCapture()
            }
        }
        appObservers = [
            ws.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main, using: retry),
            ws.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main, using: retry),
        ]
        guard offersSteering else { return }
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.willSleepNotification,
                     NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            appObservers.append(ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.steeringLostTarget()
            })
        }
        appObservers.append(ws.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                           object: nil, queue: .main) { [weak self] event in
            guard let self, let pin = self.steering.pin,
                  let app = event.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != pin.identity.process.pid,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
            self.steeringLostTarget()
        })
    }

    func configCapture() -> CaptureOptions {
        var o = config.capture
        if o.targetApp == nil { o.targetApp = config.targetApp }
        o.mode = config.captureMode
        // Screen mode: the display the user is working on (the pointer's).
        if o.mode == .screen, let d = Displays.containing(Displays.pointer) { o.displayID = d.id }
        return o
    }

    // MARK: - Outgoing

    func send<T: Encodable>(_ type: String, _ payload: T) {
        guard !closed, let data = try? JSONValue.from(payload) else { return }
        onSendEvent?(type, data)
        connection.send(Envelope(type: type, session: sessionID, ts: clock.now(), data: data))
    }

    private var correctionClip: String?

    /// Allow one reviewed transcription without re-enabling the old turn's
    /// desktop commands. The ordered escape precedes the new audio stream.
    public func interruptForCorrection(allowSteering: Bool = true) {
        guard !closed else { return }
        let eligible = allowSteering && !stopped && !busy && !insertPending && !takeoverPending && live == nil &&
            overlay?.model.confirm == nil && steering.restrictedTask == nil
        stopped = true
        halt(nack: .escape, forCorrection: eligible)
        steeringTick()
    }

    public func interruptForDictation(_ id: UUID, allowSteering: Bool = true) {
        guard !closed else { return }
        interruptForCorrection(allowSteering: allowSteering)
        correctionClip = id.uuidString
        tap?.resetKillSwitch()
    }

    public func resumeInput() {
        guard !closed, !steeringInProgress else { return }
        resetSteering()
        resumeSteeredInput()
    }

    func resumeSteeredInput() {
        correctionClip = nil
        stopped = false
        tap?.resetKillSwitch()
    }

    /// `replay: true` (History's replay) asks the brain to start it as a
    /// model task: the title may be model text, so it is never remembered.
    public func sendText(_ text: String, replay: Bool = false, pointer: ClientState.Point? = nil,
                         sourceRequest: String? = nil) {
        guard !closed, pendingQuestion == nil, !steeringInProgress, canBeginNewRequest else { return }
        let teaching = (config.mode == .background || config.mode == .drive) && GuideRequest.matches(text)
        if teaching {
            // Arm before waiting for a fresh frame or sending the envelope.
            guidance = .queued
            confirmGuard.clear()
            drawingApproval = nil
            strokeConfirms.removeAll()
        }
        let direct = !replay && progressTask == nil && !awaitingActivity && !busy && !insertPending && live == nil
        resumeInput()
        awaitingActivity = true
        ensureCaptureRunning()
        runAfterFreshFrame { [weak self] in
            guard let self else { return }
            if teaching {
                guard self.guidance == .queued else { return }
                self.guidance = .waiting
            } else if !self.resumeOrdinaryRequest() {
                return
            }
            self.setSteeringOrigin(trusted: direct && !teaching && sourceRequest == nil)
            self.send(EventType.inputTextAppend, InputTextAppend(text: text, replay: replay ? true : nil,
                                                                pointer: teaching ? nil : pointer, sourceRequest: sourceRequest))
        }
    }

    public func requestWriting(_ request: WritingRequest) -> Bool {
        guard !closed, pendingQuestion == nil, supportsWriting, !steeringInProgress, !providingGuidance else { return false }
        resumeInput()
        send(EventType.writingRequest, request)
        return true
    }

    public func sendAudio(_ chunk: Data, seq: UInt32) {
        guard !closed else { return }
        connection.send(media: MediaFrame(kind: .pcm16, ts: clock.now(), seq: seq, payload: chunk))
    }

    /// Push to talk released. Carries the pointer at that moment, so a spoken
    /// "click" (an instant command) lands where the user points. Typed text
    /// carries none: the pointer is then on the popover, not on the app.
    @discardableResult
    public func endAudio(dictationID: UUID? = nil) -> ClientState.Point {
        let p = Displays.pointer
        let pointer = ClientState.Point(x: Double(p.x).rounded(), y: Double(p.y).rounded())
        if dictationID == nil {
            awaitingActivity = true
            ensureCaptureRunning()
            runAfterFreshFrame { [weak self] in
                self?.send(EventType.inputAudioEnd, InputAudioEnd(pointer: pointer, dictationID: nil))
            }
        } else {
            send(EventType.inputAudioEnd, InputAudioEnd(pointer: pointer, dictationID: dictationID?.uuidString))
        }
        return pointer
    }

    public func taskAction(_ type: String, id: String) {
        guard !closed, pendingQuestion == nil, steering.timer == nil, steering.restrictedTask == nil else { return }
        resetSteering()
        if type == EventType.taskActivate {
            guard canBeginNewRequest else { return }
            awaitingActivity = true
            ensureCaptureRunning()
            runAfterFreshFrame { [weak self] in
                guard let self, self.resumeOrdinaryRequest() else { return }
                self.send(type, ["task_id": id])
            }
            return
        }
        send(type, ["task_id": id])
    }

    /// Planner context from the local memory ("" clears it on the brain).
    public func setMemory(_ text: String, clearPaths: Bool = false) {
        var payload: [String: JSONValue] = ["text": .string(text.prefixScalars(WireLimits.memoryChars))]
        if clearPaths {
            payload["clear_paths"] = .bool(true)
        }
        send(EventType.memorySet, JSONValue.object(payload))  // the brain refuses longer
    }

    /// Ask the brain to type `text` into the focused field. It runs as a
    /// `type` command through the safety gate in the session's mode, and
    /// comes back down as a normal command. False when there is nothing to type.
    @discardableResult
    public func insertAnswer(_ text: String) -> Bool {
        guard !closed, !insertPending, pendingQuestion == nil, !steeringInProgress,
              let t = AnswerText.forInsert(text), canBeginNewRequest else { return false }
        resumeInput()
        insertPending = true
        awaitingActivity = true
        ensureCaptureRunning()
        runAfterFreshFrame { [weak self] in
            guard let self, self.insertPending, self.resumeOrdinaryRequest() else { return }
            self.send(EventType.answerInsert, ["text": t])
        }
        return true
    }

    /// Set while an Insert waits for its `type` line (the brain refuses an
    /// Insert while anything else runs, so the next `type` is the Insert's).
    var insertPending = false

    /// Tests replace this; the app asks macOS which app is frontmost.
    var targetFrontmostCheck: (() -> Bool)?

    func targetFrontmost() -> Bool {
        if let check = targetFrontmostCheck { return check() }
        guard let t = config.targetApp, let pid = Apps.find(t)?.processIdentifier else { return false }
        return Apps.frontmost?.processIdentifier == pid
    }

    /// Private mode: Insert types only into the shared app. Background mode
    /// already types into that app's process alone; Drive types into the
    /// frontmost app, so there the shared app must be frontmost. Nil = allowed.
    static func insertRefusal(mode: InputMode, targetApp: String?, targetFrontmost: Bool) -> String? {
        guard let app = targetApp, !app.isEmpty, mode == .drive, !targetFrontmost else { return nil }
        return "off_target_app: Private mode inserts only into \(app); switch to it and try again"
    }

    /// Start the always-on live session (voice + screen). Audio then goes to
    /// the live model continuously via `sendAudio`; no `endAudio` needed.
    public func startLive(provider: String? = nil) {
        guard !closed, pendingQuestion == nil, !steeringInProgress, canBeginNewRequest else { return }
        resumeInput()
        guidance = .off
        awaitingActivity = true
        ensureCaptureRunning()
        send(EventType.liveStart, LiveStart(provider: provider, speak: speakLive))
    }

    public func stopLive() {
        send(EventType.liveStop, [String: String]())
        voice.flush()
    }

    func answerAX(_ q: AXQuery) {
        // A session with a target app answers about that target only (in
        // Private mode, the process the capture is bound to); the query's own
        // `app` is ignored.
        let target = config.targetApp ?? q.app
        let allowFullScreenOCR = config.targetApp == nil
        let bound = config.isPrivate ? capturer?.bound : nil
        let mapping = latest
        let frameJPEG = latestFrameJPEG
        let t0 = Date()
        let requestEpoch = generation
        axWork.async { [weak self] in
            let app = AXSearch.app(target: target, bound: bound)
            let (name, axEls) = AXSearch.elements(of: app, mapping: mapping)
            let wins = AXSearch.windowRects(of: app, mapping: mapping)
            var els = axEls
            let canRunOCR = app != nil || allowFullScreenOCR
            if canRunOCR, els.count < ScreenOCR.sparseAXThreshold, let jpeg = frameJPEG, let mapping {
                let secureGlobal = app.map { SecureFields.rects(pid: $0.processIdentifier) } ?? []
                let securePx = ScreenOCR.securePixelRects(globalRects: secureGlobal, mapping: mapping)
                let allowedRects: [CGRect]? = app != nil
                    ? wins.compactMap { r in r.count == 4 ? CGRect(x: r[0], y: r[1], width: r[2], height: r[3]) : nil }
                    : nil
                els += ScreenOCR.recognize(jpeg: jpeg, excludingSecureRects: securePx, allowedRects: allowedRects)
            }
            DispatchQueue.main.async {
                guard let self, self.generation == requestEpoch, !self.stopped else { return }
                self.send(EventType.axResult, AXResult(queryID: q.query_id, app: name, elements: els, windows: wins,
                                                          frame: mapping.map { [$0.shotW, $0.shotH] }))
                self.events.axQuery(q, els.count, Date().timeIntervalSince(t0) * 1000)
            }
        }
    }

    var blankTimer: Timer?

    /// Gray frames shaped like the main display (no pixels from the screen).
    /// With no active display (screen locked and asleep, or a headless
    /// machine) they take a fixed 1440 x 900 point shape instead.
    func startBlankFrames() {
        let display = Displays.all().first
            ?? DisplayGeometry(id: CGMainDisplayID(), x: 0, y: 0, widthPt: 1440, heightPt: 900, scale: 2)
        let map = Displays.mapping(for: display)
        guard let jpeg = Self.grayJPEG(width: map.shotW, height: map.shotH) else { return }
        var seq: UInt32 = 0
        let tick = { [weak self] in
            guard let self, !self.stopped else { return }
            seq &+= 1
            self.sendFrame(CapturedFrame(jpeg: jpeg, seq: seq, ts: self.clock.now(), width: map.shotW, height: map.shotH,
                                         display: display))
        }
        tick()
        blankTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in tick() }
    }

    static func grayJPEG(width: Int, height: Int) -> Data? {
        guard width > 0, height > 0,
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(gray: 0.85, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let img = ctx.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: img).representation(using: .jpeg, properties: [.compressionFactor: 0.7])
    }

    func sendFrame(_ f: CapturedFrame) {
        guard pendingQuestion == nil, connection.isOpen || onSendMedia != nil else { return }
        if stopped || steering.restrictedTask != nil { steeringFrame(f); return }
        steering.lastWindows = f.windows
        if steering.supported, steering.flow.phase != .idle {
            if f.windows != 1 || steering.pin.map({ !steeringTargetBound($0) }) == true {
                steeringLostTarget()
                if stopped { return }
            } else { bindSteeringWindow() }
        }
        publishFrame(f)
    }

    func publishFrame(_ f: CapturedFrame) {
        let seq = f.seq > highestFrameSeq ? f.seq : highestFrameSeq &+ 1
        highestFrameSeq = seq
        let normalized = seq == f.seq
            ? f
            : CapturedFrame(jpeg: f.jpeg, seq: seq, ts: f.ts, width: f.width, height: f.height,
                            display: f.display, changedRect: f.changedRect, cropped: f.cropped, windows: f.windows, complete: f.complete)
        let media = MediaFrame(kind: .jpeg, ts: normalized.ts, seq: normalized.seq, payload: normalized.jpeg)
        onSendMedia?(media)
        if connection.isOpen {
            lastCaptureFailure = nil
            connection.send(media: media)
            send(EventType.mediaFrameMeta, normalized.meta)
        }
        history.record(seq: normalized.seq, ts: normalized.ts, changedRect: normalized.changedRect)
        frames[normalized.seq] = normalized.mapping
        if frames.count > 128, let oldest = frames.keys.min() { frames[oldest] = nil }
        latest = normalized.mapping
        latestFrameJPEG = normalized.jpeg
        events.frame(normalized)
        if !stopped && steering.restrictedTask == nil {
            refreshElements(seq: normalized.seq, mapping: normalized.mapping)
        }
        if awaitingFreshFrameAfterResume {
            flushDeferredAfterResume()
        }
    }

    // MARK: element tables (ax.elements)

    var tables = ElementTableStore<AXNode>()
    var lastTable: (id: String, entries: [ElementEntry<AXNode>], size: [Int])?
    var readingElements = false
    var pendingElements: (seq: UInt32, mapping: Mapping)?
    public private(set) var elementReads: [Double] = []  // ms per table read, for logs and benches

    /// After each frame, read the target app's element table for it and send
    /// it when it changed (else a short `unchanged` note, so the brain knows
    /// the table it has still holds for this frame). Only with a target app:
    /// the table holds that app's elements and nothing else (in Private mode,
    /// of the process instance the capture is bound to). One read at a time;
    /// the newest frame waiting goes next.
    func refreshElements(seq: UInt32, mapping: Mapping) {
        guard config.targetApp != nil, !stopped else { return }
        let bound = capturer?.bound
        if config.isPrivate && bound == nil { return }
        if readingElements {
            pendingElements = (seq, mapping)
            return
        }
        readingElements = true
        let requestEpoch = generation
        let target = config.targetApp
        axWork.async { [weak self] in
            let t0 = Date()
            let app = AXSearch.app(target: target, bound: bound)
            let (entries, truncated) = ElementReader.table(of: app, mapping: mapping)
            let ms = Date().timeIntervalSince(t0) * 1000
            DispatchQueue.main.async {
                guard let self else { return }
                self.readingElements = false
                self.elementReads.append(ms)
                if self.elementReads.count > 200 { self.elementReads.removeFirst(100) }
                if self.generation == requestEpoch && !self.stopped {
                    self.publishTable(seq: seq, mapping: mapping, entries: entries, truncated: truncated)
                }
                if let next = self.pendingElements {
                    self.pendingElements = nil
                    self.refreshElements(seq: next.seq, mapping: next.mapping)
                }
            }
        }
    }

    func publishTable(seq: UInt32, mapping: Mapping, entries: [ElementEntry<AXNode>], truncated: Bool) {
        guard connection.isOpen else { return }
        let size = [mapping.shotW, mapping.shotH]
        if let last = lastTable, last.size == size, ElementOrdering.sameTable(last.entries, entries) {
            send(EventType.axElements, AXElements(table: last.id, frameSeq: seq, frame: size, elements: nil, unchanged: true))
            return
        }
        let id = tables.add(entries)
        lastTable = (id, entries, size)
        send(EventType.axElements, AXElements(table: id, frameSeq: seq, frame: size, elements: entries.map(\.info),
                                              truncated: truncated ? true : nil))
    }

    /// The frontmost app name the brain may see (it goes into the planner's
    /// context): in Private mode only the target's own name, never another
    /// app's; on the whole screen, whichever app is in front.
    static func reportedFrontmost(name: String?, pid: pid_t?, hasTarget: Bool, targetPID: pid_t?) -> String? {
        guard hasTarget else { return name }
        guard let pid, let targetPID, pid == targetPID else { return nil }
        return name
    }

    func publishState() {
        guard !stopped, pendingQuestion == nil else { return }
        let front = Apps.frontmost
        let p = Displays.pointer
        guard !busy else { return }
        let targetPID = config.targetApp.flatMap { t in capturer?.bound?.pid ?? ScreenCapturer.targetProcess(t)?.processIdentifier }
        let frontName = Self.reportedFrontmost(name: front?.localizedName, pid: front?.processIdentifier,
                                               hasTarget: config.isPrivate, targetPID: targetPID)
        // What Space or Return would press, for the brain's safety gate: read
        // only from the app AX may read (the target, else the frontmost app),
        // off the main thread so an app that hangs cannot stall the client;
        // the next report carries it.
        // Each read carries the last command that had run when it started
        // (`after_cmd`): the brain discards a read that a later focus-moving
        // command may have made stale, however late the read arrives.
        if AXPermission.trusted, !readingFocus {
            readingFocus = true
            let app = AXSearch.app(target: config.targetApp, bound: capturer?.bound)
            let after = lastRanCmd
            let epoch = generation
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let f = AXSearch.focus(of: app)
                DispatchQueue.main.async {
                    self?.readingFocus = false
                    guard self?.generation == epoch, self?.pendingQuestion == nil else { return }
                    self?.lastFocus = f
                    self?.lastFocusAfter = after
                }
            }
        }
        let focus = lastFocus
        let s = ClientState(held: executor.held.names, frontmostApp: frontName, pointerX: p.x.rounded(), pointerY: p.y.rounded(),
                            axFocus: focus.map { ($0.role, $0.title) }, focusContext: focus?.context,
                            focusAfterCmd: lastFocusAfter)
        // Only on change, and the pointer only coarsely, to keep traffic low.
        var coarse = s
        coarse.pointer = .init(x: (p.x / 50).rounded() * 50, y: (p.y / 50).rounded() * 50)
        guard coarse != lastState else { return }
        lastState = coarse
        var data = (try? JSONValue.from(s)) ?? [:]
        if case .object(var o) = data {
            o["drive_consent"] = .bool(config.driveConsent)
            data = .object(o)
        }
        connection.send(Envelope(type: EventType.clientState, session: sessionID, ts: clock.now(), data: data))
    }

    /// Keep the wire error for diagnostics. Explain common task endings in
    /// the user's language before suggesting another attempt.
    static func failureText(_ error: ErrorEvent) -> String {
        switch error.code {
        case "question_timeout":
            return tr("等待回答超时，任务已停止。", "No answer received in time. Task stopped.")
        case "question_cancelled":
            return tr("已按你的回答停止任务。", "Stopped at your request.")
        case "question_unavailable":
            return tr("无法继续追问，任务已停止。请检查当前窗口，勿提供密码或验证码。", "Cannot ask for more details. Task stopped. Check the window and keep passwords and codes private.")
        case "question_no_frame":
            return tr("收到回答后没有取得新画面，已停止。", "No new frame after your reply. Task stopped.")
        case "steering", "revision", "revision_expired", "revision_invalid", "steering_unavailable":
            return tr("改口已失效。请先查看原窗口，再重新输入完整的剩余步骤。", "Correction expired. Check the original window and enter the remaining steps in full.")
        case "read_only":
            return tr("已按只读要求拦下操作。请核对当前页面。", "The request is read-only. No conflicting action was allowed.")
        case "search_scope":
            return tr("未确认指定范围内的搜索框。请打开目标页面或核对检索来源。", "No verified search field in the requested source. Check the page or confirm the source.")
        case "duplicate_destination":
            return tr("已经创建过目标，请先检查该文件，避免重复新建。", "An output was already created. Check it before continuing.")
        case "missing_effect":
            return tr("没有收到对应操作的回执，请先检查目标，避免重复执行。", "No matching operation was acknowledged. Check the target before retrying.")
        case "drawing_interrupted":
            return tr("绘制中断，已停止。请先检查画布上留下的笔画。", "Drawing stopped. Check the canvas for partial strokes.")
        case "canvas_changed":
            return tr("无法确认仍在原来的画布，已停止。请检查当前文档和已有笔迹。", "Couldn't confirm the same canvas. Stopped. Check the current document and existing strokes.")
        case "drawing_unavailable":
            return tr("未确认画出笔画。请打开可绘制的空白画布，选中画笔后再试。", "No pen gesture confirmed. Open a blank canvas and select a pen first.")
        case "drawing_mismatch":
            return tr("未能核实画布上的红圆。请检查形状、颜色和当前文档，已停止重试。", "Couldn’t verify a red circle. Check the shape, color and document. Retries stopped.")
        case "app_switch_loop":
            return tr("反复切换应用后仍没有操作成功，已停止。请检查目标窗口和对话框。", "App switching made no progress. Stopped. Check the target window and any dialogs.")
        case "stuck":
            return tr("重复操作后仍未完成，已停止。可以把请求拆小，只说下一步要做什么。", error.message)
        case "unverified":
            return tr("无法确认操作结果。请先检查目标应用，避免重复执行。", error.message)
        case "timeout":
            return tr("任务超时，已停止。请先检查做到哪一步，再继续。", error.message)
        case "max_turns":
            return tr("已达到本次操作步数上限。请检查进度，再告诉我下一步。", error.message)
        default: return error.message
        }
    }

    // MARK: - Incoming

    private func clearQuestion() {
        guard pendingQuestion != nil else { return }
        pendingQuestion = nil
        questionDeadline = nil
        events.question?(nil)
    }

    private func receiveQuestion(_ env: Envelope) {
        guard !stopped, pendingQuestion == nil, capabilities.contains("task.questions"),
              let sessionID, !sessionID.isEmpty, env.session == sessionID,
              let q = try? env.payload(TaskQuestion.self), q.valid,
              q.task_id == progressTask, q.task_id == questionOwner,
              !answeredQuestions.contains(q.question_id),
              live == nil, !steeringInProgress, steering.restrictedTask == nil, !takeoverPending,
              !busy, !insertPending, inFlight == nil, queue.isEmpty, overlay?.model.confirm == nil else { return }
        halt(nack: nil)
        resetSteering()
        drawingApproval = nil
        lastState = nil
        lastFocus = nil
        lastFocusAfter = nil
        pendingElements = nil
        lastTable = nil
        tables.removeAll()
        stopCapture()
        pendingQuestion = q
        questionDeadline = clock.now() + Double(q.timeout_s)
        events.question?(q)
    }

    /// A reply cannot approve an action, enqueue a second task or revive a stopped task.
    @discardableResult
    public func answerQuestion(_ question: TaskQuestion, text: String) -> Bool {
        guard !stopped, pendingQuestion == question, question.task_id == progressTask,
              let deadline = questionDeadline, clock.now() < deadline, let reply = question.reply(text) else { return false }
        answeredQuestions.insert(question.question_id)
        clearQuestion()
        awaitingActivity = true
        send(EventType.taskAnswer, reply)
        ensureCaptureRunning()
        return true
    }

    func handle(_ env: Envelope) {
        // A lane can never inherit this session's real keyboard or mouse.
        guard !closed, !LaneIdentity.tagged(env.data) else { return }
        if steering.supported, env.type != EventType.sessionCreated, env.session != sessionID {
            steeringLostTarget()
            return
        }
        // Preserve legacy notifications without a session tag. A tagged
        // event must never be attributed to a different open session.
        if env.type != EventType.sessionCreated, let sessionID, let owner = env.session, owner != sessionID { return }
        if stopped || pendingQuestion != nil {
            switch env.type {
            case EventType.commands, EventType.confirmRequest, EventType.inkDraw, EventType.say, EventType.axQuery:
                return  // In transit before Escape. Never post, confirm or speak a superseded turn.
            default: break  // Still consume task completion, pause and correlated transcription.
            }
        }
        switch env.type {
        case EventType.taskQuestion:
            receiveQuestion(env)
        case EventType.sessionCreated:
            if let c = try? env.payload(SessionCreated.self) {
                if sessionID != nil && steering.supported {
                    userStop()
                    steering.supported = false
                    return
                }
                guard !c.session.isEmpty, env.session == nil || env.session == c.session else { return }
                if sessionID != nil && (env.session != nil || progressTask != nil || busy || awaitingActivity || insertPending || providingGuidance) {
                    return
                }
                sessionID = c.session
                steering.supported = offersSteering && c.task_steering == true && !c.session.isEmpty &&
                    (env.session == nil || env.session == c.session)
                supportsWriting = config.writingDrafts && c.writing_draft == true
                reviewsDictation = config.reviewDictation && c.dictation_review == true
                events.connected(c)
            }
        case EventType.writingResult:
            if supportsWriting, !stopped, let result = try? env.payload(WritingResult.self) {
                events.writing(result)
            }
        case EventType.labelUpdated:
            if var l = try? env.payload(LabelUpdated.self) {
                // A late progress label cannot revive an already completed
                // explanation or turn the next request into a correction.
                if guidance == .finished, live == nil, ["Working", "Thinking", "Waiting for you"].contains(l.label) { return }
                if providingGuidance, l.label == "Working" { l = LabelUpdated(label: "Thinking") }
                // The first response can take seconds. A confirmation
                // is waiting for the user to click or type.
                planning = l.label == "Thinking" || l.label == "Working"
                if planning {
                    awaitingActivity = false
                    ensureCaptureRunning()
                }
                if l.label == "Paused" || l.label == "Listening" {
                    takeoverPending = false
                    if l.label == "Paused" { awaitingActivity = false }
                    if l.label == "Paused", guidance == .waiting { guidance = .finished }
                    halt(nack: nil)
                    scheduleIdleCaptureStop()
                }
                if l.label == "Listening", overlay?.model.confirm != nil {
                    // A late idle update must not answer an open confirmation.
                } else if l.label == "Listening", let open = events.microphoneOpen, !open() {
                    // Don't erase a local error, completion or ongoing transcription.
                    if let model = overlay?.model, model.state != .error && model.state != .done {
                        model.set(state: .idle)
                    }
                } else {
                    overlay?.model.setLabel(l.label, detail: l.detail)
                }
                events.label(l)
            }
        case EventType.commands:
            guard !takeoverPending else { return }  // old commands may still be in flight
            if let c = try? env.payload(CommandsEvent.self) {
                queue += c.cmds.map { var w = $0; if w.frame_seq == nil { w.frame_seq = c.frame_seq }; return w }
                pump()
            }
        case EventType.safetyStarted, EventType.safetyFinished:
            if let s = try? env.payload(SafetyEvent.self) {
                if (s.risk ?? 0) > 0 || s.outcome == "block" || s.outcome == "confirm" {
                    if steering.restrictedTask == nil { steeringLostTarget() }
                }
                events.safety(s, env.type == EventType.safetyFinished)
                if s.outcome == "block" { overlay?.model.showError(s.reason.map { String($0.prefix(40)) } ?? "Blocked for safety") }
            }
        case EventType.confirmRequest:
            guard !takeoverPending else { return }
            if let r = try? env.payload(ConfirmRequest.self) { confirm(r) }
        case EventType.inkDraw:
            if let i = try? env.payload(InkDraw.self) { ink(i) }
        case EventType.say:
            if let s = try? env.payload(SayEvent.self) { say(s.text) }
        case EventType.taskUpdated:
            if let t = try? env.payload(TaskUpdated.self) {
                if (guidance == .finished || guidance == .queued), t.state == "active", live == nil { return }
                if steering.supported { steeringTask(t, session: env.session) }
                if stopped, t.state == "active" { return }
                if t.state == "active", progressTask != t.task_id {
                    if case .task(let owner) = guidance, owner != t.task_id { return }
                    if guidance == .waiting { guidance = .task(t.task_id) }
                    clearQuestion()
                    answeredQuestions.removeAll()
                    questionOwner = t.origin == "user" && t.revision_id == nil ? t.task_id : nil
                    progressTask = t.task_id
                    taskBegan = clock.now()
                    canvasPin = guidance == .off && capabilities.contains("canvas.identity") ? CanvasPin(t) : nil
                    if let pin = canvasPin {
                        let ticket = generation
                        work.async { [weak self] in
                            if self?.generation == ticket { pin.begin() }
                        }
                    }
                    actionNumber = 0
                    awaitingActivity = false
                    ensureCaptureRunning()
                } else if t.task_id == progressTask && (t.state == "done" || t.state == "stopped") {
                    let guided = guidance == .task(t.task_id)
                    if guided { finishGuidance() }
                    clearQuestion()
                    questionOwner = nil
                    progressTask = nil
                    taskBegan = nil
                    canvasPin = nil
                    actionNumber = 0
                    awaitingActivity = false
                    // A full task list also contains old terminal records.
                    // Only the task we were showing can end the current indication.
                    if t.state == "done", t.source_request == nil, overlay?.model.state != .error, overlay?.model.confirm == nil {
                        let note = guided ? tr("指引结束 · 未代你操作", "Instructions ready · No action taken")
                            : config.mode == .dryRun ? tr("演练结束 · 未实际执行", "Rehearsed · No changes made") : nil
                        overlay?.model.set(state: .done, text: note)
                    } else {
                        overlay?.model.hideCursor()
                    }
                    scheduleIdleCaptureStop()
                }
                events.task(t)
            } else if steering.supported {
                steeringLostTarget()
            }
        case EventType.axQuery:
            if let q = try? env.payload(AXQuery.self) {
                if steering.restrictedTask != nil {
                    // Reuse only the latest validated window table. Never
                    // broaden an amended request into a whole-app OCR scan.
                    guard let pin = steering.pin, steeringTargetBound(pin),
                          let reading = steering.reading else { userStop(); return }
                    send(EventType.axResult, AXResult(queryID: q.query_id, app: pin.identity.app,
                                                      elements: reading.elements, frame: steering.size))
                } else { answerAX(q) }
            }
        case EventType.liveState:
            if let l = try? env.payload(LiveState.self) {
                if l.on { steeringLostTarget() }
                live = l.on ? l : nil
                awaitingActivity = false
                if l.on {
                    ensureCaptureRunning()
                } else {
                    voice.flush()
                    scheduleIdleCaptureStop()
                }
                overlay?.model.set(state: l.on ? .listening : .idle)
                if let e = l.error { overlay?.model.showError(e) }
                events.liveState(l)
            }
        case EventType.liveTranscript:
            if let t = try? env.payload(LiveTranscript.self) {
                if t.dictation_id != nil {
                    if reviewsDictation && (!stopped || correctionClip == t.dictation_id) && t.final == true && t.role == "user" { events.dictation(t) }
                    return
                }
                if t.role == "user" { overlay?.model.transcript(t.text) } else { overlay?.model.say(t.text) }
                events.liveTranscript(t)
            }
        case EventType.liveActivity:
            if let a = try? env.payload(LiveActivity.self) {
                if a.interrupted == true { voice.flush() }
                if a.who == "user", a.active, !busy { overlay?.model.set(state: .listening) }
                events.liveActivity(a)
            }
        case EventType.clockReport:
            if let c = try? env.payload(ClockReport.self) { events.clock(c) }
        case EventType.error:
            if let e = try? env.payload(ErrorEvent.self) {
                if e.dictation_id != nil {
                    if reviewsDictation && (!stopped || correctionClip == e.dictation_id) { events.error(e) }
                    return
                }
                if steering.supported { steeringLostTarget() }
                clearQuestion()
                if e.code == "insert" || e.code == "bad_event" { insertPending = false }  // that Insert will not come down
                if e.code == "bad_event", guidance == .waiting { finishGuidance() }
                overlay?.model.showError(Self.failureText(e))
                events.error(e)
            }
        default:
            events.log("unhandled event \(env.type)")
        }
    }

    /// The pill waits the shorter of the brain's countdown and Settings.
    /// A missing or nonsense value falls back to the 10 s cap.
    static func confirmWait(requested: Double, limit: Double) -> Double {
        let cap = limit.isFinite && limit > 0 ? limit : 10
        let asked = requested.isFinite && requested > 0 ? requested : cap
        return min(asked, cap)
    }

    func currentConfirmContext() -> ConfirmContext {
        if let provider = confirmContextProvider { return provider() }
        let front = Apps.frontmost?.localizedName
        return ConfirmContext(
            frontmostApp: front,
            focusRole: lastFocus?.role,
            focusTitle: lastFocus?.title,
            focusContext: lastFocus?.context
        )
    }

    func replyConfirm(id: String, approved: Bool) {
        guard !stopped else { return }
        if steering.restrictedTask == nil { resetSteering() }
        let allow: Bool
        let stroke = strokeConfirms.remove(id) != nil
        if approved && guidance == .off {
            allow = confirmGuard.approve(confirmID: id, current: currentConfirmContext())
            if !allow {
                events.log("confirmation invalidated: target changed before approval")
            } else if stroke, let task = progressTask {
                drawingApproval = (task, currentConfirmContext().frontmostApp)
            }
        } else {
            confirmGuard.cancel(confirmID: id)
            allow = false
        }
        send(EventType.confirmReply, ConfirmReply(confirmID: id, approved: allow))
        if !allow && steering.restrictedTask != nil { userStop() }
    }

    func confirm(_ r: ConfirmRequest) {
        guard guidance == .off else {
            replyConfirm(id: r.confirm_id, approved: false)
            return
        }
        if steering.restrictedTask == nil { resetSteering() }
        else if !proposeSteeredWrite(r) {
            replyConfirm(id: r.confirm_id, approved: false)
            return
        }
        confirmGuard.propose(confirmID: r.confirm_id, cmdID: r.cmd_id ?? "", context: currentConfirmContext(),
                             operation: r.operation, table: r.element_table)
        if let line = r.operation, case .stroke? = CommandParser.parse(line)?.command {
            strokeConfirms.insert(r.confirm_id)
        }
        // A brain that does not know full authority may still ask: answer at
        // once. The guard still checks that the target has not changed.
        if config.fullAuthority && steering.restrictedTask == nil {
            events.log("confirmation approved by full authority")
            replyConfirm(id: r.confirm_id, approved: true)
            return
        }
        if let o = overlay {
            var summary = r.summary
            if steering.restrictedTask != nil, let line = r.operation,
               case .typeElement(_, let text)? = CommandParser.parse(line)?.command, let pin = steering.pin {
                let name = pin.identity.app
                summary = tr("在 \(name) 原焦点写入一次「\(text)」", "Type once in the original \(name) field “\(text)”")
            }
            o.model.requestConfirm(id: r.confirm_id, summary: summary,
                                   countdown: Self.confirmWait(requested: r.countdown_s, limit: confirmCountdown))
        } else {
            // A headless test may simulate a choice in dry-run only.
            let ok = config.mode == .dryRun && config.autoConfirm == true
            events.log("confirmation \(ok ? "approved" : "denied") by --confirm policy")
            replyConfirm(id: r.confirm_id, approved: ok)
        }
    }

    func ink(_ i: InkDraw) {
        guard let o = overlay, let m = latest else { return }
        let x = i.params["x"]?.double ?? 0, y = i.params["y"]?.double ?? 0
        let w = i.params["w"]?.double ?? i.params["r"].map { ($0.double ?? 10) * 2 } ?? 40
        let h = i.params["h"]?.double ?? w
        let a = m.toGlobal(x, y), b = m.toGlobal(x + w, y + h)
        let color = Theme.Palette.canopy
        o.model.draw(.init(shape: i.shape, rect: CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y), color: color,
                           until: BuddyModel.now + Double(i.ttl_ms ?? 1200) / 1000, text: i.params["text"]?.string,
                           clip: inkClip(m)))
    }

    /// A `say` line: the bubble, and the voice unless Live is talking itself.
    func say(_ text: String) {
        overlay?.model.say(text)
        if live == nil, !stopped { speaker?.speak(text) }
        events.say(text)
    }

    /// Where ink may land: the target app's windows (the process the capture
    /// is bound to), else the frame's area. Global points.
    func inkClip(_ m: Mapping?) -> [CGRect]? {
        if config.targetApp != nil {
            guard let pid = capturer?.bound?.pid else { return m.map { [Self.area($0)] } ?? [] }
            return ScreenCapturer.windowBounds(pid: pid).map { CGRect(x: $0.x, y: $0.y, width: $0.w, height: $0.h) }
        }
        return m.map { [Self.area($0)] }
    }

    static func area(_ m: Mapping) -> CGRect {
        CGRect(x: m.display.x, y: m.display.y, width: m.display.widthPt, height: m.display.heightPt)
    }

    /// Point and draw lines: what they show, in global points (pure, testable).
    /// `area`: the element's frame for `#N` lines; `bounds`: its display.
    static func mark(for c: Command, mapping m: Mapping?, area: CGRect? = nil, at center: CGPoint? = nil,
                     bounds: CGRect? = nil) -> GuideMark? {
        func g(_ x: Int, _ y: Int) -> CGPoint? { m.map { let p = $0.toGlobal(Double(x), Double(y)); return CGPoint(x: p.x, y: p.y) } }
        switch c {
        case .pointAt(let x, let y, let label):
            guard let p = g(x, y) else { return nil }
            return GuideMark(kind: "point", point: p, rect: CGRect(origin: p, size: .zero), label: label)
        case .pointElement(_, let label):
            guard let p = center else { return nil }
            return GuideMark(kind: "point", point: p, rect: area ?? CGRect(origin: p, size: .zero), label: label)
        case .draw(let d):
            guard let place = DrawGeometry.place(d, mapping: m, element: d.element != nil ? area : nil, bounds: bounds) else {
                return d.shape == .answer || d.shape == .erase ? GuideMark(kind: d.shape.rawValue, label: d.text ?? d.id) : nil
            }
            let point = d.shape == .arrow || d.shape == .line ? place.points.last : place.anchor
            return GuideMark(kind: d.shape.rawValue, point: point, rect: place.rect, label: d.text)
        case .clearInk:
            return GuideMark(kind: "clear")
        default:
            return nil
        }
    }

    /// Show a point or `clear`. The overlay flies, the real pointer never moves.
    /// Draw lines go through `runDraw`, which can refuse them.
    func show(_ c: Command, mapping: Mapping?, outcome out: ExecOutcome) {
        guard let mark = Self.mark(for: c, mapping: mapping, area: out.area, at: out.cursor) else { return }
        events.guide(mark)
        guard let o = overlay else { return }
        let store = o.drawing.store
        let now = BuddyModel.now
        switch mark.kind {
        case "clear":
            o.model.clearInk()
            store.clear(byUser: false)
        case "point":
            guard let p = mark.point else { return }
            o.model.point(to: p)
            var below = p.y + 34  // under the companion, which lands on the point
            if let r = mark.rect, r.width > 2, r.height > 2 {  // an element: outline it too
                try? store.add(DrawItem(spec: DrawSpec(shape: .box), place: DrawPlacement(rect: r.insetBy(dx: -4, dy: -4)), start: now))
                below = max(below, r.maxY + 8)
            }
            if let label = mark.label, !label.isEmpty {
                try? store.add(DrawItem(spec: DrawSpec(shape: .label, text: label),
                                        place: DrawPlacement(rect: CGRect(origin: p, size: .zero), anchor: CGPoint(x: p.x, y: below)),
                                        start: now))
            }
        default:
            break
        }
    }

    /// A draw line: place it, check it (drawing paused, password fields,
    /// limits), show it, then acknowledge. A refusal is an ordinary error
    /// (draw_secure_field, draw_limit, draw_paused); the brain only tells the
    /// model, the run goes on.
    func runDraw(_ cmd: WireCommand, _ spec: DrawSpec, mapping: Mapping?, element: (node: AXNode, frame: CGRect)?, ticket: UUID) {
        func done(_ out: ExecOutcome) { if generation == ticket { finish(cmd, out) } }
        guard let o = overlay else {
            done(ExecOutcome(ok: true, via: "overlay", postedAt: clock.now()))
            return
        }
        let store = o.drawing.store
        if spec.shape == .erase {
            if let name = spec.id {
                store.erase(name: name)
            } else if let place = DrawGeometry.place(spec, mapping: mapping) {
                store.erase(touching: place.rect)
            }
            events.guide(GuideMark(kind: "erase", label: spec.id))
            done(ExecOutcome(ok: true, via: "overlay", postedAt: clock.now()))
            return
        }
        let pointer = Displays.pointer
        let displays = Displays.all()
        var guess = pointer
        if let e = element {
            guess = CGPoint(x: e.frame.midX, y: e.frame.midY)
        } else if let m = mapping, spec.nums.count >= 2 {
            let g = m.toGlobal(Double(spec.nums[0]), Double(spec.nums[1]))
            guess = CGPoint(x: g.x, y: g.y)
        }
        let bounds = OverlayGeometry.display(for: guess, in: displays).map(OverlayGeometry.frame(of:))
        let placed = DrawGeometry.place(spec, mapping: mapping, element: element?.frame, bounds: bounds)
            ?? (spec.shape == .answer ? DrawPlacement(rect: CGRect(origin: pointer, size: .zero), anchor: pointer) : nil)
        guard let place = placed else {
            done(ExecOutcome(ok: false, error: "no_frame_mapping", via: "none"))
            return
        }
        if store.paused {
            done(ExecOutcome(ok: false, error: "draw_paused: the user turned drawing off", via: "none"))
            return
        }
        let target = config.targetApp
        let free = spec.shape == .answer && spec.nums.isEmpty && element == nil
        let center = CGPoint(x: place.rect.midX, y: place.rect.midY)
        axWork.async { [weak self] in
            // The window it sits on (it follows that window), and that app's
            // password fields: frames only, never values, never sent.
            guard let self else { return }
            let pid = target.flatMap { Apps.find($0)?.processIdentifier } ?? element?.node.pid
            let found = free ? (window: nil, fields: []) : self.drawLookup(center, pid, element == nil)
            let win = found.window
            let covers = SecureFields.covers(place, shape: spec.shape, fields: found.fields)
            DispatchQueue.main.async {
                guard self.generation == ticket else { return }
                if covers {
                    done(ExecOutcome(ok: false, error: "draw_secure_field: never drawn over a password field", via: "none"))
                    return
                }
                var start = BuddyModel.now
                var drawTime = 0.45
                if spec.shape.isInk || spec.shape == .stroke {
                    let speed = Double(spec.speed ?? (spec.shape == .marker ? 900 : spec.shape == .stroke ? 1400 : 700))
                    drawTime = Polyline.duration(place.points, speed: speed)
                    if spec.shape.isInk { start += o.model.trace(place.points, duration: drawTime) }
                }
                let item = DrawItem(spec: spec, place: place, start: start, drawTime: drawTime, window: win?.id,
                                    onElement: element != nil)
                do {
                    try store.add(item, element: element?.node)
                    self.recordOverlayInk(rect: place.rect, mapping: mapping)
                } catch DrawError.limit(let why) {
                    done(ExecOutcome(ok: false, error: why, via: "none"))
                    return
                } catch {
                    done(ExecOutcome(ok: false, error: "draw_limit", via: "none"))
                    return
                }
                if let w = win { o.drawing.anchor(window: w.id, origin: w.origin) }
                if o.model.automaticCursor {
                    switch spec.shape {
                    case .arrow, .line:
                        if let end = place.points.last { o.model.point(to: end) }
                    case .box, .circle, .ellipse, .highlight:
                        o.model.point(to: CGPoint(x: place.rect.midX, y: place.rect.midY))
                    default: break
                    }
                }
                self.events.guide(GuideMark(kind: spec.shape.rawValue,
                                            point: spec.shape == .arrow || spec.shape == .line ? place.points.last : place.anchor,
                                            rect: place.rect, label: spec.text))
                done(ExecOutcome(ok: true, via: "overlay", postedAt: self.clock.now(), cursor: place.anchor))
            }
        }
    }

    // MARK: - Commands

    /// Commands arrive one at a time. The total is unknown, so number only
    /// steps actually received. Never echo typed content in the floating label.
    static func actionLabel(_ command: Command, step: Int) -> String {
        let action: String
        switch command {
        case .click, .double, .pressElement: action = tr("正在点击", "Clicking")
        case .type, .typeElement: action = tr("正在输入", "Typing")
        case .scroll: action = tr("正在滚动", "Scrolling")
        case .press, .hold, .release: action = tr("正在按键", "Using keyboard")
        case .open: action = tr("正在打开", "Opening")
        case .tile: action = tr("正在调整窗口", "Arranging window")
        case .wait: action = tr("正在等待", "Waiting")
        case .pointAt, .pointElement, .draw: action = tr("正在指引", "Guiding")
        case .move, .drag: action = tr("正在移动", "Moving")
        case .stroke: action = tr("正在画", "Drawing")
        default: action = BuddyState.working.word
        }
        return tr("第 \(step) 步", "Step \(step)") + " · " + action
    }

    /// A pointer click or drag, or a control's fallback to a click at its
    /// centre, needs the user's yes to this command, or full authority: the
    /// brain then asks no one, so no yes ever arrives. Stale-frame and
    /// target checks still apply.
    func approvedToAct(_ cmd: WireCommand) -> Bool {
        guard guidance == .off else { return false }
        return confirmGuard.hasApproval(for: cmd.cmd_id) || (config.fullAuthority && steering.restrictedTask == nil)
            || drawingCovers(cmd)
    }

    /// A stroke of the drawing the user already agreed to in this task.
    func drawingCovers(_ cmd: WireCommand) -> Bool {
        guard steering.restrictedTask == nil, let approval = drawingApproval, let task = progressTask,
              approval.task == task, approval.app == currentConfirmContext().frontmostApp,
              case .stroke? = CommandParser.parse(cmd.line)?.command else { return false }
        return true
    }

    /// Run queued commands one at a time; acknowledge each.
    func pump() {
        guard inFlight == nil, !queue.isEmpty else { return }
        let cmd = queue.removeFirst()
        if steering.restrictedTask == nil { steering.flow.dispatched(cmd) }
        inFlight = cmd
        busy = true
        // Check before insertion, approval, AX, clipboard, focus, app launch
        // and all input branches. Reject unknown lines as well.
        guard guidance == .off || (providingGuidance && guidance != .queued && Self.guideAllows(cmd.line)) else {
            finish(cmd, ExecOutcome(ok: false, error: Executor.guideRefusal, via: "none"))
            return
        }
        // An Insert's `type` line, checked before any backend is picked.
        if insertPending, case .type? = CommandParser.parse(cmd.line)?.command {
            insertPending = false
            let mode = cmd.mode.flatMap(InputMode.init(rawValue:)) ?? config.mode
            if let refusal = Self.insertRefusal(mode: mode, targetApp: config.targetApp, targetFrontmost: targetFrontmost()) {
                finish(cmd, ExecOutcome(ok: false, error: refusal, via: "none"))
                return
            }
        }
        guard let backend = backend(for: cmd) else {
            finish(cmd, ExecOutcome(ok: false, error: "mode_unavailable", via: "none"))
            return
        }
        let approved = approvedToAct(cmd)
        if let staleReason = confirmGuard.verifyAndConsume(cmdID: cmd.cmd_id, current: currentConfirmContext(),
                                                             operation: cmd.line, table: cmd.element?.table) {
            finish(cmd, ExecOutcome(ok: false, error: staleReason, via: "none"))
            return
        }
        let ticket = generation
        let mapping = cmd.frame_seq.flatMap { frames[$0] } ?? latest
        let parsed = CommandParser.parse(cmd.line, width: mapping?.shotW, height: mapping?.shotH)
        guard let p = parsed, let command = p.command else {
            var reason = "unparsed"
            if case .rejected(let r)? = parsed?.result { reason = r }
            finish(cmd, ExecOutcome(ok: false, error: "bad_command: \(reason)", via: "none"))
            return
        }
        guard restrictedCommand(cmd, action: command, approved: approved) else {
            refuseSteeredInput(cmd)
            return
        }
        if steering.restrictedTask != nil {
            switch command {
            case .typeElement(_, let text):
                runSteeredWrite(cmd, text: text, ticket: ticket)
                return
            default: break
            }
        }
        if !approved && backend.mode != .dryRun && backend.mode != .guide {
            switch command {
            case .click, .double, .drag, .holdMouse, .stroke:
                finish(cmd, ExecOutcome(ok: false, error: "confirmation_required", via: "none"))
                return
            default: break
            }
        }
        if let model = overlay?.model, model.confirm == nil {
            actionNumber += 1
            let preview = cmd.mode == InputMode.dryRun.rawValue || config.mode == .dryRun
            let label = preview ? tr("演练第 \(actionNumber) 步 · 未执行", "Preview · Step \(actionNumber)") : Self.actionLabel(command, step: actionNumber)
            let elapsed = taskElapsedMs.map { $0 / 1000 } ?? 0
            let time = elapsed > 0 && !preview ? " · " + tr("\(elapsed) 秒", "\(elapsed) s") : ""
            model.set(state: .working, text: label + time)
        }
        if command.element != nil {
            runElement(cmd, command, backend: backend, ticket: ticket, approved: approved)
            return
        }
        if case .copyRegion = command {
            // No screen point to act on, so no stale check: the picture is the
            // frame region the model chose, cut by the brain.
            finish(cmd, backend.copyPicture(cmd.image.flatMap { Data(base64Encoded: $0.png) }))
            return
        }
        if isStaleTarget(for: command, frameSeq: cmd.frame_seq, now: clock.now()) {
            finish(cmd, ExecOutcome(ok: false, error: "stale_target", via: "none"))
            return
        }
        // Never block the serial input queue (and therefore Stop) on a wait.
        if case .wait(let ms) = command {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms)) { [weak self] in
                guard let self, self.generation == ticket else { return }
                self.finish(cmd, ExecOutcome(ok: true, via: "noop", postedAt: self.clock.now()))
            }
            return
        }
        if command.isShow {
            // Point and ink: the executor checks the mode (and posts nothing),
            // then the overlay shows it; the ack does not wait for the flight.
            let out = backend.execute(command, mapping: mapping)
            if out.ok, case .draw(let d) = command {
                runDraw(cmd, d, mapping: mapping, element: nil, ticket: ticket)
                return
            }
            if out.ok { show(command, mapping: mapping, outcome: out) }
            finish(cmd, out)
            return
        }
        // The action runs now; the Drop flies to the target alongside it.
        if let o = overlay, config.flyToTargets, shouldIndicate(cmd, command) {
            if let pt = command.point, let m = mapping {
                let g = m.toGlobal(Double(pt.x), Double(pt.y))
                o.model.fly(to: CGPoint(x: g.x, y: g.y))
            } else if command.point == nil {
                o.model.indicateAction()
            }
        }
        let pin = backend.mode == .drive ? canvasPin : nil
        work.async { [weak self] in
            // Stopped while this waited on the queue: post nothing.
            guard let self, self.generation == ticket else { return }
            let valid = pin?.permits(command, mapping: mapping) ?? true
            guard self.generation == ticket else { return }
            let out = valid ? backend.execute(command, mapping: mapping, continuing: { self.generation == ticket })
                : ExecOutcome(ok: false, error: "canvas_changed", via: "none")
            DispatchQueue.main.async {
                guard self.generation == ticket else { return }
                self.noteInk(command, out)
                self.finish(cmd, out)
            }
        }
    }

    func isStaleTarget(for command: Command, frameSeq: UInt32?, now: Double) -> Bool {
        if case .stroke = command {
            guard let seq = frameSeq, let planned = frames[seq], let current = latest else { return false }
            return planned != current
        }
        guard let pt = command.point else { return false }
        return history.isStale(seq: frameSeq, now: now, point: pt)
    }

    func recordOverlayInk(rect: CGRect, mapping: Mapping?) {
        guard let m = mapping, rect.width > 0 || rect.height > 0 else { return }
        let maxX = m.display.x + max(0, m.display.widthPt - 0.5)
        let maxY = m.display.y + max(0, m.display.heightPt - 0.5)
        let x0 = min(max(Double(rect.minX), m.display.x), maxX)
        let y0 = min(max(Double(rect.minY), m.display.y), maxY)
        let x1 = min(max(Double(rect.maxX), m.display.x), maxX)
        let y1 = min(max(Double(rect.maxY), m.display.y), maxY)
        guard let a = m.toShot(x0, y0), let b = m.toShot(x1, y1) else { return }
        history.recordInk(ts: clock.now(), points: [a, b])
    }

    /// A pen stroke that posted events leaves ink: the next stroke next to
    /// it is not acting on a changed screen.
    func noteInk(_ command: Command, _ out: ExecOutcome) {
        guard case .stroke(let points) = command, out.ok, out.via != "none", out.via != "dry-run" else { return }
        history.recordInk(ts: clock.now(), points: points.map { ($0.x, $0.y) })
    }

    private func refuseSteeredInput(_ cmd: WireCommand) {
        finish(cmd, ExecOutcome(ok: false, error: "stale_target", via: "none"))
    }

    private func runSteeredWrite(_ cmd: WireCommand, text: String, ticket: UUID) {
        guard let pin = steering.pin, !steering.wrote, !text.isEmpty else { refuseSteeredInput(cmd); return }
        steering.wrote = true
        work.async { [weak self] in
            guard let self, self.generation == ticket else { return }
            let result = pin.write(self.executor, text) { self.generation == ticket }
            DispatchQueue.main.async {
                guard self.generation == ticket else { return }
                self.finish(cmd, result)
            }
        }
    }

    func finishSteeredInput() {
        stopped = true
        resetSteering()
        halt(nack: nil)
    }

    /// The desktop app never advertises observation or simulation as a
    /// real action. Guide points and ink are handled by show/runDraw.
    private func shouldIndicate(_ cmd: WireCommand, _ command: Command) -> Bool {
        guard overlay?.model.automaticCursor == true else { return true }
        return config.mode != .dryRun && config.mode != .guide &&
            cmd.mode != InputMode.dryRun.rawValue && !command.isGuideSafe
    }

    /// `press #N` and friends: resolve N in the table the brain named, then
    /// re-read and act on the executor's queue (never on the main thread).
    func runElement(_ cmd: WireCommand, _ command: Command, backend: Executor, ticket: UUID, approved: Bool) {
        guard let ref = cmd.element, ref.n == command.element, let entry = tables.lookup(table: ref.table, n: ref.n) else {
            // An unknown or dropped table: the brain replans on a newer one.
            finish(cmd, ExecOutcome(ok: false, error: "stale_target", via: "none"))
            return
        }
        let mapping = latest
        if let o = overlay, let c = entry.snapshot.center, config.flyToTargets, !command.isShow, shouldIndicate(cmd, command) {
            o.model.fly(to: CGPoint(x: c.x, y: c.y))
        }
        let pin = backend.mode == .drive ? canvasPin : nil
        work.async { [weak self] in
            // Stopped while this waited on the queue: post nothing.
            guard let self, self.generation == ticket else { return }
            let valid = pin?.permits(command, mapping: mapping, element: entry.ref) ?? true
            guard self.generation == ticket else { return }
            let out = valid ? backend.executeElement(command, node: entry.ref, expected: entry.snapshot, mapping: mapping,
                                                     axOnly: cmd.ax_only == true || !approved)
                : ExecOutcome(ok: false, error: "canvas_changed", via: "none")
            DispatchQueue.main.async {
                guard self.generation == ticket else { return }
                if out.ok, case .draw(let d) = command, let area = out.area {
                    self.runDraw(cmd, d, mapping: mapping, element: (entry.ref, area), ticket: ticket)
                    return
                }
                if out.ok, command.isShow { self.show(command, mapping: mapping, outcome: out) }
                self.finish(cmd, out)
            }
        }
    }

    /// What the brain gets for one command: `error` and `observed` only,
    /// never `localNote`.
    func commandResult(_ cmd: WireCommand, _ out: ExecOutcome) -> CommandResult {
        var obs = steering.restrictedTask == nil ? out.observedJSON : JSONValue.object(["via": .string(out.via)])
        if case .object(var o) = obs, !out.planned.isEmpty, config.mode == .dryRun {
            o["planned"] = .array(out.planned.prefix(12).map { .string($0.describe) })
            obs = .object(o)
        }
        return CommandResult(cmdID: cmd.cmd_id, ok: out.ok, at: out.postedAt ?? clock.now(), error: out.error, observed: obs)
    }

    func finish(_ cmd: WireCommand, _ out: ExecOutcome) {
        guard inFlight?.cmd_id == cmd.cmd_id else { return }  // NACKed meanwhile
        inFlight = nil
        busy = !queue.isEmpty
        lastRanCmd = cmd.cmd_id
        if steering.restrictedTask == nil { steering.flow.finished(ok: out.ok) }
        send(EventType.commandResults, CommandResults(results: [commandResult(cmd, out)]))
        // The local note may name another app: log and show it, never send it.
        // While the model may see Freefall the pill can land in a frame, so
        // it then shows the error without the name.
        if let note = out.localNote {
            events.log("cmd \(cmd.cmd_id): \(note)")
            if let o = overlay { o.model.showError(o.visibleToCapture ? "Blocked by another app" : note) }
        }
        events.commandDone(cmd, out)
        if steering.restrictedTask != nil && !out.ok {
            userStop()
            return
        }
        if !queue.isEmpty {
            DispatchQueue.main.async { [weak self] in self?.pump() }
        }
    }

    // MARK: - Stop paths

    func userInput(_ d: InputArbiter.Decision) {
        guard !closed else { return }
        switch d {
        case .ignore: return
        case .interrupt: halt(nack: .userInput)
        case .killAll:
            userStop()
            overlay?.model.set(state: .paused, text: tr("已停止", "Stopped"))
        }
    }

    public func userStop() {
        guard !closed else { return }
        stopped = true
        halt(nack: .escape)
    }

    /// Cancel pending work, release held input, tell the brain.
    func halt(nack scope: NackScope?, forCorrection: Bool = false) {
        generation = UUID()
        clearQuestion()
        if scope != nil && !forCorrection { resetSteering() }
        overlay?.model.hideCursor(fade: scope == nil && overlay?.model.state == .done)
        let interruptPlan = scope == .userInput && config.interruptsOnInput && planning && !takeoverPending
        planning = false
        let ids = ([inFlight] + queue.map { Optional($0) }).compactMap { $0?.cmd_id }
        queue.removeAll()
        insertPending = false
        confirmGuard.clear()
        if scope == .escape {
            dictationWarm = false
            if guidance != .off { guidance = .finished }
            overlay?.model.confirm = nil
            pendingElements = nil
            lastTable = nil
            tables.removeAll()
            resumeFrameTimer?.invalidate()
            resumeFrameTimer = nil
            awaitingFreshFrameAfterResume = false
            deferredAfterResume.removeAll()
            awaitingActivity = false
            correctionClip = nil
            events.cancelDictation(false) // this halt already sends an escape
            voice.flush()
            escapePressed()
        }
        inFlight = nil
        busy = false
        let released = work.sync {
            simulation.releaseAll()
            return executor.releaseAll()
        }
        guard let scope else { return }
        if interruptPlan || !ids.isEmpty || scope == .escape || !released.isEmpty {
            if scope == .userInput { takeoverPending = true }
            let revision = forCorrection ? steeringNack(task: progressTask, clean: ids.isEmpty && released.isEmpty) : nil
            send(EventType.inputNack, revision ?? InputNack(scope: scope, cmdIDs: ids, released: released))
            events.log("nack \(scope.rawValue) cmds=\(ids) released=\(released)")
        }
    }

    /// Release held keys and buttons if the process dies with them down.
    func installCrashRelease() {
        ClientSession.current = self
        atexit { ClientSession.current?.executor.releaseAll() }
        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig) { s in
                ClientSession.current?.executor.releaseAll()
                signal(s, SIG_DFL)
                raise(s)
            }
        }
    }

    nonisolated(unsafe) static weak var current: ClientSession?
}
