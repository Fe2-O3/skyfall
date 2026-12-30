import Foundation
import SkyfallCore
import Testing
@testable import SkyfallApp

@MainActor @Suite struct ModelServerChoiceTests {
    private func defaults() -> UserDefaults { UserDefaults(suiteName: "test-\(UUID())")! }

    @Test("Only a model that passed the test is used, and stopping goes back to Skyfall's own")
    func useAndStop() async throws {
        let store = defaults()
        let choice = ModelServerChoice(defaults: store) { _ in }
        (choice.address, choice.name) = ("http://127.0.0.1:11434/", "gemma")
        #expect(try ModelServer.configured(environment: [:], defaults: store) == nil)
        #expect(await choice.use())
        #expect(choice.state == .inUse)
        #expect(try ModelServer.configured(environment: [:], defaults: store)?.model == "gemma")
        choice.stop()
        #expect(try ModelServer.configured(environment: [:], defaults: store) == nil)
        #expect(ModelServerChoice(defaults: store).address == "http://127.0.0.1:11434")
    }

    @Test("A real server: its models are found and one is used", .enabled(if: ProcessInfo.processInfo.environment["SKYFALL_TEST_MODEL_SERVER"] != nil))
    func real() async throws {
        let store = defaults()
        let choice = ModelServerChoice(defaults: store)
        choice.address = ProcessInfo.processInfo.environment["SKYFALL_TEST_MODEL_SERVER"] ?? ""
        await choice.findModels()
        #expect(!choice.names.isEmpty && choice.names.contains(choice.name))
        #expect(await choice.use(), "\(choice.state)")
        #expect(try ModelServer.configured(environment: [:], defaults: store)?.model == choice.name)
    }

    @Test("A model that fails the test, or a server elsewhere, changes nothing")
    func refused() async throws {
        let store = defaults()
        let failing = ModelServerChoice(defaults: store) { _ in throw SkyfallError("no likelihoods") }
        failing.name = "gemma"
        #expect(await failing.use() == false)
        let elsewhere = ModelServerChoice(defaults: store) { _ in }
        (elsewhere.address, elsewhere.name) = ("http://example.com", "gemma")
        #expect(await elsewhere.use() == false)
        for choice in [failing, elsewhere] {
            guard case .failed = choice.state else { Issue.record("not refused"); continue }
        }
        #expect(try ModelServer.configured(environment: [:], defaults: store) == nil)
    }
}
