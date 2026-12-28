import Darwin
import Foundation
@testable import SkyfallApp
@testable import SkyfallOnboarding
import Testing

/// Answers like Lip Reader, on a socket of its own.
private final class FakeReader: @unchecked Sendable {
    let path = NSTemporaryDirectory() + "lip-\(UUID().uuidString.prefix(8)).sock"
    private let answers: [String: String]
    private let lock = NSLock()
    private var heardLines: [String] = []
    private var listener: Int32 = -1
    private var gone = false
    var heard: [String] { lock.withLock { heardLines } }
    var hungUp: Bool { lock.withLock { gone } }

    init(_ answers: [String: String]) { self.answers = answers }

    func open() {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        listen(listener, 4)
        let listener = listener
        Thread.detachNewThread { [self] in
            while case let client = accept(listener, nil, nil), client >= 0 {
                var piece = [UInt8](repeating: 0, count: 512)
                while case let count = recv(client, &piece, piece.count, 0), count > 0 {
                    let line = String(decoding: piece[0..<count], as: UTF8.self).trimmingCharacters(in: .newlines)
                    lock.withLock { heardLines.append(line) }
                    // No answer: it is still starting the camera.
                    guard let answer = answers[line] else { continue }
                    _ = send(client, answer + "\n", answer.utf8.count + 1, 0)
                }
                close(client)
                lock.withLock { gone = true }
            }
        }
    }

    deinit {
        if listener >= 0 { close(listener) }
        unlink(path)
    }
}

private let start = #"{"do":"start"}"#, stop = #"{"do":"stop"}"#

@MainActor
@Suite(.serialized) struct LipHoldTests {
    private func hold(_ reader: FakeReader, launch: @escaping @Sendable () async throws -> Void = {}) -> LipHold {
        let path = reader.path
        return LipHold { LipReaderCall(path: path, launch: launch) }
    }

    private func until(_ what: @autoclosure () -> Bool) async throws {
        for _ in 0..<600 where !what() { try await Task.sleep(for: .milliseconds(5)) }
        #expect(what())
    }

    @Test func aHoldGivesTheBestReadingAndHangsUp() async throws {
        let reader = FakeReader([
            start: #"{"recording":true}"#,
            stop: #"{"readings":[{"text":"open safari","score":-0.2},{"text":"open so far","score":-0.9}]}"#,
        ])
        reader.open()
        let hold = hold(reader)
        var read: [String] = [], phases: [LipHold.Phase] = []
        hold.onReading = { read.append($0) }
        hold.onPhase = { phases.append($0) }
        hold.press()
        hold.press()
        try await until(hold.phase == .recording)
        hold.release()
        try await until(hold.phase == .idle)
        #expect(read == ["open safari"])
        #expect(phases == [.starting, .recording, .reading, .idle])
        #expect(reader.heard == [start, stop])
        try await until(reader.hungUp)
    }

    @Test func lettingGoTooEarlyHangsUpAndSaysNothing() async throws {
        let reader = FakeReader([:])
        reader.open()
        let hold = hold(reader)
        var problems = 0
        hold.onProblem = { _ in problems += 1 }
        hold.press()
        try await until(reader.heard == [start])
        hold.release()
        #expect(hold.phase == .idle)
        try await until(reader.hungUp)
        #expect(problems == 0)
    }

    @Test func startsTheAppWhenItIsNotRunning() async throws {
        let reader = FakeReader([start: #"{"recording":true}"#])
        let hold = hold(reader) { reader.open() }
        hold.press()
        try await until(hold.phase == .recording)
        hold.cancel()
        try await until(reader.hungUp)
    }

    @Test func saysWhyItCannot() async throws {
        for (answer, code) in [
            (#"{"error":"No model","code":"not_set_up"}"#, "not_set_up"),
            (#"{"error":"No","code":"not_allowed"}"#, "not_allowed"),
            ("nonsense", "not_running"),
        ] {
            let reader = FakeReader([start: answer])
            reader.open()
            let hold = hold(reader)
            var problems: [String] = []
            hold.onProblem = { problems.append($0.code) }
            hold.press()
            try await until(hold.phase == .idle)
            #expect(problems == [code])
        }
    }

    @Test func withoutTheAppItSaysSo() async throws {
        let hold = hold(FakeReader([:])) { throw LipReaderError(code: "not_running", detail: "") }
        var problems: [String] = []
        hold.onProblem = { problems.append($0.code) }
        hold.press()
        try await until(!problems.isEmpty)
        #expect(problems == ["not_running"] && hold.phase == .idle)
    }

    @Test func isOffUntilThePersonTurnsItOn() throws {
        let name = NSTemporaryDirectory() + "lips-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let lips = LipReading(defaults: defaults, find: { nil })
        var changes = 0
        lips.changed = { changes += 1 }
        #expect(!lips.isOn && !lips.isInstalled)
        lips.set(true)
        lips.set(true)
        #expect(changes == 1 && LipReading(defaults: defaults, find: { nil }).isOn)
    }
}
