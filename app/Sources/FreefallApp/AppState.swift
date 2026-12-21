import AppKit
import AVFoundation
import Combine
import FreefallClient
import FreefallCore
import Security

/// One executed line and its six clocks (ms), for the popover and History.
struct Step: Identifiable, Codable, Equatable {
    enum Status: String, Codable { case done, active, waiting, todo, failed }
    var id: String  // cmd_id
    var line: String
    var text: String  // plain words: "Typed \"Jev\""
    var status: Status
    var ok = true
    var via = ""
    // Older history has no failureCode. Never persist arbitrary executor
    // details here, which can contain text from another app.
    var failureCode: String?
    static func safeFailureCode(_ raw: String?) -> String? {
        guard let code = raw?.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first else { return nil }
        switch code {
        case "stale_target", "target_changed", "canvas_changed", "no_frame_mapping", "off_target_app", "off_target_element",
             "no_target_app", "open_not_found", "mode_unavailable", "element_disabled", "post_failed",
             "bad_command", "ax_focus_failed", "guide_mode": return String(code)
        default: return nil
        }
    }
    var failureText: String {
        switch failureCode {
        case "stale_target", "target_changed": return tr("画面或目标已变化，已跳过这一步", "Screen or target changed. Step skipped.")
        case "canvas_changed": return tr("无法确认原画布，已停止", "Stopped because the original canvas could not be confirmed.")
        case "no_frame_mapping": return tr("无法定位画面中的位置", "Could not locate the point on screen.")
        case "no_target_app", "open_not_found": return tr("未找到目标应用或窗口", "Could not find the target app or window.")
        case "off_target_app", "off_target_element": return tr("操作超出所选应用范围", "Action outside the selected app.")
        case "mode_unavailable": return tr("当前模式不能执行这一步", "Action unavailable in this mode.")
        case "guide_mode": return tr("仅提供指引，已拒绝操作。", "Instructions only. Action refused.")
        case "element_disabled", "ax_focus_failed": return tr("控件不可用或无法聚焦", "Control unavailable or could not be focused.")
        case "post_failed": return tr("未能提交操作，请先核对应用状态", "Could not post input. Check the app first.")
        case "bad_command": return tr("无法识别这一步操作", "Invalid action.")
        default: return tr("操作失败", "Action failed")
        }
    }
    var see: Double?, send: Double?, think: Double?, act: Double?, app: Double?, check: Double?
    var waitedMs: Double?  // confirmation wait inside Act
    var elapsedMs: Int?  // monotonic time from task activation to this receipt
    var frontAppCode: String?  // allowlisted app category only, never a window title
    var totalMs: Double { [see, send, think, act, app, check].compactMap { $0 }.reduce(0, +) }
}

struct TaskRecord: Identifiable, Codable, Equatable {
    /// A UUID the app assigns when it first sees the task. Older history.json
    /// records kept the brain's task id here; they still load.
    var id: String
    /// "<brain session>/<task id>": the brain numbers tasks from 1 in every
    /// session, so the raw task id is not unique. Nil in older records.
    var run: String?
    var title: String
    var state: String  // active | queued | done | stopped
    var started: Date
    var ended: Date?
    var mode: String
    var notes: [String] = []
    var steps: [Step] = []
    var stopReason: String?
    var questionWaitMs: Double?
    /// A one-off teaching request does not change the saved session mode.
    var guidanceOnly: Bool?
    /// A local result cannot be overwritten by a later list of server tasks.
    var localFileReceipt: Bool?
    var userStopped: Bool { state == "stopped" && ["user-input", "escape"].contains(stopReason ?? "") }
    static func recognizedStop(_ value: String?) -> String? {
        guard let value, ["user-input", "escape", "permission"].contains(value) else { return nil }
        return value
    }
    var isRehearsal: Bool { mode == InputMode.dryRun.rawValue }
    var resultNote: String {
        if state == "stopped" {
            if let reason = sessionEnd { return reason.note }
            switch stopReason {
            case "user-input": return tr("检测到你接管了键盘或鼠标，任务已停止。请核对最后一步。", "Stopped when you took over the keyboard or mouse. Check the last step.")
            case "escape": return tr("你已停止任务。已完成的操作仍保留。", "You stopped this task. Earlier actions are unchanged.")
            case "permission": return tr("缺少执行权限，任务已停止。", "Stopped because a permission was unavailable.")
            default: break
            }
        }
        if isRehearsal && state == "done" {
            return tr("仅演练，未实际执行。要执行请选后台或接管。", "Preview only. Select Background or Take over to act.")
        }
        if guidanceOnly == true && state == "done" {
            return tr("本次仅提供指引，未代你操作应用。", "Instructions only. No action was taken in the app.")
        }
        return notes.joined(separator: " ")
    }
    func caption(for step: Step) -> String {
        guard step.ok else { return step.failureText }
        guard isRehearsal || step.via == "dry-run" else { return step.text }
        if case .open(let name) = CommandParser.parse(step.line)?.command {
            return tr("模拟打开 \(name) · 未执行", "Would open \(name) · Preview")
        }
        return tr("仅演练 · 未执行", "Preview · No action")
    }
    var duration: Double { (ended ?? Date()).timeIntervalSince(started) }
    var landed: Bool { state == "done" }

    /// These two reasons are assigned locally. Never accept them, or a
    /// transport error containing addresses or other details, from task notes.
    enum SessionEnd: String {
        case disconnected = "connection-lost"
        case closed = "session-closed"

        var note: String {
            switch self {
            case .disconnected:
                return tr("连接中断，任务已停止。请核对最后一步，未自动重试。", "Connection lost. Task stopped. Check the last step before retrying.")
            case .closed:
                return tr("会话已关闭，任务已停止。请核对最后一步，未自动重试。", "Session closed. Task stopped. Check the last step before retrying.")
            }
        }
    }
    var sessionEnd: SessionEnd? {
        guard state == "stopped", let stopReason else { return nil }
        return SessionEnd(rawValue: stopReason)
    }
}

/// A request waiting for the brain. A string literal is a typed request.
struct PendingText: Equatable, ExpressibleByStringLiteral {
    var text: String
    var replay = false
    var source: SourceDocument?
    init(text: String, replay: Bool = false, source: SourceDocument? = nil) {
        self.text = text
        self.replay = replay
        self.source = source
    }
    init(stringLiteral value: String) { self.init(text: value) }
}

/// History bookkeeping: brain events land on the record of their own run.
enum TaskBook {
    static func run(session: String?, task: String) -> String { "\(session ?? "")/\(task)" }

    /// Applies a task update; a task first seen gets a new record (fresh
    /// UUID, start time and mode) even when an older run had the same task id.
    static func update(_ t: TaskUpdated, session: String?, mode: String, in tasks: inout [TaskRecord], now: Date = Date()) {
        let key = run(session: session, task: t.task_id)
        if let i = tasks.firstIndex(where: { $0.run == key }) {
            guard tasks[i].localFileReceipt == nil, tasks[i].sessionEnd == nil else { return }
            tasks[i].state = t.state
            tasks[i].stopReason = TaskRecord.recognizedStop(t.stop_reason)
            tasks[i].title = t.title
            if let n = t.notes { tasks[i].notes = n }
            if t.state == "done" || t.state == "stopped" { tasks[i].ended = tasks[i].ended ?? now }
        } else {
            let ended: Date? = t.state == "done" || t.state == "stopped" ? now : nil
            tasks.insert(TaskRecord(id: UUID().uuidString, run: key, title: t.title, state: t.state, started: now, ended: ended,
                                    mode: mode, notes: t.notes ?? [], stopReason: TaskRecord.recognizedStop(t.stop_reason)), at: 0)
        }
    }

    /// The active task of this session (never a stale record from history).
    static func activeIndex(session: String?, in tasks: [TaskRecord]) -> Int? {
        guard let session, !session.isEmpty else { return nil }
        let prefix = run(session: session, task: "")
        return tasks.firstIndex { $0.state == "active" && ($0.run?.hasPrefix(prefix) ?? false) }
    }

    /// Closing a socket can prevent its final task list from arriving. Finish
    /// only that session's outstanding rows and keep every existing receipt.
    static func endSession(_ session: String?, reason: TaskRecord.SessionEnd, source: SourceBinding?,
                           in tasks: inout [TaskRecord], now: Date = Date()) -> Bool {
        guard let session, !session.isEmpty else { return false }
        let prefix = run(session: session, task: "")
        var changed = false
        for i in tasks.indices where tasks[i].run?.hasPrefix(prefix) == true {
            guard tasks[i].state == "active" || tasks[i].state == "queued" else { continue }
            tasks[i].state = "stopped"
            tasks[i].ended = now
            tasks[i].stopReason = reason.rawValue
            if let source, source.session == session, let task = source.taskID,
               tasks[i].run == prefix + task, tasks[i].localFileReceipt == nil {
                tasks[i].localFileReceipt = false
            }
            changed = true
        }
        return changed
    }

    /// Records a finished command as a step of the active task, matching
    /// command ids within that record only.
    static func record(_ step: Step, session: String?, in tasks: inout [TaskRecord]) {
        guard let i = activeIndex(session: session, in: tasks) else { return }
        if let j = tasks[i].steps.firstIndex(where: { $0.id == step.id }) { tasks[i].steps[j] = step } else { tasks[i].steps.append(step) }
    }

    /// The step a clock report belongs to: command ids restart with each
    /// brain session, so only this session's records are searched.
    static func stepIndex(cmd: String, session: String?, in tasks: [TaskRecord]) -> (Int, Int)? {
        guard let session, !session.isEmpty else { return nil }
        let prefix = run(session: session, task: "")
        for i in tasks.indices where tasks[i].run?.hasPrefix(prefix) ?? false {
            if let j = tasks[i].steps.firstIndex(where: { $0.id == cmd }) { return (i, j) }
        }
        return nil
    }
}

enum ConnectionStatus: Equatable { case off, connecting, connected, unreachable(String) }

/// The brain uses Listening between tasks even when the client microphone is closed.
struct MenuBarActivity {
    let label: BuddyState
    let microphoneOpen: Bool

    var displayLabel: BuddyState {
        guard label == .idle || label == .listening else { return label }
        return microphoneOpen ? .listening : .idle
    }

    var isActive: Bool {
        microphoneOpen || label == .thinking || label == .working || label == .waiting
    }
}

/// App-wide state. Settings persist in UserDefaults, history in Application
/// Support, API keys in the Keychain (never in files).
final class AppState: ObservableObject {
    /// Where settings persist. `--self-test` swaps in a throwaway suite before
    /// `shared` is first touched, so a test never changes the user's settings.
    /// Only the app's entry points set it. Tests pass their own store to
    /// `init(store:)` instead: tests run in parallel, and one that swapped this
    /// global changed the settings another test's AppState read.
    static var store = UserDefaults.standard
    /// Where task memory lives; `--self-test` points it at its own folder.
    static var memoryDirectory = MemoryStore.defaultDirectory
    static let shared = AppState(memory: MemoryStore(directory: memoryDirectory))

    @Published var mode: InputMode {
        didSet {
            defaults.set(mode.rawValue, forKey: "mode")
            guard mode != oldValue else { return }
            // A request queued for a dry run must not later execute in a
            // different mode, even if the first socket does not yet exist.
            let cancelRequest = !pendingText.isEmpty || demo == .running
            let reconnectLive = live && (session != nil || cancelRequest)
            if cancelRequest {
                connectionAttempt = UUID()
                if status == .connecting { status = .off; brainNote = nil }
            }
            closeDesktopSession()
            stopSpecialTasks()
            awaitingTaskStart = false
            wordTarget = nil
            cancelLocalAction()
            cancelDictation()
            if cancelRequest {
                failPending(tr("模式已切换，原请求已取消。请核对后重新提交。", "Mode changed. Review and resubmit the cancelled request."))
            }
            // Live sends no request that would reconnect: without a new
            // session its open mic would stream to nothing.
            if reconnectLive { connect() }
        }
    }
    @Published var brainURL: String {
        didSet {
            if brainURL != oldValue { stopSpecialTasks() }
            defaults.set(brainURL, forKey: "brainURL")
        }
    }
    @Published var provider: String {
        didSet {
            if provider != oldValue { stopSpecialTasks() }
            defaults.set(provider, forKey: "provider")
        }
    }
    @Published var model: String {
        didSet {
            if model != oldValue { stopSpecialTasks() }
            defaults.set(model, forKey: "model")
        }
    }
    @Published var driveConsent: Bool { didSet { defaults.set(driveConsent, forKey: "driveConsent"); if !driveConsent && mode == .drive { mode = .background } } }
    /// Only an explicit choice in the new risk dialog opts in. Never inherit
    /// the old confirmRisky=false flag from an earlier build.
    @Published private(set) var confirmRisky = true
    var canChangeConfirmation: Bool {
        searchBoard == nil && laneBoard == nil && !listening && !transcribing && !live && overlay.model.confirm == nil &&
            !insertPending && session?.providingGuidance != true && pendingText.isEmpty && TaskBook.activeIndex(session: brainSession, in: tasks) == nil
            && demo != .running && !localBusy
    }
    /// Full authority: the user's explicit choice to never be asked during a
    /// task, messages included. Password fields, dangerous commands and Esc
    /// twice stay as they are. Off until the user accepts the risk dialog.
    @Published private(set) var fullAuthority = false
    @discardableResult
    func setFullAuthority(_ enabled: Bool, acknowledged: Bool = false) -> Bool {
        guard !enabled || (acknowledged && canChangeConfirmation) else { return false }
        guard fullAuthority != enabled else { return true }
        if !enabled && !canChangeConfirmation { stop() }
        fullAuthority = enabled
        defaults.set(enabled, forKey: "fullAuthorityV1")
        if session != nil || status == .connecting { connect() }
        return true
    }
    @discardableResult
    func setAutomaticActions(_ enabled: Bool, acknowledged: Bool = false) -> Bool {
        guard !enabled || (acknowledged && canChangeConfirmation) else { return false }
        guard confirmRisky == enabled else { return true }
        if !enabled && !canChangeConfirmation { stop() }
        confirmRisky = !enabled
        defaults.set(enabled, forKey: "automaticActionsAcknowledgedV1")
        if session != nil || status == .connecting { connect() }
        return true
    }
    @Published var localBusy = false
    @Published var localFeedback: String?
    @Published var lastDocument: URL?
    var localJob: Task<Void, Never>?
    /// Makes a document request that may run. nil: the real file and app
    /// work. Tests replace it so no file is written and no app is opened.
    var documentRunner: ((DocumentDraft) -> Void)?
    /// Runs a message under full authority. nil: the real app. Tests replace
    /// it so nothing is sent.
    var chatRunner: ((ChatDraft, Bool) -> Void)?
    var localTicket = UUID()
    var writingReview: UUID?
    var writingSent = false

    func cancelLocalAction() {
        guard localBusy else { return }
        localTicket = UUID()
        writingReview = nil
        writingSent = false
        localJob?.cancel()
        endLocal(tr("停止后续操作。已交给外部应用的操作请自行核对。", "Stopped. Check any requests already sent to other apps."), ok: false)
    }

    @Published var showFloatingBar = true {
        didSet {
            defaults.set(showFloatingBar, forKey: "showFloatingBar")
            overlay.model.statusInBar = showFloatingBar
            barChanged?()
        }
    }
    var barChanged: (() -> Void)?
    @Published var searchBoard: SearchBoard?
    var presentSearch: () -> Void = {}
    @Published var laneBoard: LaneBoard?
    var presentLanes: () -> Void = {}
    var laneActivityChanged: () -> Void = {}
    @Published var showLaneCursors = true {
        didSet {
            defaults.set(showLaneCursors, forKey: "showLaneCursors")
            overlay.model.showLaneCursors = showLaneCursors
        }
    }
    @Published var chatDraft: ChatDraft? {
        didSet {
            if oldValue?.recipient != chatDraft?.recipient || oldValue?.kind != chatDraft?.kind || oldValue?.channel != chatDraft?.channel {
                refreshSuggestions()
            }
            if oldValue != chatDraft { reviewVersion = UUID() }
        }
    }
    @Published var documentDraft: DocumentDraft? {
        didSet {
            if oldValue != documentDraft {
                reviewVersion = UUID()
                wordTarget = nil
            }
        }
    }
    @Published var wordTarget: WordTarget?
    @Published var nameSuggestions: [String] = []
    @Published var nameChosen = false
    @Published var writeLocked = false
    @Published var deliveryRequested = false
    @Published var workflowStatus: String?
    @Published var reviewInput: String?
    @Published var speechRetry = false
    var reviewVersion = UUID()
    var savedNames: [RecipientHint] = []
    var localStarted: ContinuousClock.Instant?
    @Published var localElapsedMS: Int?
    @Published var writeReadyMS: Int?
    var recognitionStarted: ContinuousClock.Instant?
    @Published var recognitionElapsedMS: Int?
    @Published var floatingNotice: FloatingNotice?
    var shortcutRecording: ((Bool) -> Void)?
    var canRegister: ((Shortcut) -> Bool)?
    @Published var recordingShortcut = false {
        didSet { if oldValue != recordingShortcut { shortcutRecording?(recordingShortcut) } }
    }
    func shortcutProblem(_ key: Shortcut, others: [Shortcut]) -> String? {
        if let c = ShortcutRules.conflict(key, others: others), c.blocking { return c.message }
        if SystemShortcuts.holds(key, symbolicHotKeys: Self.symbolicHotKeys, keyboardSources: Self.keyboardSources) {
            return SystemShortcuts.note(key)
        }
        if canRegister?(key) == false {
            return tr("这个组合已被占用，请换一组。原快捷键已保留。", "Shortcut in use. Your previous shortcut is unchanged.")
        }
        return nil
    }
    @Published var countdown: Int {
        didSet {
            let clamped = min(10, max(1, countdown))
            if clamped != countdown {
                countdown = clamped
                return
            }
            defaults.set(countdown, forKey: "countdown")
            session?.confirmCountdown = Double(countdown)
        }
    }
    @Published var showBuddy: Bool { didSet { defaults.set(showBuddy, forKey: "showBuddy"); overlay.model.visible = showBuddy } }
    @Published var speed: Double { didSet { defaults.set(speed, forKey: "speed") } }
    @Published var letModelSeeFreefall: Bool { didSet { defaults.set(letModelSeeFreefall, forKey: "seeFreefall") } }
    /// Drawings (Settings > General): the model may draw on screen, sees its
    /// own drawings in the frames (on by default, so it can check them), and
    /// the companion glides at this speed.
    @Published var drawingOn: Bool {
        didSet { defaults.set(drawingOn, forKey: "drawingOn"); overlay.drawing.store.setPaused(!drawingOn) }
    }
    @Published var drawingsVisible: Bool {
        didSet {
            defaults.set(drawingsVisible, forKey: "drawingsVisible")
            overlay.drawing.setVisibleToModel(drawingsVisible)
            captureChanged(oldValue != drawingsVisible)
        }
    }
    @Published var cursorSpeed: Theme.Buddy.Speed {
        didSet { defaults.set(cursorSpeed.rawValue, forKey: "cursorSpeed"); Theme.Buddy.speed = cursorSpeed }
    }
    @Published var onboarded: Bool { didSet { defaults.set(onboarded, forKey: "onboarded") } }
    /// `screen` (default): the whole display goes to the model. `app`: Private
    /// mode, only `privateApp`'s windows.
    @Published var captureMode: CaptureMode { didSet { defaults.set(captureMode.rawValue, forKey: "captureMode"); captureChanged(oldValue != captureMode) } }
    @Published var privateApp: String { didSet { defaults.set(privateApp, forKey: "privateApp"); captureChanged(oldValue != privateApp && captureMode == .app) } }
    /// Pause ScreenCaptureKit while idle; start automatically when a task or Live runs.
    @Published var captureOnDemand: Bool { didSet { defaults.set(captureOnDemand, forKey: "captureOnDemand"); captureChanged(oldValue != captureOnDemand) } }
    /// The companies the user accepted in the disclosure (what Freefall
    /// sends, and to whom). Stored as a set, so turning Live on or switching
    /// the model to a company not in it asks again before any frame or audio
    /// goes there.
    @Published var consent: Disclosure.Consent {
        didSet {
            if consent != oldValue { stopSpecialTasks() }
            defaults.set(consent.stored, forKey: "disclosureRecipients")
        }
    }
    /// Live was asked for, but its company is not accepted yet: the
    /// disclosure names it, and accepting turns Live on.
    @Published var wantsLive = false
    /// Who receives data right now (with the Live model while Live is on or asked for).
    var shownRecipients: [String] { recipients(includeLive: live || wantsLive) }
    /// Accepted, and the acceptance covers everyone who would receive data now.
    /// No frame is sent before this (connect() waits for it).
    var disclosureAccepted: Bool { consent.covers(shownRecipients) }
    /// Set when something wanted to connect before the disclosure was accepted.
    @Published var needsDisclosure = false
    /// Shows the disclosure window (set by the app delegate).
    var showDisclosure: () -> Void = {}

    @Published var autoStartBrain: Bool { didSet { defaults.set(autoStartBrain, forKey: "autoStartBrain") } }
    /// Settings > Startup: check GitHub for a signed newer release once a day.
    /// Off by default: until it is on, or the user clicks "Check for Updates...",
    /// Freefall makes no update request. It only tells; it never downloads by itself.
    @Published var updateDaily: Bool { didSet { defaults.set(updateDaily, forKey: "updateDailyCheck") } }
    /// Set by the update controller: one line in the popover when the daily check found a release.
    @Published var updateNote: String?
    /// Told after each brain start (updates: two failures in a row offer the previous version).
    var brainHealth: (Bool) -> Void = { _ in }
    /// The popover's "Download…" on the update note (set by the app delegate).
    var openUpdate: () -> Void = {}
    /// "Voice stays on this Mac": speech-to-text on a local Whisper server (README: Voice that stays on your Mac).
    @Published var voiceLocal: Bool { didSet { defaults.set(voiceLocal, forKey: "voiceLocal") } }
    /// Spoken language, ISO 639-1 ("" = detect).
    @Published var voiceLanguage: String { didSet { defaults.set(voiceLanguage, forKey: "voiceLanguage") } }
    /// How much pointer motion counts as "you took control" in Drive and Dry-run.
    @Published var pointerTolerance: PointerTolerance {
        didSet {
            defaults.set(pointerTolerance.rawValue, forKey: "pointerTolerance")
            if pointerTolerance != oldValue, session != nil { connect() }  // the input tap reads it at session start
        }
    }

    // Spoken replies (Settings > Voice). Applied to the next session.
    @Published var voiceOn: Bool { didSet { defaults.set(voiceOn, forKey: "voiceOn"); speechChanged() } }
    @Published var voiceEngine: SpeechSettings.Engine { didSet { defaults.set(voiceEngine.rawValue, forKey: "voiceEngine"); speechChanged() } }
    @Published var voiceName: String { didSet { defaults.set(voiceName, forKey: "voiceName"); speechChanged() } }
    @Published var voiceRate: Double { didSet { defaults.set(voiceRate, forKey: "voiceRate"); speechChanged() } }

    /// The Live model's voice plays only with Speak replies on (opt-in, off by
    /// default) and never in a quiet session.
    var liveVoice: Bool { voiceOn && !quietSessions }

    var speechSettings: SpeechSettings {
        SpeechSettings(enabled: voiceOn, engine: voiceEngine, voice: voiceName.isEmpty ? nil : voiceName, rate: voiceRate)
    }

    /// The running session keeps its engine; swap it for the new settings.
    func speechChanged() {
        session?.speakLive = liveVoice
        session?.setSpeech(speechSettings, key: { KeychainStore.read(account: "OPENAI_API_KEY") })
    }

    /// "Play a test reply" (onboarding and Settings > Voice): one fixed line in
    /// the picked voice. No microphone, no brain. The cloud voice sends only
    /// this line to OpenAI, and only with its key saved; otherwise it plays on this Mac.
    static var testReplyText: String { tr("你好，我是 Skydiving。按住说话键，告诉我你想做什么。", "Hi, I'm Skydiving. Hold the talk keys and tell me what to do.") }
    var testVoice: SpeechEngine?

    func playTestReply(_ text: String = AppState.testReplyText) {
        testVoice?.stop()
        var s = speechSettings
        s.enabled = true
        testVoice = Speech.make(s, openAIKey: { KeychainStore.read(account: "OPENAI_API_KEY") })
        testVoice?.speak(text)
    }

    /// Opens onboarding again (Settings > General). Set by the app delegate.
    var runOnboarding: () -> Void = {}

    /// Shortcuts, microphone and memory (one JSON value in UserDefaults).
    @Published var companion: CompanionSettings {
        didSet {
            companion.save(to: defaults)
            if companion.talk != oldValue.talk || companion.stop != oldValue.stop || companion.open != oldValue.open {
                if !recordingShortcut { shortcutsChanged?() }
            }
            if companion.memoryEnabled != oldValue.memoryEnabled { sendMemory() }
        }
    }
    /// Set by the app delegate: re-register the global shortcuts.
    var shortcutsChanged: (() -> Void)?
    /// A shortcut another app or macOS already holds, in plain words.
    @Published var shortcutNote: String?
    /// Why the open shortcut does not work on this Mac (set when shortcuts
    /// are registered); nil when it works. Settings and onboarding show it.
    @Published var openShortcutNote: String?
    /// The open shortcut, only when it works on this Mac.
    var workingOpenShortcut: Shortcut? { openShortcutNote == nil ? companion.open : nil }
    /// Set on the launch where a saved ⌃Space was changed to ⌃⇧Space.
    @Published var talkMovedNote: String?
    /// The latest answer Freefall gave in words (Copy / Insert).
    @Published var answer: String?
    @Published var answerNote: String?
    let memory: MemoryStore
    let loginItem: LaunchAtLogin
    let microphones: AudioInputListing
    var pasteboard: PasteboardWriting = SystemPasteboard()

    @Published var status: ConnectionStatus = .off
    @Published var label: BuddyState = .idle
    @Published var tasks: [TaskRecord] = []
    @Published var draft = ""
    @Published var pendingCorrection: String?
    @Published var steeringReview: SteeringReview?
    @Published private(set) var question: TaskQuestion?
    private(set) var questionStarted: Date?
    var questionChanged: (() -> Void)?
    @Published var heldCorrection: String?
    var dictationIsCorrection = false
    var awaitingTaskStart = false
    /// A lost connection cannot carry a correction into a new socket. Keep
    /// no request text or ticket here, just the need for a complete request.
    private var lostTaskContext = false
    @Published var listening = false
    @Published var transcribing = false
    @Published var speechCaption: SpeechCaption? {
        didSet { captionChanged?() }
    }
    var captionChanged: (() -> Void)?
    var liveTranscript: String { speechCaption?.text ?? "" }
    var transcriptIsFinal: Bool { speechCaption?.isFinal == true }
    /// A final transcript waiting for the user, not one about to be sent.
    var transcriptAwaitsReview: Bool { transcriptIsFinal && speechCaption?.requiresReview == true }
    var releaseLabel: String { reviewSpeech ? tr("松开核对", "Release to review") : tr("松开发送", "Release to send") }
    var streamedSpeech: Task<String, Error>?
    var captionPointer: ClientState.Point?
    /// Off by default: the final text is shown briefly, then sent. Esc or
    /// Cancel stops it. Similar names and corrections are always held.
    var autoSendDelayMS: Int = 350
    @Published var reviewSpeech = false {
        didSet {
            defaults.set(reviewSpeech, forKey: "reviewSpeech")
            if oldValue != reviewSpeech { cancelDictation() }
        }
    }
    @Published var voiceFeedback: String?
    @Published var macMandarin: Bool {
        didSet {
            guard oldValue != macMandarin else { return }
            defaults.set(macMandarin, forKey: "macMandarin")
            cancelDictation()
            if macMandarin && live { endLive(notify: true) }
        }
    }
    /// Choosing Chinese during setup should work on the very first press.
    /// Never switch an explicit engine or send audio to the cloud on a UI change.
    func adoptMandarinIfNeeded() {
        guard Lang.isChinese, defaults.object(forKey: "macMandarin") == nil,
              voiceLanguage.isEmpty, !voiceLocal, speechModel.isEmpty, !live else { return }
        macMandarin = true
    }

    var talkTrigger: TalkTrigger = .shortcut
    var activeClip: VoiceClip?
    var dictationID: UUID?
    var dictationPointer: ClientState.Point?
    var speechTimeout: Task<Void, Never>?
    var recognition: Task<Void, Never>?
    @Published var speechVocabulary = "" {
        didSet {
            defaults.set(speechVocabulary, forKey: "localSpeechVocabulary")
            savedNames = RecipientHint.parse(speechVocabulary)
            refreshSuggestions()
        }
    }
    var vocabulary: [String] { savedNames.map(\.name) }
    var recognizeMandarin: ((Data) async throws -> String)?
    var startMicrophone: (() throws -> Void)?
    var stopMicrophone: (() -> Void)?
    var micPermission: () -> AVAuthorizationStatus = { MicStreamer.permission }
    @Published var live = false
    @Published var liveDetail: String?
    /// The model that transcribes on this Mac (LocalSpeechModel id); "" = in the cloud.
    @Published var speechModel: String {
        didSet {
            guard speechModel != oldValue else { return }
            defaults.set(speechModel, forKey: "speechModel")
            if !speechModel.isEmpty && live { endLive(notify: true) }
            brainSettingsChanged()
        }
    }
    @Published var liveProvider: String { didSet { defaults.set(liveProvider, forKey: "liveProvider") } }
    /// One line about the brain: who runs it, or what went wrong, in plain words.
    @Published var brainNote: String?
    /// "Use my ChatGPT plan": is the user's Codex CLI there and signed in (category only).
    @Published var planLoginRunning = false
    var planProcess: Process?
    @Published var chatgptSignIn: ChatGPTPlan.SignIn = .unchecked
    /// The first-run dry run: nil = not run, else what happened.
    @Published var demo: DemoState = .idle

    enum DemoState: Equatable { case idle, running, done(planned: Int, said: String), failed(String) }

    let defaults: UserDefaults
    let history: HistoryStore.Access
    /// Disclosure checks need the current recipient list, including during
    /// legacy consent migration. Fixtures supply their own by-value inputs.
    private let keyExists: (String) -> Bool
    private let localEndpoint: () -> String?
    let overlay = OverlayController()
    let brain = BrainProcess()
    /// Keychain read for the brain we start; `--self-test` reads nothing.
    var brainKeys: ([String]) -> [String: String] = { KeychainStore.keys(for: $0) }
    /// Is a key saved for this account (existence only); `--shot` answers without the Keychain.
    var keyIsSaved: (String) -> Bool = { AppState.keyPresence.has($0) }
    /// Remembered for a few seconds: the popover's model card asks on every redraw.
    static let keyPresence = KeyPresence(lookup: { KeychainStore.has(account: $0) })
    /// `--self-test` sessions: no screen capture (plain gray frames instead),
    /// no input tap, no Drop flight and no voice, so its dry run asks for no
    /// permission, records nothing, draws nothing on screen and stays silent.
    var quietSessions = false
    var pendingText: [PendingText] = []
    var sourceBinding: SourceBinding?
    var forcedMode: InputMode?
    var session: ClientSession?
    let mic = MicStreamer()
    var audioSeq: UInt32 = 0
    var confirmStarted: [String: Date] = [:]
    /// The brain session task and command ids belong to (set on connect).
    var brainSession: String?

    /// `store`: where settings persist (default: `AppState.store`, read once here).
    init(store: UserDefaults = AppState.store, memory: MemoryStore = MemoryStore(),
         loginItem: LaunchAtLogin = LaunchAtLogin(), microphones: AudioInputListing = CoreAudioInputs(),
         history: HistoryStore.Access = .disk,
         keyExists: @escaping (String) -> Bool = { KeychainStore.has(account: $0) },
         localEndpoint: @escaping () -> String? = AppState.configuredLocalEndpoint) {
        self.defaults = store
        self.history = history
        self.keyExists = keyExists
        self.localEndpoint = localEndpoint
        self.memory = memory
        self.loginItem = loginItem
        self.microphones = microphones
        let d = store
        showFloatingBar = d.object(forKey: "showFloatingBar") as? Bool ?? true
        confirmRisky = d.bool(forKey: "automaticActionsAcknowledgedV1") == false
        fullAuthority = d.bool(forKey: "fullAuthorityV1")
        // Not ⌃Space on a Mac where macOS switches the input source on it: the
        // default, and a saved ⌃Space once (the popover says so). Sample and
        // self-test settings keep the plain default.
        var talkMoved = false
        if d === UserDefaults.standard {
            let loaded = CompanionSettings.load(from: d, symbolicHotKeys: AppState.symbolicHotKeys,
                                                keyboardSources: AppState.keyboardSources)
            companion = loaded.settings
            talkMoved = loaded.moved
        } else {
            companion = CompanionSettings.load(from: d)
        }
        mode = InputMode(rawValue: d.string(forKey: "mode") ?? "") ?? .background
        brainURL = d.string(forKey: "brainURL") ?? Freefall.defaultBrainURL
        provider = d.string(forKey: "provider") ?? "OpenAI"
        model = d.string(forKey: "model") ?? "gpt-6-luna"
        driveConsent = d.bool(forKey: "driveConsent")
        let storedCountdown = d.object(forKey: "countdown") as? Int ?? 3
        countdown = min(10, max(1, storedCountdown))
        showBuddy = d.object(forKey: "showBuddy") as? Bool ?? true
        showLaneCursors = d.object(forKey: "showLaneCursors") as? Bool ?? true
        speed = d.object(forKey: "speed") as? Double ?? 0.5
        letModelSeeFreefall = d.bool(forKey: "seeFreefall")
        drawingOn = d.object(forKey: "drawingOn") as? Bool ?? true
        drawingsVisible = d.object(forKey: "drawingsVisible") as? Bool ?? true
        cursorSpeed = Theme.Buddy.Speed(rawValue: d.string(forKey: "cursorSpeed") ?? "") ?? .normal
        onboarded = d.bool(forKey: "onboarded")
        captureMode = CaptureMode(rawValue: d.string(forKey: "captureMode") ?? "") ?? .defaultMode
        privateApp = d.string(forKey: "privateApp") ?? ""
        captureOnDemand = d.object(forKey: "captureOnDemand") as? Bool ?? true
        consent = Disclosure.Consent()
        speechModel = LocalSpeechModel.named(d.string(forKey: "speechModel"))?.id ?? ""
        liveProvider = LiveProviders.forApp(d.string(forKey: "liveProvider"))
        autoStartBrain = d.object(forKey: "autoStartBrain") as? Bool ?? true
        updateDaily = d.bool(forKey: "updateDailyCheck")  // off unless turned on
        voiceLocal = d.bool(forKey: "voiceLocal")
        voiceLanguage = d.string(forKey: "voiceLanguage") ?? ""
        // Preserve deliberately configured local engines. Otherwise prefer the
        // Mac's Mandarin recognizer for spoken Chinese, independently of later UI changes.
        reviewSpeech = d.object(forKey: "reviewSpeech") as? Bool ?? false
        let savedVocabulary = d.string(forKey: "localSpeechVocabulary") ?? ""
        speechVocabulary = savedVocabulary
        savedNames = RecipientHint.parse(savedVocabulary)
        let spoken = d.string(forKey: "voiceLanguage") ?? ""
        let preferChinese = spoken == "zh" || (spoken.isEmpty && Lang.isChinese)
        macMandarin = d.object(forKey: "macMandarin") as? Bool
            ?? (preferChinese && !d.bool(forKey: "voiceLocal") && (d.string(forKey: "speechModel") ?? "").isEmpty)
        // Answers are written on screen; speaking them is opt-in (off until turned on).
        voiceOn = d.object(forKey: "voiceOn") as? Bool ?? false
        voiceEngine = SpeechSettings.Engine(rawValue: d.string(forKey: "voiceEngine") ?? "") ?? .system  // cloud is opt-in
        voiceName = d.string(forKey: "voiceName") ?? ""
        voiceRate = d.object(forKey: "voiceRate") as? Double ?? 0.5
        pointerTolerance = PointerTolerance(rawValue: d.string(forKey: "pointerTolerance") ?? "") ?? .standard
        tasks = history.load()
        // Before the set existed a plain flag was stored. An old `true`
        // counts as accepted for the current recipients (Live off): turning
        // Live on, or a new company, asks again.
        consent = Disclosure.Consent.load(stored: d.stringArray(forKey: "disclosureRecipients"),
                                          legacyAccepted: d.bool(forKey: "disclosureAccepted"),
                                          legacyRecipients: { self.recipients(includeLive: false) })
        if d.object(forKey: "disclosureAccepted") != nil {
            d.set(consent.stored, forKey: "disclosureRecipients")
            d.removeObject(forKey: "disclosureAccepted")
        }
        if talkMoved { talkMovedNote = SystemShortcuts.movedNote() }
        Theme.Buddy.speed = cursorSpeed  // didSet does not run in init
        overlay.drawing.setVisibleToModel(drawingsVisible)
        // An old followCursor preference must never restore the idle overlay.
        overlay.model.automaticCursor = true
        overlay.model.followPointer = false
        overlay.model.visible = showBuddy
        overlay.model.showLaneCursors = showLaneCursors
        overlay.model.statusInBar = showFloatingBar
        overlay.model.onFeedback = { [weak self] state, text in
            guard let self else { return }
            switch state {
            case .error: self.floatingNotice = .failure(text)
            case .done where self.floatingNotice == nil:
                self.floatingNotice = .completed(text)
            case .idle:
                if case .completed = self.floatingNotice { self.floatingNotice = nil }
            case .listening, .thinking, .working:
                if case .reply = self.floatingNotice { break }
                self.floatingNotice = nil
            default: break
            }
        }
        if !drawingOn { overlay.drawing.store.setPaused(true) }
    }

    /// macOS's own shortcut table and enabled keyboards (read-only preferences).
    static var symbolicHotKeys: [String: Any]? {
        UserDefaults(suiteName: "com.apple.symbolichotkeys")?.dictionary(forKey: "AppleSymbolicHotKeys")
    }
    static var keyboardSources: Int {
        SystemShortcuts.keyboardSources(
            UserDefaults(suiteName: "com.apple.HIToolbox")?.array(forKey: "AppleEnabledInputSources") as? [[String: Any]])
    }

    var providerSpec: String { BrainLaunch.spec(provider: provider, model: model) }

    /// Voice flags for the brain we start (a brain someone else runs keeps its own).
    /// The voice is set to stay on this Mac: the Whisper server or a speech
    /// model downloaded in Settings > Voice. Live, which streams the mic, stays off.
    var voiceKeptLocal: Bool { macMandarin || voiceLocal || !speechModel.isEmpty }
    var brainArguments: [String] {
        BrainLaunch.Voice(local: voiceLocal, language: voiceLanguage, model: speechModel).serveArguments
    }

    /// What the connected brain says about its speech-to-text
    /// (`session.created.voice_local`); nil before it says so or for an older brain.
    @Published var brainReportsVoiceLocal: Bool?

    /// Mandarin never sends audio. For the server engines, trust only what
    /// the connected server actually reports, never just a stored preference.
    var voiceStaysLocal: Bool { macMandarin || BrainLaunch.Voice.staysLocal(brainReported: brainReportsVoiceLocal) }

    /// "Voice stays on this Mac" turned on or off: Live streams the microphone
    /// to its model, so turning it on ends Live; then restart our brain.
    func setVoiceLocal(_ on: Bool) {
        voiceLocal = on
        if on && live { endLive(notify: true) }
        brainSettingsChanged()
    }

    // MARK: - What leaves the Mac

    /// Who receives data: the model's company, the Live model's (only while
    /// Live is on), and OpenAI when its key is saved (speech-to-text and the
    /// safety check).
    func recipients(includeLive: Bool) -> [String] {
        Disclosure.recipients(provider: provider, model: model, liveProvider: includeLive ? LiveProviders.forApp(liveProvider) : nil,
                              openAIKey: keyExists("OPENAI_API_KEY"), localBaseURL: localBaseURL,
                              voiceLocal: voiceStaysLocal)
    }

    /// Where the Local (Ollama) model runs, as the brain will read it.
    var localBaseURL: String? { localEndpoint() }

    private static func configuredLocalEndpoint() -> String? {
        let config = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/freefall/config.toml")
        return Disclosure.ollamaBaseURL(env: ProcessInfo.processInfo.environment,
                                        configText: try? String(contentsOf: config, encoding: .utf8))
    }

    /// Who receives per-app notes (the planner only), named like the disclosure.
    var notesRecipient: String? {
        Disclosure.notesRecipient(provider: provider, model: model, localBaseURL: localBaseURL)
    }

    var disclosureText: String {
        Disclosure.firstRun(recipients: shownRecipients, voiceLocal: voiceStaysLocal, memoryOn: companion.memoryEnabled)
    }

    /// The app Private mode shares, nil when none is picked.
    var sharedApp: String? { privateApp.isEmpty ? nil : privateApp }

    var menuBarActivity: MenuBarActivity {
        MenuBarActivity(label: (searchBoard?.busy == true || laneBoard?.busy == true) ? .working : (status == .connected ? label : .idle),
                        microphoneOpen: listening || live)
    }

    /// The streaming indicator line, while connected.
    var sendingText: String {
        Disclosure.indicator(capture: captureMode, targetApp: sharedApp, recipients: recipients(includeLive: live),
                             active: menuBarActivity.isActive, voiceLocal: voiceStaysLocal)
    }

    /// Apps Private mode can share: running apps with a Dock icon, not Freefall.
    static func shareableApps() -> [String] {
        let own = ProcessInfo.processInfo.processIdentifier
        let names = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != own }
            .compactMap(\.localizedName)
        return Array(Set(names)).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// A capture change takes effect on a fresh session.
    func captureChanged(_ changed: Bool) {
        guard changed else { return }
        stopSpecialTasks()
        wordTarget = nil
        cancelLocalAction()
        guard session != nil else { return }
        connect()
    }

    func acceptDisclosure() {
        let wanted = needsDisclosure  // something tried to connect before
        let liveWanted = wantsLive
        consent.accept(shownRecipients)
        needsDisclosure = false
        wantsLive = false
        if searchBoard != nil { presentSearch(); return }
        if laneBoard != nil { presentLanes(); return }
        if liveWanted {
            setLive(true)  // connects too when needed
        } else if wanted || !pendingText.isEmpty || demo == .running {
            connect()
        }
    }

    /// Shown under the disclosure when it comes back: the companies added
    /// since the user last agreed (nil on the first run).
    var disclosureNewLine: String? {
        consent.accepted == nil ? nil : Disclosure.newRecipientsLine(consent.unaccepted(shownRecipients))
    }

    var menuBarTitle: String {
        Disclosure.menuBarTitle(capture: captureMode, targetApp: sharedApp, recipients: recipients(includeLive: live),
                                active: menuBarActivity.isActive)
    }

    /// What the session gets: Demo forces dry run whatever the mode switch says.
    var effectiveMode: InputMode {
        BrainLaunch.effectiveMode(requested: forcedMode ?? mode, provider: provider, driveConsent: driveConsent)
    }

    /// Keychain accounts handed to the brain we start, as environment variables
    /// of that process only: the selected provider's, the Live model's, and
    /// OpenAI's (speech-to-text, safety checker). Read only for our own brain.
    var keyAccountsForBrain: [String] {
        BrainLaunch.brainKeyAccounts(provider: provider, liveProvider: LiveProviders.forApp(liveProvider))
    }

    /// What to say when the app uses a brain it did not start.
    var externalBrainNote: String {
        let account = BrainLaunch.provider(named: provider).keyAccount
        return BrainLaunch.externalBrainNote(brainURL: brainURL, provider: provider,
                                             keySaved: account.map(keyExists) ?? false)
    }

    /// Plain-words check before a real run: does the picked provider have a key?
    var missingKey: String? {
        let p = BrainLaunch.provider(named: provider)
        guard let account = p.keyAccount, !keyExists(account) else { return nil }
        return tr("\(p.name) 需要密钥。请在“设置”的“模型”页填写。", "\(p.name) needs a key. Paste it in Settings > Models.")
    }

    var current: TaskRecord? { tasks.first { $0.state == "active" } }
    var recent: [TaskRecord] { Array(tasks.filter { $0.state != "active" }.prefix(3)) }

    // MARK: - Session

    private var connectionAttempt = UUID()

    func stopSpecialTasks() {
        sourceBinding = nil
        laneBoard?.stopAll()
        searchBoard?.cancel()
    }

    func openSearch(_ intent: SearchIntent = .init()) {
        if searchBoard != nil { presentSearch(); return }
        guard canOpenSearch else {
            let why = tr("请先结束当前任务，再核对公开检索。", "Finish the current task before reviewing a public search.")
            floatingNotice = .failure(why)
            voiceFeedback = why
            return
        }
        let board = SearchBoard(intent, resumeSession: session != nil || status == .connecting)
        suspendDesktopSession()
        searchBoard = board
        board.changed = { [weak self, weak board] in
            guard let self, self.searchBoard === board else { return }
            self.objectWillChange.send()
            self.laneActivityChanged()
        }
        presentSearch()
    }

    /// Wipe the ordinary connection before showing any parallel goals.
    /// Its capture preferences, history and physical inputs stay separate.
    func openLanes(goals: [String] = []) {
        if searchBoard != nil { presentSearch(); return }
        if laneBoard != nil { presentLanes(); return }
        guard canOpenLanes else {
            let reason = tr("请先结束当前任务，选择后台模式和非演示模型。", "Finish the current task and select Background with a non-demo model.")
            floatingNotice = .failure(reason)
            voiceFeedback = reason
            return
        }
        suspendDesktopSession()
        let board = LaneBoard(goals: goals)
        laneBoard = board
        board.changed = { [weak self, weak board] in
            guard let self, self.laneBoard === board else { return }
            self.objectWillChange.send()
            self.laneActivityChanged()
        }
        presentLanes()
    }

    private func suspendDesktopSession() {
        connectionAttempt = UUID()
        closeDesktopSession()
        status = .off
        label = .idle
        floatingNotice = nil
        voiceFeedback = nil
        overlay.model.bubble = nil
        overlay.model.set(state: .idle)
        overlay.setVisibleToCapture(false)
    }

    /// A deliberate close (mode change, reconnect or quit) and a lost socket
    /// both retire its tasks. An ordinary Stop must still wait for the server's
    /// acknowledgement on the same session, particularly during a correction.
    func closeDesktopSession(_ reason: TaskRecord.SessionEnd = .closed, now: Date = Date()) {
        guard let current = session else { return }
        let pending = awaitingTaskStart || current.busy || question != nil || insertPending || overlay.model.confirm != nil
        // Attribute the wait to the original run before discarding its ID.
        updateQuestion(nil, now: now)
        let ended = TaskBook.endSession(brainSession, reason: reason, source: sourceBinding, in: &tasks, now: now)
        if reason == .disconnected && (pending || ended) { lostTaskContext = true }
        current.close()
        session = nil
        brainSession = nil
        brainReportsVoiceLocal = nil
        status = .off
        label = .idle
        awaitingTaskStart = false
        workflowStatus = nil
        sourceBinding = nil
        confirmStarted.removeAll()
        cancelInsert()
        if !macMandarin { cancelDictation(notify: false) }
        if writingSent { writingUnavailable() }
        if ended { history.save(tasks) }
        // Local recordings and independent document/chat writes do not belong
        // to the socket. Keep their status and any previously claimed write.
        guard !localBusy, !listening, !transcribing else { return }
        if ended || pending {
            overlay.model.showError(reason.note)
        } else if [.thinking, .working, .waiting, .listening].contains(overlay.model.state) {
            overlay.model.set(state: .idle)
        }
    }

    /// Start the local brain if needed (and allowed), then open the session.
    func connect() {
        guard searchBoard == nil, laneBoard == nil else { return }
        cancelDictation()
        let attempt = UUID()
        connectionAttempt = attempt
        closeDesktopSession()
        awaitingTaskStart = false
        brainReportsVoiceLocal = nil  // the next brain says for itself
        // Nothing is captured or sent before the user accepted the disclosure.
        guard disclosureAccepted else {
            status = .off
            needsDisclosure = true
            showDisclosure()
            return
        }
        guard let url = BrainLaunch.sessionURL(brainURL) else {
            let why = tr("请在“设置”的“模型”页输入有效的 ws:// 或 wss:// 地址。", "Enter a valid ws:// or wss:// address in Settings > Brain.")
            status = .unreachable(why)
            brainNote = why
            failPending(why)
            endLiveWithoutSession()
            return
        }
        status = .connecting
        guard autoStartBrain, BrainLaunch.localEndpoint(url.absoluteString) != nil else {
            brainNote = brain.running ? nil : externalBrainNote  // keys are never pushed to a brain we did not start
            openSession(at: url)
            return
        }
        brainNote = brain.running ? nil : tr("正在启动模型服务", "Starting the brain")
        ensureBrain(url.absoluteString) { [weak self] outcome in
            // A newer connect() owns the session now; this completion is stale.
            guard let self, self.connectionAttempt == attempt else { return }
            if case .failed = outcome { self.brainHealth(false) } else if outcome == .started { self.brainHealth(true) }
            switch outcome {
            case .started:
                self.brainNote = nil
                self.openSession(at: url)
            case .alreadyRunning:
                self.brainNote = self.brain.running ? nil : self.externalBrainNote
                self.openSession(at: url)
            case .failed(let why):
                self.brainNote = why
                self.status = .unreachable(why)
                self.failPending(why)
                self.endLiveWithoutSession()
            }
        }
    }

    /// Starts the brain we own (or finds one running), then calls `done` on
    /// the main queue; replaced in tests so no real brain starts.
    lazy var ensureBrain: (String, @escaping (BrainProcess.Outcome) -> Void) -> Void = { [unowned self] url, done in
        let accounts = self.keyAccountsForBrain
        let read = self.brainKeys
        self.brain.ensure(brainURL: url, providerSpec: self.providerSpec, arguments: self.brainArguments,
                          keys: { read(accounts) }, done: done)
    }

    /// No session can open (the brain did not start, for example after a
    /// mode change reconnected Live): Live turns off and closes the mic
    /// instead of showing Listening with audio going nowhere.
    private func endLiveWithoutSession() {
        guard live else { return }
        endLive(notify: false)
        overlay.model.showError(tr("尚未连接模型服务，实时模式已关闭", "No brain to talk to: Live is off"))
    }

    /// A key or the model changed: restart the brain we started so it picks them up.
    func brainSettingsChanged() {
        stopSpecialTasks()
        cancelLocalAction()
        cancelDictation()
        switch BrainLaunch.settingsChange(brainRunning: brain.running, sessionOpen: session != nil) {
        case .nothing:
            return
        case .reconnect:
            connect()  // re-apply the effective mode (Demo = dry run)
        case .restart:
            // Retire the old socket before killing its service. An expected
            // close must not be mistaken for a failure of the new session.
            closeDesktopSession()
            let attempt = UUID()
            connectionAttempt = attempt
            status = .connecting
            DispatchQueue.global().async { [self] in
                brain.stop()
                DispatchQueue.main.async {
                    guard self.connectionAttempt == attempt else { return }
                    self.connect()
                }
            }
        }
    }

    /// Applies a provider or model change; replaced in tests to count calls.
    lazy var applyBrainSettings: () -> Void = { [unowned self] in self.brainSettingsChanged() }

    /// Onboarding's model cards. On Run onboarding again while connected, the
    /// running brain and session switch to the new model at once, so frames
    /// never keep going to the old company while the menu bar names the new
    /// one; on a first run nothing is connected yet and nothing else happens.
    /// ChatGPT plan restarts through `setUseChatGPTPlan`.
    func chooseModel(_ name: String) {
        if name == ChatGPTPlan.providerName { setUseChatGPTPlan(true); return }
        guard provider != name else { return }
        if name == "Demo" {
            useDemoModel()
        } else {
            provider = name
            model = BrainLaunch.provider(named: name).defaultModel
        }
        applyBrainSettings()
    }

    func failPending(_ why: String) {
        sourceBinding = nil
        writingUnavailable()
        if !pendingText.isEmpty && !transcribing && overlay.model.confirm == nil {
            overlay.model.showError(why)
        }
        pendingText.removeAll()
        if demo == .running {
            demo = .failed(why)
            forcedMode = nil  // the next session uses the mode the user picked
        }
    }

    func openSession(at url: URL) {
        guard searchBoard == nil, laneBoard == nil else { return }
        var cfg = SessionConfig()
        cfg.brainURL = url
        cfg.reviewDictation = true
        cfg.writingDrafts = true
        cfg.mode = effectiveMode
        cfg.driveConsent = driveConsent
        cfg.captureMode = captureMode
        cfg.targetApp = captureMode == .app ? sharedApp : nil  // Private mode: input and capture stay in that app
        cfg.confirmations = confirmRisky && !fullAuthority
        cfg.fullAuthority = fullAuthority
        cfg.confirmCountdown = Double(countdown)
        cfg.captureEnabled = disclosureAccepted
        cfg.captureOnDemand = captureOnDemand
        cfg.pointerTolerance = pointerTolerance
        cfg.capture.includeOwnWindows = letModelSeeFreefall
        overlay.setVisibleToCapture(letModelSeeFreefall)
        cfg.drawingsVisible = drawingsVisible
        overlay.drawing.setVisibleToModel(drawingsVisible)
        cfg.speakLive = liveVoice
        cfg.speech = speechSettings
        // Read only when the cloud voice is picked; it stays in this process.
        cfg.speechKey = { KeychainStore.read(account: "OPENAI_API_KEY") }
        if quietSessions {
            cfg.captureEnabled = false
            cfg.blankFrames = true
            cfg.inputTap = false
            cfg.flyToTargets = false
            cfg.speakLive = false
            cfg.speech = nil  // silent: no spoken `say`, no Keychain read for a cloud voice
            cfg.speechKey = { nil }
        }
        let s = ClientSession(config: cfg, overlay: overlay)
        bindSession(s)
        s.start()
    }

    /// Wire callbacks before starting the socket. A fixture can exercise this
    /// same path without opening a connection, input tap or capture stream.
    func bindSession(_ s: ClientSession) {
        closeDesktopSession()
        s.events.microphoneOpen = { [weak self] in self?.listening == true || self?.live == true }
        s.events.cancelDictation = { [weak self, weak s] notify in
            guard let self, let s, self.session === s else { return }
            self.cancelInsert()
            self.cancelLocalAction()
            self.cancelDictation(notify: notify)
            if notify { self.discardCorrection() }
        }
        observeSteering(s)
        s.events.connected = { [weak self, weak s] created in
            guard let self, let s, self.session === s else { return }
            self.status = .connected
            self.brainSession = created.session
            self.brainReportsVoiceLocal = created.voice_local
            self.rememberedTaskIDs.removeAll()
            self.sendMemory()  // before any queued request, so its plan gets it
            let queued = self.pendingText
            self.pendingText.removeAll()
            self.awaitingTaskStart = !queued.isEmpty
            queued.forEach { self.sendDesktopRequest($0, session: s) }
            self.sendWritingIfReady()
            // A reconnect keeps Live on, unless the voice now stays on this Mac.
            if self.live && !self.voiceKeptLocal && !self.voiceStaysLocal {
                s.startLive(provider: LiveProviders.forApp(self.liveProvider))
            } else if self.live {
                self.endLive(notify: false)
            }
        }
        s.events.disconnected = { [weak self, weak s] why in
            // A session we closed on purpose (reconnect, demo) reports late; ignore it.
            guard let self, let s, self.session === s else { return }
            self.closeDesktopSession(.disconnected)
            self.status = .unreachable(why)
            self.failPending(why)
            if self.live { self.endLive(notify: false) }
        }
        s.events.writing = { [weak self, weak s] result in
            guard let self, let s, self.session === s else { return }
            self.finishWriting(result)
        }
        s.events.dictation = { [weak self, weak s] result in
            guard let self, let s, self.session === s else { return }
            self.receiveDictation(result)
        }
        s.events.liveState = { [weak self, weak s] l in
            guard let self, let s, self.session === s else { return }
            self.liveDetail = l.error ?? l.provider.map { "\($0.split(separator: ":").last ?? "") · \(Int((l.fps ?? 1).rounded())) fps" }
            if !l.on && self.live { self.endLive(notify: false) }
        }
        s.events.say = { [weak self, weak s] text in
            guard let s, self?.session === s else { return }
            self?.demoSaid = text
            self?.showAnswer(text)
        }
        s.events.label = { [weak self, weak s] l in
            guard let self, let s, self.session === s else { return }
            self.label = BuddyState(label: l.label)
            if l.label == "Paused" {
                self.awaitingTaskStart = false
                self.cancelInsert()
            }
            if let phase = self.phaseLabel(l.detail) { self.workflowStatus = phase }
            if ["Listening", "Idle", "Paused"].contains(l.label) { self.workflowStatus = nil }
            if l.label == "Listening" && self.listening && self.overlay.model.confirm == nil {
                self.overlay.model.set(state: .listening, text: self.recordingHint)
            } else if l.label == "Listening" && self.transcribing && self.overlay.model.confirm == nil {
                self.overlay.model.set(state: .thinking, text: tr("正在识别普通话", "Transcribing Mandarin"))
            }
        }
        s.events.task = { [weak self, weak s] t in
            guard let s, self?.session === s else { return }
            self?.taskUpdated(t)
        }
        s.events.question = { [weak self, weak s] question in
            guard let self, let s, self.session === s else { return }
            self.updateQuestion(question)
        }
        s.events.commandDone = { [weak self, weak s] c, out in
            guard let self, let s, self.session === s else { return }
            if c.line.hasPrefix("type ") { self.insertFinished(ok: out.ok, dryRun: c.mode == InputMode.dryRun.rawValue) }
            self.commandDone(c, out)
        }
        s.events.error = { [weak self, weak s] e in
            guard let self, let s, self.session === s else { return }
            if e.code == "bad_event" { self.awaitingTaskStart = false }
            if ["audio", "audio_empty", "audio_busy"].contains(e.code) {
                if let clip = e.dictation_id {
                    guard self.finishRemoteDictation(clip) else { return }
                }
                let note = Self.audioError(e.message)
                self.voiceError(note)
            }
            if e.code == "insert" || e.code == "bad_event" { self.insertFinished(ok: false, dryRun: false) }
        }
        s.events.clock = { [weak self, weak s] c in
            guard let self, let s, self.session === s else { return }
            self.clock(c)
        }
        s.events.log = { NSLog("Skydiving: %@", $0) }
        status = .connecting
        session = s
    }

    /// A teaching request can narrow an acting session, never upgrade a
    /// preview or change the user's mode, target, sharing or authority.
    func wantsGuidance(_ text: String) -> Bool {
        forcedMode == nil && (effectiveMode == .background || effectiveMode == .drive) && GuideRequest.matches(text)
    }

    /// `replay`: History's "Replay in Dry-run". The title may have been written
    /// by the model or the Live model, so the brain starts it as a model task
    /// (origin "model") and it never becomes a remembered task or preference.
    func ask(_ text: String, replay: Bool = false, preserveDraft: Bool = false, pointer: ClientState.Point? = nil) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard question == nil else { questionChanged?(); return }
        guard !t.isEmpty, !localBusy, searchBoard == nil, laneBoard == nil else { return }
        let teaching = !replay && wantsGuidance(t)
        let interruptingSpeech = dictationIsCorrection
        if dictationID != nil { cancelDictation() }
        if !replay && forcedMode == nil && (!live || teaching) && !writeLocked &&
            (interruptingSpeech || pendingCorrection != nil || activeDesktopTask ||
             (!teaching && (lostTaskContext || !pendingText.isEmpty || session?.stopped == true) && Self.explicitCorrection(t))) {
            holdCorrection(t)
            if !preserveDraft { draft = "" }
            return
        }
        guard pendingCorrection == nil else { return }
        if writeLocked && hasDraft {
            draftProblem(tr("上次写入的结果尚未核实。请先检查目标应用，关闭原草稿后再下新指令。", "Check the previous write in the target app and dismiss that draft before a new request."))
            return
        }
        if !pendingText.isEmpty {
            // Never flush a queued action and an instruction-only request
            // together. A new no-action instruction supersedes unsent work.
            if teaching {
                pendingText.removeAll()
            } else if pendingText.contains(where: { wantsGuidance($0.text) }) {
                let why = tr("指引正在等待连接。请先停止或等指引结束再提交。", "Instructions are waiting for a connection. Stop or wait for them before submitting another request.")
                floatingNotice = .failure(why)
                voiceFeedback = why
                return
            }
        }
        if !replay { lostTaskContext = false }
        speechRetry = false
        if !preserveDraft { recognitionElapsedMS = nil }
        writeReadyMS = nil
        localElapsedMS = nil
        localFeedback = nil
        floatingNotice = nil
        lastDocument = nil
        if !preserveDraft { voiceFeedback = nil }
        // Searches still use the real browser, never the optional search
        // panel. A specific request for a cited new file can finish locally.
        let lanes = !teaching && !replay && forcedMode == nil && !live && effectiveMode == .background ? LanePlan.allocation(t) : nil
        if let goals = lanes {
            openLanes(goals: goals)
            if laneBoard != nil, !preserveDraft { draft = "" }
            return
        }
        let source = !teaching && !replay && sourceRouteAvailable ? SourceDocument.parse(t) : nil
        if !teaching && source == nil && !replay && forcedMode == nil && routeDraft(t) {
            reviewInput = preserveDraft ? t : nil
            if !preserveDraft { draft = "" }
            // Word, TXT and Notes requests run at once; composed text is
            // written as soon as it is drafted (finishWriting).
            if documentDraft?.instruction != nil { startWriting() } else { writeDocumentDirectly() }
            // Without full authority even a literal delivery request only
            // prepares the review: the button binds the recipient and body.
            if fullAuthority { runChatDirectly() }
            if !fullAuthority, let chatDraft, matchesDirectDelivery(chatDraft, input: t) {
                localFeedback = tr("请核对对象和正文，再点「确认并发送」。", "Review the recipient and text, then choose Confirm and send.")
            }
            return
        }
        discardDraft()
        let request = PendingText(text: t, replay: replay, source: source)
        if let session, status == .connected, disclosureAccepted {
            awaitingTaskStart = true
            sendDesktopRequest(request, session: session, pointer: pointer)
        } else {
            // Sent once the session is up (the brain may take a few seconds to start).
            pendingText.append(request)
            if status != .connecting { connect() }
        }
        if !preserveDraft { draft = "" }
    }

    // MARK: - First-run dry run

    var demoSaid = ""
    var demoTaskID: String?

    /// Onboarding's "Use the Demo model": the scripted model, no key, no network.
    func useDemoModel() {
        provider = "Demo"
        model = BrainLaunch.provider(named: "Demo").defaultModel
    }

    /// A safe first run: a dry-run session (nothing is posted to any app) with
    /// the picked model, or the scripted Demo model when no key is set.
    func runDemo() {
        guard searchBoard == nil, laneBoard == nil else { return }
        if let missing = missingKey {
            demo = .failed(missing + tr("也可返回选择演示模型。", " Or go back and pick the Demo model."))
            return
        }
        demo = .running
        demoInstant = false
        demoSaid = ""
        demoTaskID = nil
        forcedMode = .dryRun
        pendingText = ["Find the most obvious button on screen and say what it does. Dry run: do not change anything."]
        connect()
    }

    /// The first value moment, before any key: an instant command in a dry
    /// run. The brain matches "scroll down" before any model call, so it
    /// works with no model key and makes no network call.
    var demoInstant = false
    static let instantDemoText = "scroll down"

    func runInstantDemo() {
        guard searchBoard == nil, laneBoard == nil else { return }
        demo = .running
        demoInstant = true
        demoSaid = ""
        demoTaskID = nil
        forcedMode = .dryRun
        pendingText = [PendingText(text: Self.instantDemoText)]
        connect()
    }

    /// Called from task updates; finishes the demo and returns to the chosen mode.
    func demoProgress(_ t: TaskUpdated) {
        guard demo == .running else { return }
        if demoTaskID == nil { demoTaskID = t.task_id }
        guard t.task_id == demoTaskID, t.state == "done" || t.state == "stopped" else { return }
        let key = TaskBook.run(session: brainSession, task: t.task_id)
        let planned = tasks.first { $0.run == key }?.steps.count ?? 0
        demo = t.state == "done" ? .done(planned: planned, said: demoSaid)
            : .failed(t.notes?.last ?? tr("演练中途停止。", "The dry run stopped before it finished."))
        forcedMode = nil
        connect()
    }

    func updateQuestion(_ next: TaskQuestion?, now: Date = Date()) {
        guard question != next else { return }
        if let previous = question, let began = questionStarted,
           let index = tasks.firstIndex(where: { $0.run == TaskBook.run(session: brainSession, task: previous.task_id) }) {
            tasks[index].questionWaitMs = (tasks[index].questionWaitMs ?? 0) + max(0, now.timeIntervalSince(began) * 1000)
        }
        if next != nil {
            answer = nil
            answerNote = nil
            floatingNotice = nil
        }
        questionStarted = next == nil ? nil : now
        question = next
        questionChanged?()
    }

    func stop() {
        stopSpecialTasks()
        cancelInsert()
        awaitingTaskStart = false
        pendingCorrection = nil
        steeringReview = nil
        heldCorrection = nil
        workflowStatus = nil
        cancelLocalAction()
        overlay.model.hideCursor()
        cancelDictation(notify: false)
        session?.endDictationCaptureWarm()
        pendingText.removeAll()  // a request still waiting for the brain is dropped too
        session?.userStop()
        updateQuestion(nil)
    }

    // MARK: - Live

    /// Live on: the mic streams continuously to the live model, which watches
    /// the screen and acts through the same safety gate and modes.
    func setLive(_ on: Bool) {
        guard !on || (question == nil && session?.providingGuidance != true &&
                      !pendingText.contains(where: { wantsGuidance($0.text) })) else { return }
        if on == live || (on && (localBusy || writeLocked || pendingCorrection != nil || session?.steeringInProgress == true || searchBoard != nil || laneBoard != nil)) { return }
        if !on { wantsLive = false; endLive(notify: true); return }
        // Live streams the mic to its model: refused while the voice stays on
        // this Mac (the brain refuses it too), before asking for any consent.
        if voiceKeptLocal || voiceStaysLocal {
            wantsLive = false
            overlay.model.showError(tr("已开启本机语音识别，实时模式关闭", "Voice stays on this Mac: Live is off"))
            return
        }
        // The Live model's company must be in what the user accepted; if it
        // is new, ask first (accepting turns Live on). No audio or frame before.
        guard consent.covers(recipients(includeLive: true)) else {
            wantsLive = true
            needsDisclosure = true
            showDisclosure()
            return
        }
        if listening || transcribing { cancelDictation() }
        mic.onLevel = { [weak self] lv in DispatchQueue.main.async { self?.overlay.model.setMicLevel(lv) } }
        mic.onChunk = { [weak self] c in
            guard let self, self.live else { return }
            self.audioSeq &+= 1
            self.session?.sendAudio(c, seq: self.audioSeq)
        }
        mic.deviceID = chosenMicrophone
        do { try mic.start() } catch {
            overlay.model.showError(tr("麦克风不可用，请检查设备和权限", "Microphone unavailable"))
            return
        }
        live = true
        liveDetail = tr("正在启动", "Starting")
        if let session, status == .connected { session.startLive(provider: LiveProviders.forApp(liveProvider)) } else if status != .connecting { connect() }
        overlay.model.set(state: .listening)
    }

    func endLive(notify: Bool) {
        guard live else { return }
        live = false
        liveDetail = nil
        mic.stop()
        if notify { session?.stopLive() }
        overlay.model.setMicLevel(0)
        overlay.model.set(state: .idle)
    }

    // MARK: - Companion: microphone, answer, memory

    /// The saved microphone when it is connected; nil = system default.
    var chosenMicrophone: UInt32? {
        guard companion.microphoneUID != nil else { return nil }
        return MicrophoneChoice.resolve(uid: companion.microphoneUID, in: microphones.inputDevices())?.id
    }

    func showAnswer(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, forcedMode == nil else { return }  // the first-run dry run shows its own result
        answer = t
        floatingNotice = .reply(t)
        answerNote = nil
    }

    func copyAnswer() {
        guard let answer else { return }
        answerNote = AnswerActions.copy(answer, to: pasteboard) ? tr("已复制", "Copied") : tr("复制失败", "Could not copy")
    }

    /// Type the answer into the focused field of the app the user was in.
    /// The brain runs it as a `type` command through the safety gate, in the
    /// current mode (Dry run only shows it). The popover closes first so
    /// focus goes back to that app.
    func insertAnswer(after delay: TimeInterval = 0.35) {
        guard let submit = prepareInsert() else { return }
        NSApp.deactivate()
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { submit() }
    }

    /// Reserve the delay between closing the panel and restoring focus. A
    /// late callback must not call resumeInput() after Stop, or post twice.
    func prepareInsert() -> (() -> Void)? {
        guard searchBoard == nil, laneBoard == nil, question == nil, pendingCorrection == nil,
              !insertPending, !localBusy, !writeLocked, !live, !listening, !transcribing, let answer else { return nil }
        guard let session, status == .connected else {
            answerNote = tr("未连接模型服务。", "Not connected to the brain.")
            return nil
        }
        guard !activeDesktopTask else {
            answerNote = tr("请先结束当前任务。", "Finish the current task first.")
            return nil
        }
        let ticket = UUID()
        insertTicket = ticket
        insertPending = true
        answerNote = tr("正在插入", "Inserting")
        return { [weak self, weak session] in
            guard let self, self.insertTicket == ticket else { return }
            guard let session, self.session === session, self.status == .connected, self.answer == answer,
                  self.question == nil, self.pendingCorrection == nil, !self.localBusy, !self.writeLocked,
                  !self.live, !self.listening, !self.transcribing, !self.awaitingTaskStart,
                  self.overlay.model.confirm == nil, TaskBook.activeIndex(session: self.brainSession, in: self.tasks) == nil
            else { self.cancelInsert(); return }
            self.insertTicket = nil
            self.insertPending = session.insertAnswer(answer)
            if !self.insertPending { self.answerNote = tr("没有可插入的内容", "Nothing to insert") }
        }
    }

    /// A ticket exists only before handoff. Afterwards the absence of a
    /// receipt cannot prove whether the target already accepted the input.
    private var insertTicket: UUID?
    @Published private(set) var insertPending = false

    private func cancelInsert() {
        guard insertPending else { return }
        answerNote = insertTicket == nil
            ? tr("插入结果未核实，请检查目标应用。", "Insert unverified. Check the target app.")
            : tr("已取消插入。", "Insert cancelled.")
        insertTicket = nil
        insertPending = false
    }

    func insertFinished(ok: Bool, dryRun: Bool) {
        guard insertPending, insertTicket == nil else { return }
        insertPending = false
        answerNote = !ok ? tr("未执行插入操作", "Insert did not run") : dryRun ? tr("演练结束，未输入文字", "Dry run: planned, nothing typed") : tr("已插入", "Inserted")
    }

    /// Task ids of this session already in memory (ids restart per brain session).
    var rememberedTaskIDs = Set<String>()

    func remember(task: String) {
        memory.record(task: task)
        sendMemory()
    }

    /// The planner context for the brain: the memory when on, else "".
    var memoryContext: String { companion.memoryEnabled ? memory.context() : "" }

    func sendMemory() {
        guard status == .connected else { return }
        session?.setMemory(memoryContext)
    }

    func clearMemory() {
        try? memory.clear()
        Self.clearVerifiedPathsOnDisk()
        if status == .connected {
            session?.setMemory("", clearPaths: true)
        }
        objectWillChange.send()
    }

    static func clearVerifiedPathsOnDisk(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        let path = home.appendingPathComponent(".skydiving/verified-paths.json")
        guard let values = try? path.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey]),
              values.isSymbolicLink != true, values.isRegularFile == true else { return }
        try? FileManager.default.removeItem(at: path)
    }

    // MARK: - Task bookkeeping

    func taskUpdated(_ t: TaskUpdated) {
        if t.state == "active" { awaitingTaskStart = false }
        TaskBook.update(t, session: brainSession, mode: effectiveMode.rawValue, in: &tasks)
        let run = TaskBook.run(session: brainSession, task: t.task_id)
        if let index = tasks.firstIndex(where: { $0.run == run }) {
            if t.state == "active", session?.providingGuidance == true { tasks[index].guidanceOnly = true }
            if tasks[index].guidanceOnly == true {
                // Explanations are not standing instructions or authority to
                // hand off to the native file-delivery route.
                rememberedTaskIDs.insert(t.task_id)
                history.save(tasks)
                return
            }
        }
        if t.source_request != nil || (sourceBinding?.document.lookup == t.title && t.startedByUser) {
            rememberedTaskIDs.insert(t.task_id)
            updateSourceDocument(t)
            history.save(tasks)
            return
        }
        // Corrections are not standalone instructions for future memory.
        if t.revision_id != nil { rememberedTaskIDs.insert(t.task_id) }
        // Task ids restart with each brain session; this set is cleared on connect.
        if MemoryPolicy.remembers(t, memoryOn: companion.memoryEnabled, firstRun: forcedMode != nil),
           rememberedTaskIDs.insert(t.task_id).inserted {
            remember(task: t.title)
        }
        history.save(tasks)
        demoProgress(t)
    }

    func commandDone(_ c: WireCommand, _ out: ExecOutcome) {
        var s = Step(id: c.cmd_id, line: c.line, text: out.ok ? Step.words(for: c.line) : tr("操作失败", "Action failed"), status: out.ok ? .done : .failed, ok: out.ok, via: out.via)
        s.elapsedMs = session?.taskElapsedMs
        if let config = session?.config, config.mode == .drive, config.driveConsent, config.captureEnabled,
           !config.blankFrames, config.captureMode == .screen, !config.isPrivate, c.mode != InputMode.dryRun.rawValue {
            s.frontAppCode = ReceiptApp.known(Apps.frontmost?.bundleIdentifier)?.rawValue
        }
        if !out.ok {
            s.failureCode = Step.safeFailureCode(out.error)
            s.text = s.failureText
        }
        if let w = confirmStarted.removeValue(forKey: c.cmd_id) { s.waitedMs = Date().timeIntervalSince(w) * 1000 }
        TaskBook.record(s, session: brainSession, in: &tasks)
    }

    func clock(_ c: ClockReport) {
        guard let (i, j) = TaskBook.stepIndex(cmd: c.cmd_id, session: brainSession, in: tasks) else { return }
        tasks[i].steps[j].see = c.obs
        tasks[i].steps[j].send = c.net
        tasks[i].steps[j].think = c.inf
        tasks[i].steps[j].act = c.disp
        tasks[i].steps[j].app = c.app
        tasks[i].steps[j].check = c.fb
        history.save(tasks)
    }
}

extension Step {
    /// Plain words for a command line ("click 712 116" -> tr("单击", "Clicked")).
    static func words(for line: String) -> String {
        guard let c = CommandParser.parse(line)?.command else { return line }
        switch c {
        case .type(let t): return tr("输入了“\(t)”", "Typed \"\(t)\"")
        case .click: return tr("单击", "Clicked")
        case .double: return tr("双击", "Double-clicked")
        case .press(let k): return tr("按下 \(k.joined(separator: "+"))", "Pressed \(k.joined(separator: "+"))")
        case .scroll: return tr("滚动", "Scrolled")
        case .drag: return tr("拖动", "Dragged")
        case .stroke(let points): return tr("画了一笔（\(points.count) 个点）", "Drew a stroke (\(points.count) points)")
        case .move: return tr("移动", "Moved")
        case .wait(let ms): return tr("等待 \(ms) 毫秒", "Waited \(ms) ms")
        case .say(let t): return tr("说了“\(t)”", "Said \"\(t)\"")
        case .done(let t): return t.isEmpty ? tr("完成", "Done") : t
        case .inspect: return tr("查看细节", "Looked closer")
        case .pressElement: return tr("按下", "Pressed")
        case .typeElement(_, let t): return tr("输入了“\(t)”", "Typed \"\(t)\"")
        case .focusElement: return tr("聚焦", "Focused")
        case .open(let name): return tr("打开了 \(name)", "Opened \(name)")
        case .tile(let name, let pos):
            if let name { return tr("调整了 \(name) 窗口位置（\(pos.rawValue)）", "Arranged \(name) (\(pos.rawValue))") }
            return tr("调整了窗口位置（\(pos.rawValue)）", "Arranged window (\(pos.rawValue))")
        case .pointAt(_, _, let l), .pointElement(_, let l): return l.isEmpty ? tr("指向目标", "Pointed") : tr("指向“\(l)”", "Pointed at \"\(l)\"")
        case .draw(let d): return DrawWords.done(d)
        case .clearInk: return tr("清除标注", "Cleared the drawings")
        default: return line
        }
    }
}

enum HistoryStore {
    /// A fixture can replay actual session events without reading or
    /// overwriting history.json, even when other tests run concurrently.
    struct Access {
        var load: () -> [TaskRecord]
        var save: ([TaskRecord]) -> Void
        static let disk = Access(load: HistoryStore.load, save: HistoryStore.save)
        static let transient = Access(load: { [] }, save: { _ in })
    }

    /// Off for `--self-test`: its dry run never reads or joins the user's history.
    static var enabled = true
    static var url: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Skydiving")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("history.json")
    }
    static func load() -> [TaskRecord] {
        guard enabled, let d = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([TaskRecord].self, from: d)) ?? []
    }
    static func save(_ t: [TaskRecord]) {
        guard enabled else { return }
        if let d = try? JSONEncoder().encode(Array(t.prefix(200))) { try? d.write(to: url, options: .atomic) }
    }
}

/// Permission checks; none of these prompt.
final class PermissionsModel: ObservableObject {
    @Published var screen = CGPreflightScreenCaptureAccess()
    @Published var accessibility = AXIsProcessTrusted()
    // Microphone state lives in MicrophonePermission (FreefallClient/Audio.swift).
    private var timer: Timer?

    func poll() {
        stopPolling()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
    }
    func stopPolling() {
        timer?.invalidate()
        timer = nil
    }
    func refresh() {
        screen = CGPreflightScreenCaptureAccess()
        accessibility = AXIsProcessTrusted()
    }
    static func open(_ pane: String) {
        // macOS lists an app under a privacy setting only after the app has asked for it.
        switch pane {
        case "Privacy_Microphone":
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { _ in }
                return
            }
        case "Privacy_ScreenCapture":
            if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
        case "Privacy_Accessibility":
            if !AXIsProcessTrusted() {
                _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            }
        default: break
        }
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") { NSWorkspace.shared.open(u) }
    }
}
