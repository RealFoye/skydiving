import Foundation

/// A volatile hypothesis is a replacement, not an instruction. Only the
/// recognizer's separately delivered full result may begin a review.
public struct SpeechCaption: Equatable, Sendable {
    public enum Phase: Equatable, Sendable { case listening, decoding, review, editing }
    public let id: UUID
    public private(set) var phase: Phase = .listening
    public private(set) var stable = ""
    public private(set) var tentative = ""
    public private(set) var requiresReview = false
    public var text: String { stable + tentative }
    public var isFinal: Bool { phase == .review || phase == .editing }

    public init(id: UUID) { self.id = id }

    public mutating func update(id: UUID, stable: String, tentative: String) {
        guard self.id == id, phase == .listening else { return }
        self.stable = stable
        self.tentative = tentative
    }

    public mutating func release() {
        guard phase == .listening else { return }
        phase = .decoding
    }

    @discardableResult
    public mutating func finish(id: UUID, text: String, review: Bool) -> Bool {
        guard id == self.id, phase == .decoding else { return false }
        stable = text
        tentative = ""
        requiresReview = review
        phase = .review
        return true
    }

    public mutating func edit() {
        guard isFinal else { return }
        requiresReview = true
        phase = .editing
    }

    public mutating func replace(_ words: String) {
        if phase == .editing { stable = words }
    }

    public func result(for id: UUID, explicit: Bool) -> String? {
        guard self.id == id, isFinal, explicit || !requiresReview else { return nil }
        let result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? nil : result
    }

    /// AppKit coordinates. Prefer the lower edge, then flip rather than
    /// clipping the Cancel button underneath the Dock.
    public static func origin(bar: CGRect, size: CGSize, work: CGRect) -> CGPoint {
        let below = bar.minY - size.height - 6
        let y = below >= work.minY ? below : bar.maxY + 6
        let x = bar.midX - size.width / 2
        return CGPoint(x: max(work.minX, min(x, work.maxX - size.width)),
                       y: max(work.minY, min(y, work.maxY - size.height)))
    }
}
