import SwiftUI

/// Skydiving's mark: a parachute. Coordinates are fractions of a square, y down,
/// shared by the brand mark, the menu-bar icon and scripts/make_icon.swift.
public enum ParachuteGeometry {
    /// Hem points of the canopy, left to right, all at `hemY`.
    public static let hemX: [CGFloat] = [0.08, 0.29, 0.5, 0.71, 0.92]
    public static let hemY: CGFloat = 0.46
    /// How far each scallop of the hem rises.
    public static let scallop: CGFloat = 0.10
    /// Where the lines meet, and the jumper below them.
    public static let hub = CGPoint(x: 0.5, y: 0.74)
    public static let jumper = CGPoint(x: 0.5, y: 0.85)
    public static let jumperRadius: CGFloat = 0.08

    /// Canopy outline in a rect.
    public static func canopy(in r: CGRect) -> Path {
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: r.minX + x * r.width, y: r.minY + y * r.height) }
        var p = Path()
        p.move(to: pt(hemX[0], hemY))
        p.addCurve(to: pt(0.5, 0.08), control1: pt(0.08, 0.22), control2: pt(0.27, 0.08))
        p.addCurve(to: pt(0.92, hemY), control1: pt(0.73, 0.08), control2: pt(0.92, 0.22))
        for i in stride(from: hemX.count - 1, to: 0, by: -1) {
            let a = hemX[i], b = hemX[i - 1]
            p.addQuadCurve(to: pt(b, hemY), control: pt((a + b) / 2, hemY - scallop))
        }
        p.closeSubpath()
        return p
    }

    /// Suspension lines from the outer and inner hem points to the hub.
    public static func lines(in r: CGRect) -> Path {
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: r.minX + x * r.width, y: r.minY + y * r.height) }
        var p = Path()
        for x in [hemX[0], hemX[1], hemX[3], hemX[4]] {
            p.move(to: pt(x, hemY))
            p.addLine(to: pt(hub.x, hub.y))
        }
        return p
    }
}

public struct ParachuteCanopy: Shape {
    public init() {}
    public func path(in rect: CGRect) -> Path { ParachuteGeometry.canopy(in: rect) }
}

public struct ParachuteLines: Shape {
    public init() {}
    public func path(in rect: CGRect) -> Path { ParachuteGeometry.lines(in: rect) }
}
