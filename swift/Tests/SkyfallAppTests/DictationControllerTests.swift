import AppKit
import SkyfallSession
import Testing
@testable import SkyfallApp

struct DictationKeyTests {
    private let down = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.option.rawValue | 0x40)
    /// The left Option key.
    private let left = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.option.rawValue | 0x20)

    @Test func holdAndLetGo() {
        var watcher = DictationKeyWatcher(.rightOption)
        #expect(watcher.note(isKeyDown: false, keyCode: 61, flags: down) == .pressed)
        #expect(watcher.note(isKeyDown: false, keyCode: 61, flags: []) == .released)
        #expect(watcher.note(isKeyDown: false, keyCode: 61, flags: []) == nil)
    }

    @Test("The key on the other side is another key")
    func otherSide() {
        var watcher = DictationKeyWatcher(.rightOption)
        #expect(watcher.note(isKeyDown: false, keyCode: 58, flags: left) == nil)
        #expect(watcher.note(isKeyDown: false, keyCode: 58, flags: []) == nil)
    }

    @Test("A shortcut or a special character is typing, not dictating")
    func shortcut() {
        var watcher = DictationKeyWatcher(.rightOption)
        #expect(watcher.note(isKeyDown: false, keyCode: 61, flags: down) == .pressed)
        #expect(watcher.note(isKeyDown: true, keyCode: 14, flags: down) == .cancelled)
        #expect(watcher.note(isKeyDown: false, keyCode: 61, flags: []) == nil)
        // Another modifier first: ⌘ and then the key.
        #expect(watcher.note(isKeyDown: false, keyCode: 61, flags: down.union(.command)) == nil)
    }

    @Test func offHearsNothing() {
        var watcher = DictationKeyWatcher(.off)
        #expect(watcher.note(isKeyDown: false, keyCode: 61, flags: down) == nil)
    }
}

@MainActor struct DictationControllerTests {
    private func controller(_ log: Log, hears text: String = "Hello") -> DictationController {
        let it = DictationController(shortest: .milliseconds(20), longest: .seconds(5))
        it.begin = { log.lines.append("begin") }
        it.cancel = { log.lines.append("cancel") }
        it.end = { log.lines.append("end"); return text }
        it.type = { log.lines.append("type \($0)") }
        it.onProblem = { log.lines.append("problem \($0)") }
        return it
    }

    @MainActor final class Log { var lines: [String] = [] }

    @Test func typesWhatWasSaid() async throws {
        let log = Log(), it = controller(log)
        it.note(.pressed)
        try await Task.sleep(for: .milliseconds(40))
        it.note(.released)
        await it.writing?.value
        #expect(log.lines == ["begin", "end", "type Hello"])
        #expect(it.phase == .idle)
    }

    @Test("A slip of the finger and another key type nothing")
    func givesUp() async throws {
        let log = Log(), it = controller(log)
        it.note(.pressed)
        it.note(.released)
        it.note(.pressed)
        try await Task.sleep(for: .milliseconds(40))
        it.note(.cancelled)
        it.note(.released)
        #expect(log.lines == ["begin", "cancel", "begin", "cancel"])
        #expect(it.phase == .idle)
    }

    @Test func saysWhenNothingWasHeard() async throws {
        let log = Log(), it = controller(log, hears: "")
        it.note(.pressed)
        try await Task.sleep(for: .milliseconds(40))
        it.note(.released)
        await it.writing?.value
        #expect(log.lines == ["begin", "end", "problem I didn\u{2019}t hear any words."])
    }

    @Test func saysWhyItCannotStart() async throws {
        let log = Log(), it = controller(log)
        it.begin = { throw DictationError.busy }
        it.note(.pressed)
        #expect(it.phase == .idle)
        for _ in 0..<200 where log.lines.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(log.lines == ["problem \(DictationError.busy)"])
    }

    @Test("A stuck key ends by itself, and the words are kept")
    func stuckKey() async throws {
        let log = Log()
        let it = DictationController(shortest: .milliseconds(10), longest: .milliseconds(30))
        it.end = { "Hello" }
        it.type = { log.lines.append($0) }
        it.note(.pressed)
        for _ in 0..<100 where log.lines.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(log.lines == ["Hello"])
    }
}
