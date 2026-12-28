import Foundation
import SkyfallOnboarding

/// Holding ⌃⌥L: the camera of Lip Reader records while the key is down, and
/// what it read comes back as text. It is never sent: the person reads it in
/// the request field and presses Return.
@MainActor
final class LipHold {
    enum Phase: Equatable { case idle, starting, recording, reading }

    var onPhase: ((Phase) -> Void)?
    var onReading: ((String) -> Void)?
    var onProblem: ((LipReaderError) -> Void)?

    private(set) var phase = Phase.idle {
        didSet { if phase != oldValue { onPhase?(phase) } }
    }
    private let call: () -> LipReaderCall
    private var current: LipReaderCall?

    init(call: @escaping () -> LipReaderCall = { LipReaderCall() }) {
        self.call = call
    }

    func press() {
        guard phase == .idle else { return }
        let mine = call()
        current = mine
        phase = .starting
        Task { [weak self] in
            do {
                try await mine.start()
                guard let self, self.current === mine else { return mine.cancel() }
                self.phase = .recording
            } catch {
                self?.end(mine, error)
            }
        }
    }

    /// Before the camera sees there is nothing to read: that is only the end.
    func release() {
        guard phase == .recording, let mine = current else {
            if phase == .starting { cancel() }
            return
        }
        phase = .reading
        Task { [weak self] in
            do {
                let readings = try await mine.stop()
                guard let self, self.current === mine else { return }
                self.current = nil
                self.phase = .idle
                if let best = readings.first { self.onReading?(best) }
            } catch {
                self?.end(mine, error)
            }
        }
    }

    func cancel() {
        current?.cancel()
        current = nil
        phase = .idle
    }

    private func end(_ mine: LipReaderCall, _ error: any Error) {
        mine.cancel()
        guard current === mine else { return }
        current = nil
        phase = .idle
        guard !(error is CancellationError) else { return }
        onProblem?(error as? LipReaderError ?? LipReaderError(code: "failed", detail: error.localizedDescription))
    }
}
