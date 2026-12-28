import AppKit
import Darwin
import SkyfallL10n
import SwiftUI

// ---------------------------------------------------------------------------
// Lip reading, for asking without a sound. Off until the person sets it up.
//
// The camera, the model and the learning are in another app, Lip Reader
// (https://github.com/Fe2-O3/lip-reader). Skyfall asks it over a Unix socket
// and gets text: it needs no camera permission, no model and no new package.
// ---------------------------------------------------------------------------

/// What the person chose. Nothing chosen yet counts as off.
@MainActor
public final class LipReading: ObservableObject {
    public static let defaultsKey = "skyfall.lipReading"
    public nonisolated static let bundleID = "io.github.fe2-o3.lip-reader"
    public static let page = URL(string: "https://github.com/Fe2-O3/lip-reader")!

    @Published public private(set) var isOn: Bool
    @Published public private(set) var isInstalled: Bool
    /// The shortcut comes and goes with it.
    public var changed: (() -> Void)?

    private let defaults: UserDefaults
    private let find: () -> URL?

    public init(
        defaults: UserDefaults = .standard,
        find: @escaping () -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: LipReading.bundleID) }
    ) {
        self.defaults = defaults
        self.find = find
        isOn = defaults.bool(forKey: Self.defaultsKey)
        isInstalled = find() != nil
    }

    public func set(_ on: Bool) {
        guard on != isOn else { return }
        isOn = on
        defaults.set(on, forKey: Self.defaultsKey)
        changed?()
    }

    /// It may have been installed while the window was open.
    public func look() {
        let now = find() != nil
        if now != isInstalled { isInstalled = now }
    }

    /// On, and its own walkthrough; or the page to get it from.
    public func setUp() {
        look()
        guard let app = find() else {
            NSWorkspace.shared.open(Self.page)
            return
        }
        set(true)
        NSWorkspace.shared.openApplication(at: app, configuration: .init())
    }

    /// Starts it without a window, for a request.
    public nonisolated static func launch() async throws {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            throw LipReaderError(code: "not_running", detail: "")
        }
        let how = NSWorkspace.OpenConfiguration()
        how.activates = false
        how.arguments = ["--background"]
        _ = try await NSWorkspace.shared.openApplication(at: app, configuration: how)
    }
}

/// The offer, in setup and in Settings.
public struct LipReadingRow: View {
    @ObservedObject var lips: LipReading
    let l10n: L10n
    let skip: (() -> Void)?

    /// Setup offers to skip it.
    public init(lips: LipReading, l10n: L10n, skip: (() -> Void)? = nil) {
        self.lips = lips
        self.l10n = l10n
        self.skip = skip
    }

    private func string(_ key: String) -> String { l10n.string(key, table: .onboarding) }

    public var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(string("lips.title")).font(.system(size: 13, weight: .medium))
                Text(string(lips.isOn ? "lips.on" : lips.isInstalled ? "lips.detail" : "lips.get.detail"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if let skip, !lips.isOn { Button(string("lips.skip"), action: skip).fixedSize() }
            if lips.isOn { Button(string("lips.off")) { lips.set(false) }.fixedSize() }
            Button(string(lips.isInstalled ? (lips.isOn ? "lips.practise" : "lips.setUp") : "lips.get")) { lips.setUp() }.fixedSize()
        }
        .controlSize(.small)
        .onAppear { lips.look() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in lips.look() }
    }
}

public struct LipReaderError: Error, Equatable {
    /// `not_running`, `not_set_up`, `not_allowed`, or `failed` with why in `detail`.
    public var code: String
    public var detail: String

    public init(code: String, detail: String) {
        self.code = code
        self.detail = detail
    }

    public func text(l10n: L10n) -> String {
        switch code {
        case "not_running": l10n.string("lips.error.notRunning", table: .onboarding)
        case "not_set_up": l10n.string("lips.error.notSetUp", table: .onboarding)
        case "not_allowed": l10n.string("lips.error.notAllowed", table: .onboarding)
        default: l10n.format("lips.error.failed", table: .onboarding, detail)
        }
    }
}

/// One hold: `start` when the key goes down, `stop` when it comes up. Closing
/// the connection turns the camera off, also when Skyfall quits or crashes.
public final class LipReaderCall: @unchecked Sendable {
    public static var socketPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/LipReader/reader.sock").path
    }

    struct Answer: Decodable {
        struct Reading: Decodable { var text: String }
        var recording: Bool?
        var readings: [Reading]?
        var error: String?
        var code: String?
    }

    private let path: String
    private let launch: @Sendable () async throws -> Void
    private let lock = NSLock()
    private var socket: Int32 = -1
    private var isOver = false
    private let queue = DispatchQueue(label: "skyfall.lip-reader")

    public init(path: String = LipReaderCall.socketPath, launch: @escaping @Sendable () async throws -> Void = LipReading.launch) {
        self.path = path
        self.launch = launch
    }

    deinit { if socket >= 0 { close(socket) } }

    /// Returns when the camera sees. Starts the app when it is not running.
    public func start() async throws {
        if !connect() {
            try await launch()
            for _ in 0..<100 {
                if connect() { break }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        guard lock.withLock({ socket >= 0 }) else { throw LipReaderError(code: "not_running", detail: "") }
        _ = try await ask("start")
    }

    /// What it read, best first.
    public func stop() async throws -> [String] {
        defer { cancel() }
        return try await ask("stop").readings?.map(\.text) ?? []
    }

    /// Ends the call, whatever it is waiting for.
    public func cancel() {
        lock.withLock {
            isOver = true
            if socket >= 0 { shutdown(socket, SHUT_RDWR) }
        }
    }

    private func connect() -> Bool {
        lock.withLock {
            if socket >= 0 || isOver { return socket >= 0 }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.utf8)
            guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return false }
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
            let new = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard new >= 0 else { return false }
            var on: Int32 = 1
            setsockopt(new, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(new, F_SETFD, FD_CLOEXEC)
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(new, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard result == 0 else {
                close(new)
                return false
            }
            socket = new
            return true
        }
    }

    private func ask(_ what: String) async throws -> Answer {
        let socket = lock.withLock { self.socket }
        let line = await withCheckedContinuation { (done: CheckedContinuation<Data, Never>) in
            queue.async { done.resume(returning: Self.exchange(socket, "{\"do\":\"\(what)\"}\n")) }
        }
        if lock.withLock({ isOver }) { throw CancellationError() }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: line) else {
            throw LipReaderError(code: "not_running", detail: "")
        }
        if let error = answer.error { throw LipReaderError(code: answer.code ?? "failed", detail: error) }
        return answer
    }

    private static func exchange(_ socket: Int32, _ line: String) -> Data {
        let sent = Array(line.utf8)
        guard send(socket, sent, sent.count, 0) == sent.count else { return Data() }
        var answer = Data(), piece = [UInt8](repeating: 0, count: 4096)
        while answer.last != 10, answer.count < 1 << 20 {
            let count = recv(socket, &piece, piece.count, 0)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return Data() }
            answer.append(contentsOf: piece[0..<count])
        }
        return answer
    }
}
