import AppKit
import Foundation
import SkyfallL10n
import SkyfallSession

/// The key to hold while dictating. Each is a modifier: alone it types
/// nothing, so no app misses it.
enum DictationKey: String, CaseIterable {
    case off, rightOption, rightCommand, function, leftControl

    static let defaultsKey = "skyfall.dictationKey"

    static func saved(in defaults: UserDefaults = .standard) -> DictationKey {
        defaults.string(forKey: defaultsKey).flatMap(Self.init) ?? .off
    }

    func save(in defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.defaultsKey)
    }

    var title: String { title(l10n: .english) }

    func title(l10n: L10n) -> String {
        switch self {
        case .off: l10n.string("dictation.key.off", table: .settings)
        case .rightOption: l10n.string("dictation.key.rightOption", table: .settings)
        case .rightCommand: l10n.string("dictation.key.rightCommand", table: .settings)
        case .function: l10n.string("dictation.key.function", table: .settings)
        case .leftControl: l10n.string("dictation.key.leftControl", table: .settings)
        }
    }

    fileprivate var keyCode: UInt16? {
        switch self {
        case .off: nil
        case .rightOption: 61
        case .rightCommand: 54
        case .function: 63
        case .leftControl: 59
        }
    }

    /// The bit that says this very key is down, not the one on the other side.
    fileprivate var mask: UInt {
        switch self {
        case .off: 0
        case .rightOption: 0x40
        case .rightCommand: 0x10
        case .function: NSEvent.ModifierFlags.function.rawValue
        case .leftControl: 0x1
        }
    }

    fileprivate var modifier: NSEvent.ModifierFlags {
        switch self {
        case .off: []
        case .rightOption: .option
        case .rightCommand: .command
        case .function: .function
        case .leftControl: .control
        }
    }
}

/// Tells a held key from a shortcut: any other key while it is down means that
/// the person is typing, not dictating.
struct DictationKeyWatcher {
    enum Edge { case pressed, released, cancelled }

    var key: DictationKey
    private var isHeld = false

    init(_ key: DictationKey) { self.key = key }

    mutating func note(isKeyDown: Bool, keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Edge? {
        guard let own = key.keyCode else { return nil }
        guard !isKeyDown, keyCode == own else {
            defer { isHeld = false }
            return isHeld ? .cancelled : nil
        }
        if flags.rawValue & key.mask == 0 {
            defer { isHeld = false }
            return isHeld ? .released : nil
        }
        let others = flags.intersection([.command, .control, .option, .shift, .function]).subtracting(key.modifier)
        guard !isHeld, others.isEmpty else { return nil }
        isHeld = true
        return .pressed
    }
}

/// Hold, talk, let go. No AppKit and no microphone here: the app wires both.
///
///   idle --press--> recording --let go--> writing --> idle
///                       +-- another key, or let go at once --> idle
@MainActor
final class DictationController {
    enum Phase { case idle, recording, writing }

    var begin: () throws -> Void = {}
    var end: () async throws -> String = { "" }
    var cancel: () -> Void = {}
    var type: (String) throws -> Void = { _ in }
    var onPhase: (Phase) -> Void = { _ in }
    var onProblem: (String) -> Void = { _ in }

    /// Shorter is a slip of the finger.
    private let shortest: Duration
    private let longest: Duration
    private(set) var phase = Phase.idle
    private var began = ContinuousClock.now
    private var timer: Task<Void, Never>?
    private(set) var writing: Task<Void, Never>?

    init(shortest: Duration = .milliseconds(300), longest: Duration = .seconds(300)) {
        self.shortest = shortest
        self.longest = longest
    }

    func note(_ edge: DictationKeyWatcher.Edge) {
        switch edge {
        case .pressed: press()
        case .released: release()
        case .cancelled: giveUp()
        }
    }

    private func press() {
        guard phase == .idle else { return }
        began = .now
        phase = .recording
        do { try begin() } catch {
            phase = .idle
            // Not for a slip: the key may be on its way to a shortcut.
            timer = after(shortest) { $0.onProblem("\(error)") }
            return
        }
        timer = after(shortest) { me in
            me.onPhase(.recording)
            // A stuck key must not record for ever. What was said is kept.
            me.timer = me.after(me.longest) { $0.release() }
        }
    }

    private func release() {
        guard phase == .recording else { timer?.cancel(); return }
        guard began.duration(to: .now) >= shortest else { return giveUp() }
        timer?.cancel()
        phase = .writing
        onPhase(.writing)
        writing = Task {
            do {
                let text = try await end()
                if text.isEmpty { onProblem("\(DictationError.noWords)") } else { try type(text) }
            } catch { onProblem("\(error)") }
            phase = .idle
            onPhase(.idle)
        }
    }

    private func giveUp() {
        timer?.cancel()
        guard phase == .recording else { return }
        cancel()
        phase = .idle
        onPhase(.idle)
    }

    private func after(_ time: Duration, _ body: @escaping @MainActor (DictationController) -> Void) -> Task<Void, Never> {
        timer?.cancel()
        return Task { [weak self] in
            try? await Task.sleep(for: time)
            guard !Task.isCancelled, let self else { return }
            body(self)
        }
    }
}
