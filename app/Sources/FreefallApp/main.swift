import AppKit
import Carbon
import Combine
import FreefallClient
import FreefallCore
import SwiftUI

// Skydiving: a floating microphone bar and an on-demand action cursor.
//
//   Freefall.app                      normal launch
//   FreefallApp --shot popover|onboarding|settings|history [--theme light|dark] [--frame-file PATH]
//                                     render one window with sample data for screenshots
//                                     (no brain connection, no microphone, no prompts)
//   Freefall --self-test DIR          onboarding to the Demo model and a dry run with the
//                                     app's own brain, settings isolated (see SelfTest.swift)
//   FreefallApp --render-onboarding DIR
//                                     every onboarding screen to PNG (ImageRenderer, light
//                                     and dark); needs no visible screen

final class CommandPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    var cancelSpeech: (() -> Bool)?
    override func cancelOperation(_ sender: Any?) {
        if cancelSpeech?() != true { orderOut(nil) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let state = AppState.shared
    var statusItem: NSStatusItem?
    var windows: [String: NSWindow] = [:]
    var hotkey: Hotkey?
    var stopHotkey: Hotkey?
    var openHotkey: Hotkey?
    /// The menu-bar icon and shortcut share the same centred window.
    var commandPanel: NSPanel?
    var questionPanel: NSPanel?
    var floatingBar: NSPanel?
    var lanePanel: NSPanel?
    var searchPanel: NSPanel?
    var captionPanel: CaptionPanel?
    var captionEscape: [Any] = []
    private var indicatorObserver: AnyCancellable?
    /// Built-in updates (design: src/freefall/update.py): nothing is asked until the user clicks
    /// "Check for Updates…" or turns on the daily check.
    var updates: UpdateController?
    let updateItem = NSMenuItem(title: "Check for Updates…", action: nil, keyEquivalent: "")

    /// An accessory app shows no menu bar, but AppKit still finds the editing shortcuts
    /// (Cmd+V, Cmd+C, Cmd+A, Cmd+Z) through the main menu's key equivalents. Without one,
    /// nothing sends them to the focused field, so a key could not be pasted.
    func installMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        updateItem.target = updates
        updateItem.action = #selector(UpdateController.menuAction)
        if updates != nil { appMenu.addItem(updateItem) }
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: tr("退出 Skydiving", "Quit Skydiving"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)
        let editItem = NSMenuItem()
        let edit = NSMenu(title: tr("编辑", "Edit"))
        edit.addItem(withTitle: tr("撤销", "Undo"), action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: tr("重做", "Redo"), action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: tr("剪切", "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: tr("复制", "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: tr("粘贴", "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: tr("全选", "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        // Alpha ships as source. Do not contact any release feed on startup.
        installMenu()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = StatusIcon.image(running: false)
        item.button?.target = self
        item.button?.action = #selector(togglePopover)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        item.button?.setAccessibilityLabel("Skydiving")
        statusItem = item

        NotificationCenter.default.addObserver(self, selector: #selector(languageChanged),
                                               name: LanguageStore.changed, object: nil)

        state.overlay.show()
        indicatorObserver = state.$status.combineLatest(state.$live, state.$captureMode, state.$privateApp)
            .combineLatest(state.$label, state.$listening)
            .sink { [weak self] _ in
                // Published emits before the properties are set.
                DispatchQueue.main.async { self?.refreshIndicator() }
            }
        state.showDisclosure = { [weak self] in
            guard let self, self.windows["onboarding"]?.isVisible != true else { return }
            self.lanePanel?.orderOut(nil)
            self.searchPanel?.orderOut(nil)
            self.show("disclosure")
        }

        state.runOnboarding = { [weak self] in self?.rerunOnboarding() }
        state.shortcutsChanged = { [weak self] in self?.registerShortcuts() }
        state.barChanged = { [weak self] in self?.refreshBar(); self?.positionCaption() }
        state.captionChanged = { [weak self] in self?.refreshCaption() }
        state.questionChanged = { [weak self] in self?.refreshQuestion() }
        state.presentSearch = { [weak self] in self?.showSearchPanel() }
        state.presentLanes = { [weak self] in self?.showLanePanel() }
        state.laneActivityChanged = { [weak self] in
            guard let self else { return }
            self.refreshIndicator()
            if self.state.laneBoard?.needsReview == true { self.lanePanel?.orderFrontRegardless() }
        }
        refreshBar()
        state.shortcutRecording = { [weak self] recording in
            guard let self else { return }
            if recording {
                self.state.cancelDictation()
                self.hotkey = nil
                self.openHotkey = nil
                self.stopHotkey = nil
            } else { self.registerShortcuts() }
        }
        state.canRegister = { key in
            Hotkey(id: 99, keyCode: UInt32(key.keyCode), modifiers: key.carbonModifiers, down: {}, up: {}).registered
        }
        registerShortcuts()
        // Look for a signed-in Codex CLI up front, so a user on the Demo model
        // or without a key is offered the ChatGPT plan without opening Settings.
        if state.modelOffer != nil { state.checkChatGPTPlan() }
        if !state.onboarded { show("onboarding") } else { state.connect() }
    }

    /// Settings > General > Run onboarding again: a fresh flow from the welcome.
    /// The consent already given stays; the disclosure page asks again only for a new company.
    func rerunOnboarding() {
        windows["settings"]?.close()
        windows["onboarding"]?.close()
        windows["onboarding"] = nil
        show("onboarding")
    }

    /// Opening Freefall again (Dock, Finder, Spotlight) opens the command box,
    /// so it is reachable even when the menu-bar icon hides behind the notch.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !state.onboarded { show("onboarding") } else { openCommandBox() }
        return false
    }

    @objc func languageChanged() {
        state.adoptMandarinIfNeeded()
        updateItem.menu?.removeItem(updateItem)
        installMenu()
        windows["history"]?.title = tr("历史记录", "History")
        windows["disclosure"]?.title = tr("数据共享说明", "What Skydiving sends")
        commandPanel?.setAccessibilityLabel(tr("Skydiving 输入框", "Skydiving command box"))
        refreshIndicator()
        refreshUpdateItem()
    }

    func openCommandBox() {
        if state.question != nil { refreshQuestion(reveal: true); return }
        if state.searchBoard != nil { showSearchPanel(); return }
        if state.laneBoard != nil { showLanePanel(); return }
        guard state.onboarded else { show("onboarding"); return }
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        NSApp.activate(ignoringOtherApps: true)
        let p = commandPanel ?? makeCommandPanel()
        commandPanel = p
        if let screen {
            p.setFrameOrigin(CommandBox.floatingOrigin(size: p.frame.size, visibleFrame: screen.visibleFrame))
        }
        p.makeKeyAndOrderFront(nil)
    }

    /// macOS acts on this shortcut itself: an input-source shortcut
    /// (symbolic hotkeys 60 and 61) with more than one keyboard input source.
    func systemHolds(_ s: Shortcut) -> Bool {
        SystemShortcuts.holds(s, symbolicHotKeys: AppState.symbolicHotKeys, keyboardSources: AppState.keyboardSources)
    }

    private func makeCommandPanel() -> NSPanel {
        let host = NSHostingController(rootView: PopoverView(
            state: state, openSettings: { [weak self] in self?.show("settings") },
            openHistory: { [weak self] in self?.show("history") },
            dismiss: { [weak self] in self?.commandPanel?.orderOut(nil) }))
        let p = CommandPanel(contentViewController: host)
        p.cancelSpeech = { [weak self] in
            guard let state = self?.state else { return false }
            if state.localBusy { state.stop(); return true }
            guard state.listening || state.transcribing else { return false }
            state.cancelDictation()
            return true
        }
        p.styleMask = [.borderless]
        p.title = "Skydiving"
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.isMovableByWindowBackground = true
        p.level = .floating
        p.hidesOnDeactivate = true
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        p.setAccessibilityLabel(tr("Skydiving 输入框", "Skydiving command box"))
        return p
    }

    /// Talk (hold), open the command box, and the optional extra stop
    /// shortcut, from Settings. Esc twice is separate (the input tap) and always on.
    func registerShortcuts() {
        guard !state.recordingShortcut else { return }
        hotkey = nil
        stopHotkey = nil
        openHotkey = nil
        var taken: [String] = []
        let talk = state.companion.talk
        refreshIndicator()  // the tooltip names the chosen talk shortcut
        let h = Hotkey(id: 1, keyCode: UInt32(talk.keyCode), modifiers: talk.carbonModifiers,
                       down: { [weak self] in self?.state.startListening() },
                       up: { [weak self] in self?.state.stopListening() })
        if h.registered { hotkey = h } else { taken.append(talk.display) }
        if let stop = state.companion.stop {
            let s = Hotkey(id: 2, keyCode: UInt32(stop.keyCode), modifiers: stop.carbonModifiers,
                           down: { [weak self] in self?.state.stop() }, up: {})
            if s.registered { stopHotkey = s } else { taken.append(stop.display) }
        }
        // The open shortcut: refused when it is the talk or stop shortcut, or
        // one macOS holds itself; said so in Settings and onboarding.
        let c = state.companion
        var openProblem = CommandBox.openShortcutProblem(open: c.open, talk: c.talk, stop: c.stop,
                                                         systemHeld: c.open.map(systemHolds) ?? false)
        if let open = c.open, openProblem == nil {
            let o = Hotkey(id: 3, keyCode: UInt32(open.keyCode), modifiers: open.carbonModifiers,
                           down: { [weak self] in self?.openCommandBox() }, up: {})
            if o.registered {
                openHotkey = o
            } else {
                openProblem = CommandBox.openShortcutProblem(open: open, talk: c.talk, stop: c.stop,
                                                             systemHeld: false, registered: false)
            }
        }
        state.openShortcutNote = openProblem
        let held = systemHolds(talk)
        state.shortcutNote = !taken.isEmpty
            ? tr("\(taken.joined(separator: "、")) 已被其他应用占用。", "\(taken.joined(separator: " and ")) is already used by another app. Pick another shortcut.")
            : (held ? SystemShortcuts.note(talk) : nil)
    }

    func applicationWillTerminate(_ n: Notification) {
        state.stopSpecialTasks()
        state.cancelPlanLogin()
        state.cancelLocalAction()
        state.cancelDictation()
        state.closeDesktopSession()
        state.brain.stop()  // only stops a brain this app started
    }

    /// "Screen → OpenAI" next to the icon while frames stream, with the full
    /// sentence as tooltip and accessibility label; the bare icon otherwise.
    func refreshIndicator() {
        guard let item = statusItem, let b = item.button else { return }
        let activity = state.menuBarActivity
        b.image = StatusIcon.image(running: activity.isActive)
        let label = activity.displayLabel
        let word = label == .idle ? "" : ", \(label.word)"
        item.length = NSStatusItem.squareLength
        b.title = ""
        b.imagePosition = .imageOnly
        let help = tr("按住 \(state.companion.talk.display) 说话", "Hold \(state.companion.talk.display) to talk")
        if let search = state.searchBoard {
            b.toolTip = tr("公开检索", "Public search") + " · " + search.notice
        } else if let board = state.laneBoard {
            b.toolTip = tr("并行任务", "Parallel tasks") + " · " + board.notice
        } else {
            b.toolTip = state.status == .connected ? help + " · " + state.sendingText : help
        }
        b.setAccessibilityLabel("Skydiving\(word). " + (b.toolTip ?? ""))
    }

    @objc func togglePopover() {
        guard let b = statusItem?.button else { return }
        if let e = NSApp.currentEvent, e.type == .rightMouseUp || e.modifierFlags.contains(.control) {
            commandPanel?.orderOut(nil)
            statusMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: b.bounds.height + 4), in: b)
            return
        }
        if commandPanel?.isVisible == true { commandPanel?.orderOut(nil) } else { openCommandBox() }
    }

    /// Right-click (or Control-click) on the menu-bar icon.
    func statusMenu() -> NSMenu {
        let m = NSMenu()
        m.autoenablesItems = false
        if let version = BrainLaunch.localRevision() {
            let label = tr("Skydiving 本地版 \(version)", "Skydiving local \(version)")
            m.addItem(withTitle: label, action: nil, keyEquivalent: "").isEnabled = false
            m.addItem(.separator())
        }
        if let u = updates {
            let check = NSMenuItem(title: u.menuTitle, action: #selector(UpdateController.menuAction), keyEquivalent: "")
            check.target = u
            check.isEnabled = u.menuEnabled
            m.addItem(check)
            if let old = u.installer.rollbackVersion {
                let back = NSMenuItem(title: tr("回退至 Skydiving \(old)…", "Go back to Skydiving \(old)…"), action: #selector(UpdateController.rollbackAction),
                                      keyEquivalent: "")
                back.target = u
                m.addItem(back)
            }
            m.addItem(.separator())
        }
        if state.listening || state.transcribing {
            let cancel = NSMenuItem(title: tr("取消听写", "Cancel dictation"), action: #selector(cancelDictation), keyEquivalent: "")
            cancel.target = self
            m.addItem(cancel)
        }
        let bar = NSMenuItem(title: state.showFloatingBar ? tr("隐藏悬浮窗", "Hide floating bar") : tr("显示悬浮窗", "Show floating bar"), action: #selector(toggleBar), keyEquivalent: "")
        bar.target = self
        m.addItem(bar)
        let settings = NSMenuItem(title: tr("设置…", "Settings…"), action: #selector(openSettingsWindow), keyEquivalent: ",")
        settings.target = self
        m.addItem(settings)
        m.addItem(withTitle: tr("退出 Skydiving", "Quit Skydiving"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        return m
    }

    @objc func cancelDictation() { state.cancelDictation() }
    @objc func toggleBar() { state.showFloatingBar.toggle() }
    @objc func openSettingsWindow() { show("settings") }

    /// The app menu's update item follows the update phase (title, progress, enabled).
    func refreshUpdateItem() {
        guard let u = updates else { return }
        updateItem.title = u.menuTitle
        updateItem.isEnabled = u.menuEnabled
    }

    func show(_ name: String) {
        commandPanel?.orderOut(nil)
        if let w = windows[name] {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let w = AppWindows.make(name, state: state) { [weak self] in
            self?.windows[name]?.close()
            self?.refreshBar()
            if name != "disclosure" { self?.state.connect() }  // accepting connects by itself
        }
        w.isReleasedWhenClosed = false
        w.center()
        windows[name] = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

enum AppWindows {
    static func make(_ name: String, state: AppState, onboardingDone: @escaping () -> Void = {}) -> NSWindow {
        let view: AnyView
        var style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable]
        var title = "Skydiving"
        switch name {
        case "onboarding":
            view = AnyView(OnboardingView(state: state, finish: onboardingDone))
            style.insert(.fullSizeContentView)
        case "settings":
            view = AnyView(SettingsView(state: state))
            title = "Settings"
            style.insert(.fullSizeContentView)
        case "history":
            view = AnyView(HistoryView(state: state))
            title = tr("历史记录", "History")
            style.insert(.fullSizeContentView)
        case "disclosure":
            view = AnyView(DisclosureView(state: state, done: onboardingDone))
            title = tr("数据共享说明", "What Skydiving sends")
        default:
            view = AnyView(PopoverView(state: state).background(.regularMaterial))
        }
        let host = NSHostingController(rootView: view)
        let w = NSWindow(contentViewController: host)
        w.styleMask = style
        w.title = title
        if name == "onboarding" {
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
        }
        if name == "settings" || name == "history" {
            // Quiet chrome like the mock: no visible title, content runs under the bar.
            w.titleVisibility = .hidden
            w.titlebarAppearsTransparent = true
        }
        return w
    }
}

/// Menu-bar icon: a parachute outline (template), with a blue dot during tasks or microphone capture.
enum StatusIcon {
    static func image(running: Bool) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size, flipped: true) { _ in
            let box = CGRect(x: 1, y: 1, width: 16, height: 16)
            let ink = running ? NSColor.labelColor : NSColor.black
            ink.setStroke()
            ink.setFill()
            let canopy = NSBezierPath(cgPath: ParachuteGeometry.canopy(in: box).cgPath)
            canopy.lineWidth = 1.3
            canopy.lineJoinStyle = .round
            canopy.stroke()
            let lines = NSBezierPath(cgPath: ParachuteGeometry.lines(in: box).cgPath)
            lines.lineWidth = 0.9
            lines.stroke()
            let j = ParachuteGeometry.jumper, r = ParachuteGeometry.jumperRadius * 16
            NSBezierPath(ovalIn: NSRect(x: 1 + j.x * 16 - r, y: 1 + j.y * 16 - r, width: 2 * r, height: 2 * r)).fill()
            if running {
                NSColor(srgbRed: 0.18, green: 0.42, blue: 1, alpha: 1).setFill()
                NSBezierPath(ovalIn: NSRect(x: 13, y: 12, width: 5, height: 5)).fill()
            }
            return true
        }
        img.isTemplate = !running
        return img
    }
}

/// Global hotkey with press and release (push to talk), via Carbon.
final class Hotkey {
    var ref: EventHotKeyRef?
    var handler: EventHandlerRef?
    let id: UInt32
    let down: () -> Void
    let up: () -> Void
    /// False when another app already registered the same shortcut.
    private(set) var registered = false

    init(id: UInt32, keyCode: UInt32, modifiers: UInt32, down: @escaping () -> Void, up: @escaping () -> Void) {
        self.id = id
        self.down = down
        self.up = up
        var types = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                     EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        let me = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, data in
            guard let data, let event else { return OSStatus(eventNotHandledErr) }
            let hk = Unmanaged<Hotkey>.fromOpaque(data).takeUnretainedValue()
            var hid = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &hid)
            // Each shortcut has its own handler: pass the others' events on.
            guard hid.id == hk.id else { return OSStatus(eventNotHandledErr) }
            if GetEventKind(event) == UInt32(kEventHotKeyPressed) { hk.down() } else { hk.up() }
            return noErr
        }, 2, &types, me, &handler)
        let status = RegisterEventHotKey(keyCode, modifiers, EventHotKeyID(signature: OSType(0x4646_4C4C), id: id),
                                         GetApplicationEventTarget(), 0, &ref)
        registered = status == noErr
    }

    deinit {
        if let ref { UnregisterEventHotKey(ref) }
        if let handler { RemoveEventHandler(handler) }
    }
}

// MARK: - Entry

let argv = CommandLine.arguments
let app = NSApplication.shared
if let i = argv.firstIndex(of: "--render-onboarding"), i + 1 < argv.count {
    exit(MainActor.assumeIsolated { OnboardingRender.run(to: argv[i + 1]) } ? 0 : 1)
} else if let i = argv.firstIndex(of: "--shot"), i + 1 < argv.count {
    Shots.run(name: argv[i + 1], argv: argv)
} else if let i = argv.firstIndex(of: "--self-test"), i + 1 < argv.count {
    SelfTest.run(outDir: argv[i + 1])
} else {
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
}
