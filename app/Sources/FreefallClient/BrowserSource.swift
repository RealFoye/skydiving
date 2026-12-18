import AppKit
import ApplicationServices
import FreefallCore

/// A browser picker contains app identities only. Window and page attributes
/// are inspected only when the user explicitly asks to import one URL.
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

/// The web area, not browser chrome, supplies the URL. Do not inspect an
/// address/search bar, AXValue, cookies, current selection, or page content.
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
