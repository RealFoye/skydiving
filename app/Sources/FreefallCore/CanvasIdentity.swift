import Foundation

/// Short-lived local evidence. Never Codable or included in task history.
public struct CanvasIdentity: Sendable {
    public let process: ProcessIdentity
    private let document: String
    private let title: String

    public init(process: ProcessIdentity, document: String?, title: String) {
        self.process = process
        self.document = document ?? ""
        // Photoshop marks an unsaved edit with a trailing asterisk.
        self.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\s*(?:\*|— (?:Edited|已编辑|已編輯))$"#, with: "", options: .regularExpression)
    }

    public func matches(_ next: CanvasIdentity, sameWindow: Bool) -> Bool {
        guard sameWindow, process == next.process else { return false }
        if !document.isEmpty { return document == next.document }
        return title.isEmpty || title == next.title
    }

    /// All vertices must be inside the same window. A mapped straight
    /// segment between points in a rectangle stays within that rectangle.
    public static func path(_ command: Command, mapping: Mapping?, inside frame: CGRect) -> [CGPoint]? {
        let points: [PathPoint]
        switch command {
        case .stroke(let path): points = path
        case .drag(let x, let y, let endX, let endY):
            points = [PathPoint(x: x, y: y), PathPoint(x: endX, y: endY)]
        default: return []
        }
        guard points.count >= 2, let mapping else { return nil }
        var result = [CGPoint]()
        for p in points {
            guard (0..<mapping.shotW).contains(p.x), (0..<mapping.shotH).contains(p.y) else { return nil }
            let g = mapping.toGlobal(Double(p.x), Double(p.y))
            let global = CGPoint(x: g.x, y: g.y)
            guard frame.contains(global) else { return nil }
            result.append(global)
        }
        return result
    }
}
