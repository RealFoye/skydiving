import AppKit
import ApplicationServices
import FreefallCore

/// A browser picker contains app identities only. Reading the selected
/// source and verifying an explicitly requested citation are separate calls.
public struct BrowserSource: Identifiable, Equatable, Sendable {
    public let app: String
    public let bundle: String
    public let process: ProcessIdentity
    public var id: String { "\(process.pid).\(process.startSec).\(process.startUsec)" }

    public static func choices() -> [BrowserSource] {
        let browsers = ["com.apple.Safari", "com.google.Chrome", "com.google.Chrome.canary", "org.mozilla.firefox",
                        "com.microsoft.edgemac", "com.brave.Browser"]
        return NSWorkspace.shared.runningApplications.compactMap { application -> BrowserSource? in
            guard application.activationPolicy == .regular, let bundle = application.bundleIdentifier,
                  browsers.contains(bundle), let name = application.localizedName,
                  let process = ProcessIdentity.of(application.processIdentifier) else { return nil }
            return BrowserSource(app: name, bundle: bundle, process: process)
        }.sorted { $0.app == $1.app ? $0.id < $1.id : $0.app < $1.app }
    }

    public func read() -> BrowserPage? {
        guard AXPermission.trusted, NSRunningApplication(processIdentifier: process.pid)?.bundleIdentifier == bundle else { return nil }
        let windows = LaneWindow.discover(only: process)
        guard windows.count == 1, let selected = windows.first, selected.identity.process == process,
              let (area, page) = BrowserPage.resolve(selected) else { return nil }
        return BrowserPage(source: self, url: page, window: selected, area: area)
    }
}

/// The URL import reads only the web area identity and its URL. The separate
/// citation flow below can also match a short excerpt against static text.
public struct BrowserPage {
    public let source: BrowserSource
    public let url: URL
    fileprivate let window: LaneWindow
    fileprivate let area: AXNode

    fileprivate static func resolve(_ target: LaneWindow) -> (AXNode, URL)? {
        guard let rect = target.bounds() else { return nil }
        var pending = target.window.children, count = 0
        var match: (AXNode, URL)?
        while let node = pending.popLast() {
            count += 1
            guard count <= 500 else { return nil }
            let role = node.role
            guard node.pid == target.identity.process.pid, !node.isSecure,
                  !["AXToolBar", "AXToolbar", "AXMenuBar", "AXTextField", "AXSearchField", "AXTextArea", "AXComboBox"].contains(role),
                  node.attr("AXHidden") as? Bool != true else { continue }
            if role == "AXWebArea" {
                guard match == nil, let owner = node.node(kAXWindowAttribute), CFEqual(owner.element, target.window.element),
                      let frame = node.frame, frame.width > 40, frame.height > 40, rect.contains(frame),
                      let raw = node.attr("AXURL"),
                      let text = (raw as? URL)?.absoluteString ?? raw as? String,
                      let url = SearchOrigin.page(text) else { return nil }
                if let document = target.window.string("AXDocument"), !document.isEmpty,
                   SearchOrigin.page(document) != url { return nil }
                match = (node, url)
                continue  // never enter a document or a nested web area
            }
            pending.append(contentsOf: node.children)
        }
        guard target.bounds() == rect else { return nil }
        return match
    }

    public func stillCurrent() -> Bool {
        guard AXPermission.trusted, let (present, page) = Self.resolve(window) else { return false }
        return page == url && CFEqual(present.element, area.element)
    }
}

/// Only the verified excerpt survives this check. No additional screenshot,
/// network request, address-field value or editable text is used.
public struct SourceProof: Sendable {
    public let body: String
    private let identity: LaneWindowID
    private let url: URL

    private static func frontPage() -> BrowserPage? {
        guard let front = NSWorkspace.shared.frontmostApplication,
              let source = BrowserSource.choices().first(where: { $0.process.pid == front.processIdentifier }),
              let page = source.read(), page.source.bundle == front.bundleIdentifier else { return nil }
        return page
    }

    public func stillCurrent() -> Bool {
        guard let current = Self.frontPage() else { return false }
        return current.window.identity == identity && current.url == url
    }

    private static func staticText(_ node: AXNode, inside visible: CGRect) -> String? {
        guard node.role == "AXStaticText", !node.isSecure, node.attr("AXHidden") as? Bool != true,
              node.attr("AXEditable") as? Bool != true,
              let frame = node.frame, !frame.isEmpty, visible.intersects(frame),
              let text = node.value ?? node.string(kAXTitleAttribute), text.utf8.count <= 8192 else { return nil }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    public static func verify(_ document: SourceDocument, candidate: String) -> Self? {
        guard let page = frontPage(), let bounds = page.window.bounds(), let area = page.area.frame else { return nil }
        let visible = area.intersection(bounds)
        let start = ProcessInfo.processInfo.systemUptime
        var pending = Array(page.area.children.reversed()), count = 0
        var buffer = SourceTextBuffer<AXNode>(document: document, candidate: candidate, page: page.url)
        while let node = pending.popLast() {
            count += 1
            guard count <= 1200, pending.count < 2400,
                  ProcessInfo.processInfo.systemUptime - start < 3 else { break }
            let role = node.role
            if role == "AXStaticText" {
                guard let text = staticText(node, inside: visible) else { continue }
                let result = buffer.append(node, text: text) { original in
                    guard ProcessInfo.processInfo.systemUptime - start < 3 else { return nil }
                    return staticText(original, inside: visible)
                }
                switch result {
                case .searching: continue
                case .changed: return nil
                case .verified(let body):
                    guard page.stillCurrent(), page.area.frame == area,
                          NSWorkspace.shared.frontmostApplication?.processIdentifier == page.source.process.pid else { return nil }
                    return Self(body: body, identity: page.window.identity, url: page.url)
                }
            }
            guard !node.isSecure, node.attr("AXHidden") as? Bool != true, node.attr("AXEditable") as? Bool != true,
                  !["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXWebArea", "AXWindow",
                    "AXButton", "AXSheet", "AXDialog", "AXMenu", "AXToolbar"].contains(role) else { continue }
            if let frame = node.frame, !frame.isEmpty, !visible.intersects(frame) { continue }
            pending.append(contentsOf: node.children.reversed())
        }
        return nil
    }
}
