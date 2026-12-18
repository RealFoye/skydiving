import CoreGraphics
import Foundation
import FreefallCore
import ImageIO
import Vision

/// Built-in offline macOS Vision OCR fallback for apps with sparse or missing
/// Accessibility trees (e.g., custom-drawn apps, canvases, chat clients).
///
/// Privacy invariants:
/// - Runs 100% offline via Apple's system Vision framework (no downloads, no network).
/// - Strictly skips any recognized text box that overlaps a secure password field rect.
public enum ScreenOCR {
    /// Trigger OCR fallback when an AX query yields fewer than this many elements.
    public static let sparseAXThreshold = 3

    /// Map Quartz global secure-field rectangles into frame pixel rectangles
    /// (expanded slightly so characters near a field border are never read).
    public static func securePixelRects(globalRects: [CGRect], mapping: Mapping) -> [CGRect] {
        guard mapping.display.widthPt > 0, mapping.display.heightPt > 0 else { return [] }
        let sx = Double(mapping.shotW) / mapping.display.widthPt
        let sy = Double(mapping.shotH) / mapping.display.heightPt
        return globalRects.compactMap { g in
            let x = (Double(g.minX) - mapping.display.x) * sx
            let y = (Double(g.minY) - mapping.display.y) * sy
            let w = Double(g.width) * sx
            let h = Double(g.height) * sy
            let rect = CGRect(x: x, y: y, width: w, height: h).insetBy(dx: -4, dy: -4)
            let bounds = CGRect(x: 0, y: 0, width: mapping.shotW, height: mapping.shotH)
            let clipped = rect.intersection(bounds)
            return clipped.isNull || clipped.isEmpty ? nil : clipped
        }
    }

    public static func recognize(
        jpeg: Data,
        excludingSecureRects: [CGRect] = [],
        allowedRects: [CGRect]? = nil,
        limit: Int = 40
    ) -> [AXElementInfo] {
        guard let src = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return [] }
        return recognize(image: image, excludingSecureRects: excludingSecureRects, allowedRects: allowedRects, limit: limit)
    }

    public static func recognize(
        image: CGImage,
        excludingSecureRects: [CGRect] = [],
        allowedRects: [CGRect]? = nil,
        limit: Int = 40
    ) -> [AXElementInfo] {
        guard limit > 0, image.width > 0, image.height > 0 else { return [] }
        if let allowed = allowedRects, allowed.isEmpty { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["zh-Hans", "en-US"]

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return []
        }
        guard let observations = request.results, !observations.isEmpty else { return [] }

        let width = Double(image.width)
        let height = Double(image.height)
        var found: [AXElementInfo] = []
        found.reserveCapacity(min(observations.count, limit))

        for obs in observations {
            guard let top = obs.topCandidates(1).first else { continue }
            let text = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let b = obs.boundingBox  // Vision uses normalized bottom-left origin
            let px = max(0, Int((b.minX * width).rounded(.down)))
            let py = max(0, Int(((1.0 - b.maxY) * height).rounded(.down)))
            let pw = max(1, min(image.width - px, Int((b.width * width).rounded(.up))))
            let ph = max(1, min(image.height - py, Int((b.height * height).rounded(.up))))
            let rect = CGRect(x: px, y: py, width: pw, height: ph)
            if let allowed = allowedRects {
                let center = CGPoint(x: rect.midX, y: rect.midY)
                if !allowed.contains(where: { $0.contains(center) }) {
                    continue
                }
            }
            if excludingSecureRects.contains(where: { $0.intersects(rect) }) {
                continue
            }
            found.append(AXElementInfo(role: "OCRText", title: String(text.prefix(120)), x: px, y: py, w: pw, h: ph))
        }

        found.sort { a, b in
            if abs(a.y - b.y) > 8 { return a.y < b.y }
            return a.x < b.x
        }
        return Array(found.prefix(limit))
    }
}
