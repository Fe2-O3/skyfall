import SkyfallL10n
import SkyfallSession
import SwiftUI

/// The speech server the person types in Settings. It is kept, and used, once
/// it has turned a second of silence into an answer.
@MainActor
final class SpeechServerChoice: ObservableObject {
    enum State: Equatable {
        case idle, looking, testing
        case failed(SpeechServerError)
    }

    @Published var address: String
    @Published var model: String
    @Published private(set) var models: [String] = []
    @Published private(set) var state = State.idle
    private let settings: VoiceSettings

    init(settings: VoiceSettings = VoiceSettings()) {
        self.settings = settings
        address = settings.speechServer ?? ""
        model = settings.speechServerModel
    }

    var isWorking: Bool { state == .looking || state == .testing }

    /// Something in the fields is not what was tested.
    var isChanged: Bool {
        address != settings.speechServer ?? "" || model != settings.speechServerModel
    }

    /// The models the server says it has. Many speech servers have no such list.
    func findModels() async {
        guard !isWorking else { return }
        state = .looking
        do {
            models = try await SpeechServer(address: address).models()
            if !models.isEmpty, !models.contains(model) { model = models.count == 1 ? models[0] : "" }
            state = .idle
        } catch {
            state = .failed(error as? SpeechServerError ?? .unreadable)
        }
    }

    /// True when the server passed the test and is the one to use now.
    func test() async -> Bool {
        guard !isWorking else { return false }
        state = .testing
        do {
            let server = try SpeechServer(address: address, model: model)
            try await server.test()
            settings.speechServer = server.url.absoluteString
            settings.speechServerModel = server.model
            (address, model, state) = (server.url.absoluteString, server.model, .idle)
            return true
        } catch {
            state = .failed(error as? SpeechServerError ?? .unreadable)
            return false
        }
    }
}

/// An address, a model, and a test, below the engines Skyfall has itself.
struct SpeechServerRow<Detector: View>: View {
    @Environment(\.l10n) private var l10n
    @Binding var engine: VoiceEngineKind
    /// The download a server needs beside it, when it is not there.
    @ViewBuilder let detector: Detector
    @StateObject private var choice = SpeechServerChoice()

    private func text(_ key: String) -> String { l10n.string("speechServer.\(key)", table: .settings) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(text("title"))
                    Text(text("detail")).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if engine == .speechServer, !choice.isChanged {
                    Label(l10n.string("models.inUse", table: .settings), systemImage: "checkmark")
                        .foregroundStyle(.secondary)
                } else {
                    Button(text("use"), action: use).disabled(choice.isWorking || choice.address.isEmpty)
                }
            }
            HStack {
                TextField(text("address"), text: $choice.address, prompt: Text(verbatim: "http://localhost:50060"))
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(find)
                Button(text("find"), action: find).disabled(choice.isWorking || choice.address.isEmpty)
            }
            if choice.models.count > 1 {
                Picker(text("model"), selection: $choice.model) {
                    Text(text("model.choose")).tag("")
                    ForEach(choice.models, id: \.self) { Text($0).tag($0) }
                }
            } else {
                TextField(text("model"), text: $choice.model, prompt: Text(text("model.optional")))
                    .textFieldStyle(.roundedBorder)
            }
            status.font(.caption)
            Text(text("privacy")).font(.caption).foregroundStyle(.secondary)
        }
        if engine == .speechServer || !choice.address.isEmpty { detector }
    }

    @ViewBuilder
    private var status: some View {
        switch choice.state {
        case .idle: EmptyView()
        case .looking: Text(text("looking")).foregroundStyle(.secondary)
        case .testing: Text(text("testing")).foregroundStyle(.secondary)
        case .failed(let error):
            Label(message(error), systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
    }

    private func message(_ error: SpeechServerError) -> String {
        switch error {
        case .badAddress: text("badAddress")
        case .cloudModel: text("cloudModel")
        case .notRunning: text("noAnswer")
        case .timedOut: text("timedOut")
        case .noSpeech: text("noSpeech")
        case .unreadable: text("unreadable")
        case .server(let words): l10n.format("speechServer.says", table: .settings, words)
        }
    }

    private func find() { Task { await choice.findModels() } }

    /// Also for a change to the one in use: the voice session still has the old one.
    private func use() { Task { if await choice.test() { engine = .speechServer } } }
}
