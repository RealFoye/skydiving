import Foundation

/// The first-run flow as a pure state machine, so its gates are tested.
///
/// Seven steps, one idea each. Two are gates that Skip never passes:
/// - `share`: the disclosure (what is sent, and to whom). Nothing moves past
///   it until the consent covers every company that would receive data.
/// - `permissions`: Accessibility, Screen Recording, Microphone. Skip lands on
///   it so the live check is always shown; Continue works without a grant,
///   because macOS cannot be forced and each one can be turned on later.
/// The only step that may send a frame (the dry run on your own screen in
/// `firstTry`) comes after both, and needs the consent at that moment.
public enum OnboardingStep: Int, CaseIterable, Sendable, Comparable {
    case welcome, model, share, permissions, voice, modes, firstTry

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    /// The short name on the setup altimeter.
    public var name: String {
        switch self {
        case .welcome: return tr("离机 · 欢迎", "Exit · Welcome")
        case .model: return tr("选一个模型", "Pick a model")
        case .share: return tr("数据去哪里", "Where data goes")
        case .permissions: return tr("系统权限", "Permissions")
        case .voice: return tr("说话", "Voice")
        case .modes: return tr("四种工作方式", "Four ways to work")
        case .firstTry: return tr("着陆 · 试一次", "Landing · First try")
        }
    }

    /// Setup is one jump: each step is lower on the altimeter, 0 m is landing.
    public var altitude: Int { [4000, 3400, 2800, 2200, 1600, 1000, 0][rawValue] }

    /// Skip never moves past a gate.
    public var isGate: Bool { self == .share || self == .permissions }
}

public struct OnboardingFlow: Equatable, Sendable {
    /// What the app knows right now. Read fresh on every move.
    public struct Facts: Equatable, Sendable {
        /// The accepted consent covers everyone who would receive data now
        /// (`AppState.disclosureAccepted`).
        public var consentCovered: Bool
        public init(consentCovered: Bool) { self.consentCovered = consentCovered }
    }

    public private(set) var step: OnboardingStep
    /// Steps shown at least once.
    public private(set) var seen: Set<OnboardingStep>
    public private(set) var finished = false

    public init(step: OnboardingStep = .welcome) {
        self.step = step
        seen = [step]
    }

    public static let count = OnboardingStep.allCases.count

    /// "Step 3 of 7" / "第 3 步，共 7 步".
    public var position: String { tr("第 \(step.rawValue + 1) 步，共 \(Self.count) 步", "Step \(step.rawValue + 1) of \(Self.count)") }

    public var canGoBack: Bool { step != .welcome && !finished }

    /// Skip is offered on every step except the gates, the welcome (one
    /// button) and the last step (Done already finishes).
    public var canSkip: Bool { !step.isGate && step != .welcome && step != .firstTry && !finished }

    /// May the user leave this step forward?
    public func canContinue(_ f: Facts) -> Bool {
        guard !finished else { return false }
        switch step {
        case .share: return f.consentCovered
        case .firstTry: return canFinish(f)
        default: return true
        }
    }

    /// May anything be sent (a frame, audio, a request to the model)? Only
    /// after the share step was shown and with the consent covering everyone.
    public func maySend(_ f: Facts) -> Bool {
        f.consentCovered && seen.contains(.share) && step > .share
    }

    /// Done needs the consent and the permissions page shown once.
    public func canFinish(_ f: Facts) -> Bool {
        f.consentCovered && seen.contains(.share) && seen.contains(.permissions)
    }

    /// Can a step be entered from here with these facts? Everything after the
    /// share step needs the consent.
    public func canEnter(_ s: OnboardingStep, _ f: Facts) -> Bool {
        s <= .share || (f.consentCovered && seen.contains(.share))
    }

    private mutating func go(_ s: OnboardingStep) {
        step = s
        seen.insert(s)
    }

    /// Continue. On the last step it finishes. Returns false when refused.
    @discardableResult
    public mutating func next(_ f: Facts) -> Bool {
        guard canContinue(f) else { return false }
        guard let n = OnboardingStep(rawValue: step.rawValue + 1) else {
            finished = true
            return true
        }
        guard canEnter(n, f) else { return false }
        go(n)
        return true
    }

    @discardableResult
    public mutating func back() -> Bool {
        guard canGoBack, let p = OnboardingStep(rawValue: step.rawValue - 1) else { return false }
        go(p)
        return true
    }

    /// Where Skip goes: the next gate, else the last step. Never past a gate.
    public func skipTarget(_ f: Facts) -> OnboardingStep? {
        guard canSkip else { return nil }
        return OnboardingStep.allCases.first { $0 > step && $0.isGate } ?? .firstTry
    }

    @discardableResult
    public mutating func skip(_ f: Facts) -> Bool {
        guard let target = skipTarget(f), canEnter(target, f) else { return false }
        go(target)
        return true
    }

    /// A flow that reached `step` through every step before it, with the
    /// consent given (screenshots and previews).
    public static func walked(to step: OnboardingStep) -> OnboardingFlow {
        var f = OnboardingFlow()
        while f.step < step, f.next(Facts(consentCovered: true)) {}
        return f
    }
}
