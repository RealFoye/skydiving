import FreefallClient
import FreefallCore
import SwiftUI

typealias P = Theme.Palette
typealias T = Theme.Typography

/// The brand mark: Skydiving's parachute (the name stays DropMark to keep upstream merges small).
struct DropMark: View {
    var size: CGFloat = 16
    var body: some View {
        let g = ParachuteGeometry.self
        ZStack {
            ParachuteLines().stroke(P.ink2, lineWidth: max(0.8, size / 22))
            ParachuteCanopy().fill(Theme.Gradient.body(for: .idle))
            Circle().fill(P.canopyDeep)
                .frame(width: size * g.jumperRadius * 2, height: size * g.jumperRadius * 2)
                .offset(y: size * (g.jumper.y - 0.5))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct Keycap: View {
    let text: String
    var lit = false
    var body: some View {
        Text(text)
            .font(T.mono)
            .foregroundStyle(P.ink2)
            .padding(.horizontal, 6)
            .frame(height: 20)
            .background(RoundedRectangle(cornerRadius: 5).fill(P.surface))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(lit ? P.canopy : P.hairlineStrong, lineWidth: lit ? 1.5 : 0.5))
    }
}

/// Dry-run | Background | Drive | Guide, styled like the mock (white selected segment on a sunken track).
struct ModeSegments: View {
    @Binding var mode: InputMode
    var driveAllowed: Bool
    var body: some View {
        HStack(spacing: 2) {
            ForEach(InputMode.allCases, id: \.self) { m in
                let disabled = m == .drive && !driveAllowed
                Button { if !disabled { mode = m } } label: {
                    Text(m.title)
                        .font(.system(size: 12, weight: mode == m ? .semibold : .regular))
                        .foregroundStyle(mode == m ? OB.actionText : (disabled ? OB.ink2 : OB.ink))
                        .frame(maxWidth: .infinity)
                        .frame(height: 24)
                        .background {
                            if mode == m {
                                RoundedRectangle(cornerRadius: 5).fill(OB.action)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(disabled ? tr("先到设置里打开“允许接管”", "Turn on Allow Take over in Settings first") : m.note)
                .accessibilityLabel(m.title)
                .accessibilityAddTraits(mode == m ? .isSelected : [])
            }
        }
        .padding(2)
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(OB.lineStrong))
        .animation(Theme.Motion.snappy, value: mode)
    }
}

extension InputMode {
    /// Skydiving's own names for the four modes.
    var title: String {
        switch self {
        case .dryRun: return tr("演练", "Rehearse")
        case .background: return tr("后台", "Background")
        case .drive: return tr("接管", "Take over")
        case .guide: return tr("指引", "Show me")
        }
    }
    var note: String {
        switch self {
        case .dryRun: return tr("只预览步骤，不会打开应用、点击或输入。", "Preview only. No apps open, clicks or typing.")
        case .background: return tr("在 App 里替你做，你接着干你的；鼠标不动。", "Acts in your apps while you keep working. Your pointer stays put.")
        case .drive: return tr("用你真实的鼠标和键盘。你一动，就换你来。", "Uses your real mouse and keyboard. Move to take over.")
        case .guide: return tr("讲给你听、指给你看、在屏幕上画。点按由你来，它从不动手。",
                               "Explains, points and draws. You do the clicking; it never acts.")
        }
    }
}

/// 16 pt status glyph for a step or task.
struct StepGlyph: View {
    let status: Step.Status
    var time: Double = 0
    var body: some View {
        ZStack {
            switch status {
            case .done:
                Circle().fill(P.canopySoft)
                Image(systemName: "checkmark").font(.system(size: 7.5, weight: .bold)).foregroundStyle(P.canopy)
            case .active:
                Circle().fill(P.canopySoft)
                Circle().fill(P.canopy).frame(width: 6, height: 6)
                    .opacity(Theme.Motion.reduce ? 1 : 0.5 + 0.5 * cos(time * 4))
            case .waiting:
                Circle().stroke(P.hold, lineWidth: 2).padding(2)
            case .todo:
                Circle().stroke(P.ink3, lineWidth: 1).padding(1.5)
            case .failed:
                Circle().fill(P.cutaway.opacity(0.14))
                Image(systemName: "xmark").font(.system(size: 7, weight: .bold)).foregroundStyle(P.cutaway)
            }
        }
        .frame(width: 16, height: 16)
        .accessibilityHidden(true)
    }
}

struct SectionHeader: View {
    let text: String
    var trailing: AnyView? = nil
    var body: some View {
        HStack {
            Text(text).font(T.caption).foregroundStyle(P.ink3)
            Spacer()
            trailing
        }
    }
}

struct PrimaryButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.button)
                .fill(LinearGradient(colors: [P.canopyHi, configuration.isPressed ? P.canopyDeep : P.canopy], startPoint: .top, endPoint: .bottom)))
            .shadow(color: P.canopy.opacity(0.35), radius: 4, y: 2)
    }
}

struct SecondaryButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(P.ink)
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.button).fill(P.surface))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.button).stroke(P.hairlineStrong, lineWidth: 0.5))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

struct LinkButton: ButtonStyle {
    var color: Color = P.ink2
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(T.callout).foregroundStyle(color).opacity(configuration.isPressed ? 0.6 : 1)
    }
}

/// Switch tinted Canopy in every window state (the system switch greys out
/// in inactive windows, which reads as "off").
struct CanopySwitch: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack {
            configuration.label
            Spacer()
            Button { configuration.isOn.toggle() } label: {
                ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                    Capsule().fill(configuration.isOn ? P.canopy : P.ink.opacity(0.12)).frame(width: 32, height: 19)
                    Circle().fill(.white).shadow(color: .black.opacity(0.2), radius: 1, y: 0.5).frame(width: 17, height: 17).padding(1)
                }
                .animation(Theme.Motion.snappy, value: configuration.isOn)
            }
            .buttonStyle(.plain)
            .accessibilityValue(configuration.isOn ? tr("开", "on") : tr("关", "off"))
        }
    }
}

struct FormHeader: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(T.caption).foregroundStyle(P.ink3) }
}

func formatDuration(_ s: Double) -> String {
    if s < 10 { return String(format: "%.1f s", s) }
    if s < 60 { return String(format: "%.0f s", s) }
    if s < 3600 { return String(format: "%.0f min", s / 60) }
    return String(format: "%.0f h", s / 3600)
}
