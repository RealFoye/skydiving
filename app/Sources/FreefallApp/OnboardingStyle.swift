import AppKit
import FreefallClient
import FreefallCore
import SwiftUI

/// Skydiving's look ("paper at altitude"): warm paper, ink, hairlines; serif
/// headlines, monospaced labels. Colour has three jobs only: sky blue is the agent
/// (and links), red is a risk that needs you, green is done. Every text pair is at
/// least WCAG AA (4.5:1) in light and dark; the colours are hex pairs so the
/// contrast test can check the exact values drawn.
enum OB {
    struct Pair: Equatable { let light: UInt32, dark: UInt32 }

    // Text and surfaces
    static let inkHex = Pair(light: 0x15171B, dark: 0xF1EFE9)
    static let ink2Hex = Pair(light: 0x565C67, dark: 0xA9AEB8)
    /// Paper: the main page.
    static let surfaceHex = Pair(light: 0xF7F5F0, dark: 0x15171B)
    /// Sunken paper: the altimeter column, quiet panels.
    static let cardHex = Pair(light: 0xEFECE4, dark: 0x1E2127)
    /// A selected choice: a faint sky tint under an ink border.
    static let cardOnHex = Pair(light: 0xE8EEFC, dark: 0x1D2740)
    /// Primary buttons and the selected border: ink on paper (inverted in dark mode).
    static let actionHex = Pair(light: 0x15171B, dark: 0xF1EFE9)
    static let actionTextHex = Pair(light: 0xF7F5F0, dark: 0x15171B)
    /// Sky blue text: links, the current step, the agent.
    static let accentTextHex = Pair(light: 0x2456D6, dark: 0x8FB0FF)
    /// Done, allowed.
    static let okHex = Pair(light: 0x0F6E45, dark: 0x4FD39A)
    /// Risk that needs you.
    static let dangerHex = Pair(light: 0xB42828, dark: 0xFF8A8A)
    static let lineHex = Pair(light: 0xDCD8CE, dark: 0x31353D)
    static let lineStrongHex = Pair(light: 0xC4BFB3, dark: 0x454A54)
    /// Kept for older call sites: text on the page.
    static let heroInkHex = Pair(light: 0x15171B, dark: 0xF1EFE9)

    static func color(_ p: Pair) -> Color {
        Color(nsColor: NSColor(name: nil) { app in
            let dark = app.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return NSColor(hex: dark ? p.dark : p.light)
        })
    }

    static let ink = color(inkHex)
    static let ink2 = color(ink2Hex)
    static let surface = color(surfaceHex)
    static let card = color(cardHex)
    static let cardOn = color(cardOnHex)
    static let action = color(actionHex)
    static let actionText = color(actionTextHex)
    static let accentText = color(accentTextHex)
    static let ok = color(okHex)
    static let danger = color(dangerHex)
    static let line = color(lineHex)
    static let lineStrong = color(lineStrongHex)
    static let heroInk = color(heroInkHex)

    /// Text drawn on a background; the contrast test walks this list.
    static let textPairs: [(name: String, text: Pair, on: Pair)] = [
        ("ink on surface", inkHex, surfaceHex), ("ink2 on surface", ink2Hex, surfaceHex),
        ("ink on card", inkHex, cardHex), ("ink2 on card", ink2Hex, cardHex),
        ("ink on selected card", inkHex, cardOnHex), ("ink2 on selected card", ink2Hex, cardOnHex),
        ("accent on surface", accentTextHex, surfaceHex), ("accent on card", accentTextHex, cardHex),
        ("accent on selected card", accentTextHex, cardOnHex),
        ("ok on card", okHex, cardHex), ("ok on surface", okHex, surfaceHex),
        ("danger on surface", dangerHex, surfaceHex),
        ("button text", actionTextHex, actionHex),
    ]

    /// Former sky band stops, now paper tones; the contrast test still checks them.
    static let skyLight: [UInt32] = [0xF7F5F0, 0xEFECE4]
    static let skyDark: [UInt32] = [0x15171B, 0x1E2127]

    static func sky(_ scheme: ColorScheme) -> LinearGradient {
        LinearGradient(colors: (scheme == .dark ? skyDark : skyLight).map { Color(nsColor: NSColor(hex: $0)) },
                       startPoint: .top, endPoint: .bottom)
    }

    // MARK: - Type

    /// Headlines: Songti SC Bold, so the product reads Chinese first.
    static func serif(_ size: CGFloat) -> Font { .custom("STSongti-SC-Bold", size: size) }
    /// Labels, numbers, altitudes: monospaced, like an instrument.
    static func mono(_ size: CGFloat, _ weight: Font.Weight = .medium) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }

    // MARK: - WCAG

    static func luminance(_ hex: UInt32) -> Double {
        func ch(_ v: UInt32) -> Double {
            let c = Double(v) / 255
            return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * ch((hex >> 16) & 0xFF) + 0.7152 * ch((hex >> 8) & 0xFF) + 0.0722 * ch(hex & 0xFF)
    }

    static func contrast(_ a: UInt32, _ b: UInt32) -> Double {
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }
}

extension NSColor {
    convenience init(hex: UInt32) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

// MARK: - VoiceOver

/// What the onboarding views gave VoiceOver while rendering. Tests turn it on,
/// render each screen and check that every control has a label and a hint.
@MainActor
enum OBAccessibilityLog {
    struct Entry: Equatable { let label: String; let hint: String?; let control: Bool }
    static var recording = false
    static var entries: [Entry] = []
}

extension View {
    /// A control: label and hint for VoiceOver (and the onboarding accessibility test).
    @MainActor
    func obControl(_ label: String, hint: String, value: String? = nil) -> some View {
        if OBAccessibilityLog.recording { OBAccessibilityLog.entries.append(.init(label: label, hint: hint, control: true)) }
        return accessibilityLabel(label).accessibilityHint(hint).accessibilityValue(value ?? "")
    }

    /// Something VoiceOver reads that is not a control (a heading, a status).
    @MainActor
    func obLabel(_ label: String) -> some View {
        if OBAccessibilityLog.recording { OBAccessibilityLog.entries.append(.init(label: label, hint: nil, control: false)) }
        return accessibilityLabel(label)
    }
}

// MARK: - Buttons

struct OBPrimaryButton: ButtonStyle {
    @Environment(\.isEnabled) var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13.5, weight: .semibold))
            .foregroundStyle(OB.actionText)
            .padding(.horizontal, 18)
            .frame(minHeight: 34)
            .background(RoundedRectangle(cornerRadius: 6).fill(OB.action))
            .opacity(enabled ? (configuration.isPressed ? 0.8 : 1) : 0.35)
            .contentShape(RoundedRectangle(cornerRadius: 6))
    }
}

struct OBSecondaryButton: ButtonStyle {
    @Environment(\.isEnabled) var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(OB.ink)
            .padding(.horizontal, 14)
            .frame(minHeight: 32)
            .background(RoundedRectangle(cornerRadius: 6).fill(OB.surface))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(OB.lineStrong, lineWidth: 1))
            .opacity(enabled ? (configuration.isPressed ? 0.7 : 1) : 0.4)
            .contentShape(RoundedRectangle(cornerRadius: 6))
    }
}

/// Quiet text button (Back, Skip, links).
struct OBTextButton: ButtonStyle {
    var accent = false
    @Environment(\.isEnabled) var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(accent ? OB.accentText : OB.ink2)
            .padding(.vertical, 6).padding(.horizontal, 4)
            .opacity(enabled ? (configuration.isPressed ? 0.6 : 1) : 0.4)
            .contentShape(Rectangle())
    }
}

/// A selectable choice: icon, title, one line, and who gets the data. The
/// selected one has an ink border and a "Selected" mark, not colour alone.
struct OBChoiceCard: View {
    let icon: String
    let title: String
    let line: String
    var footnote: String?
    let selected: Bool
    var enabled = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 9) {
                    Image(systemName: icon).font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(selected ? OB.actionText : OB.ink)
                        .frame(width: 24, height: 24)
                        .background(RoundedRectangle(cornerRadius: 5).fill(selected ? OB.action : OB.card))
                        .accessibilityHidden(true)
                    Text(title).font(.system(size: 14.5, weight: .semibold)).foregroundStyle(OB.ink)
                    Spacer(minLength: 4)
                    if selected {
                        Text(tr("已选", "Selected")).font(OB.mono(11, .semibold)).foregroundStyle(OB.ink)
                    }
                }
                Text(line).font(.system(size: 12.5)).foregroundStyle(OB.ink2).fixedSize(horizontal: false, vertical: true)
                if let footnote {
                    Text(footnote).font(OB.mono(11, .medium)).foregroundStyle(OB.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 7).fill(selected ? OB.cardOn : OB.surface))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(selected ? OB.action : OB.line, lineWidth: selected ? 1.6 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 7))

        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .obControl(title, hint: [line, footnote].compactMap { $0 }.joined(separator: tr("。", ". ")),
                   value: selected ? tr("已选", "Selected") : tr("未选", "Not selected"))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

/// A two to four way choice drawn as one joined strip (pure SwiftUI so it renders to PNG).
struct OBSegments<V: Hashable>: View {
    let label: String
    let options: [(value: V, title: String)]
    @Binding var selection: V
    var enabled = true
    var compact = false

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options.indices, id: \.self) { i in
                let o = options[i]
                let on = o.value == selection
                if i > 0 { Rectangle().fill(OB.line).frame(width: 1).accessibilityHidden(true) }
                Button { selection = o.value } label: {
                    Text(o.title).font(.system(size: compact ? 11.5 : 12.5, weight: on ? .semibold : .regular))
                        .foregroundStyle(on ? OB.actionText : OB.ink)
                        .padding(.horizontal, compact ? 7 : 11).frame(minHeight: compact ? 25 : 28)
                        .background(Rectangle().fill(on ? OB.action : OB.surface))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .obControl("\(label): \(o.title)", hint: tr("选择“\(o.title)”", "Choose \(o.title) for \(label.lowercased())"),
                           value: on ? tr("已选", "Selected") : tr("未选", "Not selected"))
                .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(OB.lineStrong, lineWidth: 1))
        .fixedSize()
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.5)
    }
}

/// On/off switch with the word next to it, never colour alone.
struct OBSwitch: View {
    let title: String
    var detail: String?
    @Binding var isOn: Bool
    var hint: String

    var body: some View {
        Button { isOn.toggle() } label: {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(OB.ink)
                    if let detail {
                        Text(detail).font(.system(size: 12.5)).foregroundStyle(OB.ink2).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                Text(isOn ? tr("开", "On") : tr("关", "Off")).font(OB.mono(11, .semibold)).foregroundStyle(OB.ink2)
                ZStack(alignment: isOn ? .trailing : .leading) {
                    Capsule().fill(isOn ? OB.action : OB.lineStrong).frame(width: 34, height: 20)
                    Circle().fill(OB.surface).frame(width: 16, height: 16).padding(2)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .obControl(title, hint: hint, value: isOn ? tr("开", "On") : tr("关", "Off"))
        .accessibilityAddTraits(.isButton)
    }
}

/// "● On" in green, or "○ Off": a dot and a word, never colour alone.
struct OBStatusTag: View {
    let on: Bool
    var onText = tr("开", "On")
    var offText = tr("关", "Off")
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: on ? "circle.fill" : "circle").font(.system(size: 7, weight: .bold))
            Text(on ? onText : offText).font(OB.mono(11.5, .semibold))
        }
        .foregroundStyle(on ? OB.ok : OB.ink2)
        .frame(minHeight: 24)
    }
}

struct OBKeycap: View {
    let text: String
    var body: some View {
        Text(text).font(OB.mono(13, .semibold)).foregroundStyle(OB.ink)
            .padding(.horizontal, 9).frame(minWidth: 34, minHeight: 28)
            .background(RoundedRectangle(cornerRadius: 5).fill(OB.surface))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(OB.lineStrong, lineWidth: 1))
            .overlay(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 1).fill(OB.lineStrong).frame(height: 2).padding(.horizontal, 3).offset(y: -1)
            }
    }
}

/// A hairline, the paper's only divider.
struct OBRule: View {
    var strong = false
    var body: some View {
        Rectangle().fill(strong ? OB.lineStrong : OB.line).frame(height: 1).accessibilityHidden(true)
    }
}

/// The parachute mark, drawn from ParachuteGeometry.
struct OBChute: View {
    var size: CGFloat = 22
    var body: some View {
        let g = ParachuteGeometry.self
        ZStack {
            ParachuteLines().stroke(OB.ink, lineWidth: max(0.9, size / 22))
            ParachuteCanopy().fill(Color(nsColor: NSColor(hex: 0x2F6BFF)))
            Circle().fill(OB.ink)
                .frame(width: size * g.jumperRadius * 2, height: size * g.jumperRadius * 2)
                .offset(y: size * (g.jumper.y - 0.5))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// One preference shared by setup and settings. The test renderer pins the
/// effective language without touching the user's preferences.
struct OBLanguagePicker: View {
    @ObservedObject private var language = LanguageStore.shared
    var compact = false

    var body: some View {
        OBSegments(label: tr("界面语言", "Language"),
                   options: UILanguageChoice.allCases.map { choice in
                       (choice, compact && choice == .system ? tr("系统", "System") : choice.title)
                   },
                   selection: Binding(get: { Lang.override ?? language.choice }, set: language.set),
                   compact: compact)
    }
}
