import AppKit
import FreefallClient
import FreefallCore
import SwiftUI

// The practice stage for the first try: a small app drawn on the page, and the
// agent's pointer doing the search. Decorative; every fact is also in text.

private let card = Color(nsColor: NSColor(hex: 0xFFFFFF))
private let ink = Color(nsColor: NSColor(hex: 0x15171B))
private let ink2 = Color(nsColor: NSColor(hex: 0x565C67))
private let hairline = Color(nsColor: NSColor(hex: 0xDCD8CE))
private let sky = Color(nsColor: NSColor(hex: 0x2F6BFF))
private let paper = Color(nsColor: NSColor(hex: 0xF7F5F0))
private let done = Color(nsColor: NSColor(hex: 0x0F6E45))

/// The practice directory with the agent doing the search (first try).
struct PracticeStage: View {
    let phase: GuidePhase

    static let size = CGSize(width: 520, height: 150)
    // Stage coordinates: the card's search field and button
    // (top padding 14, header 17, gap 10, field 28 high).
    static let cardFrame = CGRect(x: 0, y: 14, width: 360, height: 120)
    static let fieldWidth: CGFloat = 210
    static let field = CGPoint(x: 16 + 140, y: 14 + 14 + 17 + 10 + 14)
    /// Near the button's right edge, so the pointer does not hide its label.
    static let search = CGPoint(x: 16 + fieldWidth + 8 + 60, y: 14 + 14 + 17 + 10 + 20)
    static let rest = CGPoint(x: 470, y: 112)

    var query: String { phase.rawValue >= GuidePhase.typing.rawValue ? "Jev" : "" }
    var result: String {
        phase == .done ? tr("Jev 的结果：Jev Lindqvist", "Results for Jev: Jev Lindqvist") : tr("还没搜", "No search yet")
    }

    var target: CGPoint {
        switch phase {
        case .idle, .asked: return Self.rest
        case .clickField, .typing: return Self.field
        case .pressSearch, .done: return Self.search
        }
    }

    var buddy: BuddyState {
        switch phase {
        case .idle: return .idle
        case .asked: return .thinking
        case .clickField, .typing, .pressSearch: return .working
        case .done: return .done
        }
    }

    var fieldOn: Bool { phase == .clickField || phase == .typing }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 5) {
                    ForEach(0..<3, id: \.self) { _ in Circle().stroke(hairline, lineWidth: 1).frame(width: 8, height: 8) }
                    Text(tr("练习：通讯录", "Practice: Directory")).font(OB.mono(11.5, .semibold)).foregroundStyle(ink2)
                        .padding(.leading, 8)
                }
                .frame(height: 17)
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(ink2)
                        Text(query.isEmpty ? tr("搜人名", "Search people") : query).font(.system(size: 13))
                            .foregroundStyle(query.isEmpty ? ink2 : ink)
                        Spacer()
                    }
                    .padding(.horizontal, 9).frame(width: Self.fieldWidth, height: 28)
                    .background(RoundedRectangle(cornerRadius: 5).fill(card))
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(fieldOn ? sky : hairline, lineWidth: fieldOn ? 2 : 1))
                    Text(tr("搜索", "Search")).font(.system(size: 13, weight: .semibold)).foregroundStyle(paper)
                        .frame(width: 80, height: 28)
                        .background(RoundedRectangle(cornerRadius: 5).fill(ink))
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(phase == .pressSearch ? sky : .clear, lineWidth: 2)
                            .padding(-3))
                }
                HStack(spacing: 6) {
                    if phase == .done { Image(systemName: "circle.fill").font(.system(size: 6)).foregroundStyle(done) }
                    Text(result).font(OB.mono(11.5)).foregroundStyle(phase == .done ? done : ink2)
                }
            }
            .padding(.horizontal, 16).padding(.top, 14)
            .frame(width: Self.cardFrame.width, height: Self.cardFrame.height, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 8).fill(card))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(hairline, lineWidth: 1))
            .offset(x: Self.cardFrame.minX, y: Self.cardFrame.minY)

            if phase == .asked {
                Text(tr("\u{201C}在通讯录里搜一下 Jev\u{201D}", "\u{201C}Search the directory for Jev\u{201D}"))
                    .font(.system(size: 12.5, weight: .semibold)).foregroundStyle(ink)
                    .padding(.horizontal, 11).frame(height: 30)
                    .background(RoundedRectangle(cornerRadius: 6).fill(card))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(hairline, lineWidth: 1))
                    .fixedSize()
                    .frame(width: Self.size.width, alignment: .trailing)
                    .offset(y: 6)
            }
            // The pointer's tip sits on the target.
            BuddyView(state: buddy).scaleEffect(1.4)
                .frame(width: 28, height: 28)
                .offset(x: target.x - 4, y: target.y - 4)
            if phase.running && phase != .asked {
                Text(phase.caption).font(.system(size: 12, weight: .semibold)).foregroundStyle(paper)
                    .padding(.horizontal, 10).frame(height: 24)
                    .background(RoundedRectangle(cornerRadius: 5).fill(ink))
                    .fixedSize()
                    .offset(x: target.x + 26, y: target.y + 20)
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .environment(\.colorScheme, .light)
    }
}
