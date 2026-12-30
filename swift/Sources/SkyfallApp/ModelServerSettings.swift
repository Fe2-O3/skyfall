import SkyfallCore
import SkyfallL10n
import SwiftUI

/// The model server in Settings: off until a model there has answered Skyfall's test question.
@MainActor
final class ModelServerChoice: ObservableObject {
    enum State: Equatable {
        case off, looking, testing, inUse
        case noModels, noAnswer
        /// What the model or the address lacks, in the words of the error.
        case failed(String)
    }

    static let addressKey = "skyfall.modelServer"
    static let nameKey = "skyfall.modelServerName"
    /// What was used last, kept while the server is off.
    static let lastAddressKey = "skyfall.modelServerLast"

    @Published var address: String
    @Published var name: String
    @Published private(set) var names: [String] = []
    @Published private(set) var state: State
    private let defaults: UserDefaults
    private let check: @Sendable (ModelServer) throws -> Void

    init(
        defaults: UserDefaults = .standard,
        check: @escaping @Sendable (ModelServer) throws -> Void = { server in
            _ = try ServerModel(server: server) { throw SkyfallError("The test needs no other model.") }.ensureReady()
        }
    ) {
        self.defaults = defaults
        self.check = check
        let used = defaults.string(forKey: Self.addressKey) ?? ""
        address = used.isEmpty ? defaults.string(forKey: Self.lastAddressKey) ?? "http://127.0.0.1:11434" : used
        name = defaults.string(forKey: Self.nameKey) ?? ""
        state = used.isEmpty ? .off : .inUse
    }

    var isWorking: Bool { state == .looking || state == .testing }

    /// The models the server says it has.
    func findModels() async {
        guard !isWorking else { return }
        state = .looking
        do {
            names = try await ServerModel.names(at: ModelServer(address: address, model: "any").url)
            // Skyfall's own model is made from Gemma, and Gemma gives the likelihoods Skyfall needs.
            if !names.contains(name) { name = names.first { $0.lowercased().contains("gemma") } ?? names.first ?? "" }
            state = names.isEmpty ? .noModels : .off
        } catch let error as SkyfallError {
            state = .failed(error.description)
        } catch {
            state = .noAnswer
        }
    }

    /// Asks the model a test question; only one that answers it is used.
    /// True when Skyfall has to load its model again.
    func use() async -> Bool {
        guard !isWorking else { return false }
        state = .testing
        do {
            let server = try ModelServer(address: address, model: name)
            try await Task.detached { [check] in try check(server) }.value
            defaults.set(server.model, forKey: Self.nameKey)
            defaults.set(server.url.absoluteString, forKey: Self.addressKey)
            defaults.set(server.url.absoluteString, forKey: Self.lastAddressKey)
            address = server.url.absoluteString
            state = .inUse
            return true
        } catch {
            state = .failed("\(name): \(error)")
            return false
        }
    }

    func stop() {
        defaults.removeObject(forKey: Self.addressKey)
        state = .off
    }
}

struct ModelServerSection: View {
    @Environment(\.l10n) private var l10n
    /// The server was turned on or off.
    let onChange: () -> Void
    @StateObject private var choice = ModelServerChoice()

    private func text(_ key: String) -> String { l10n.string("models.server.\(key)", table: .settings) }

    var body: some View {
        Section {
            LabeledContent {
                if choice.state == .inUse {
                    Button(text("stop")) {
                        choice.stop()
                        onChange()
                    }
                } else {
                    Text(text("off")).foregroundStyle(.secondary)
                }
            } label: {
                Text(text("title"))
                Text(choice.state == .inUse
                    ? l10n.format("models.server.inUse", table: .settings, choice.name) : text("detail"))
            }
            if choice.state != .inUse { setup }
            status
        }
    }

    @ViewBuilder
    private var setup: some View {
        LabeledContent {
            Button(text("find")) { Task { await choice.findModels() } }.disabled(choice.isWorking)
        } label: {
            TextField(text("address"), text: $choice.address)
                .textFieldStyle(.roundedBorder)
                .onSubmit { Task { await choice.findModels() } }
        }
        if !choice.names.isEmpty {
            LabeledContent {
                Button(text("use")) { Task { if await choice.use() { onChange() } } }.disabled(choice.isWorking)
            } label: {
                Picker(text("model"), selection: $choice.name) {
                    ForEach(choice.names, id: \.self) { Text($0) }
                }
                Text(text("privacy"))
            }
        }
    }

    @ViewBuilder
    private var status: some View {
        switch choice.state {
        case .looking: Text(text("looking")).foregroundStyle(.secondary)
        case .testing: Text(text("testing")).foregroundStyle(.secondary)
        case .noModels: problem(text("noModels"))
        case .noAnswer: problem(text("noAnswer"))
        case .failed(let reason): problem(reason)
        case .off, .inUse: EmptyView()
        }
    }

    private func problem(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
    }
}
