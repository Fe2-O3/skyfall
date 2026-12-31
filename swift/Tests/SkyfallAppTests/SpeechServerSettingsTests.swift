import Foundation
import SkyfallSession
import Testing
@testable import SkyfallApp

@MainActor @Suite struct SpeechServerSettingsTests {
    @Test("Only a server that passed the test is kept")
    func failedTestKeepsTheOldOne() async throws {
        let suite = "speech-server-settings-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = VoiceSettings(defaults: defaults)
        let choice = SpeechServerChoice(settings: settings)
        #expect(!choice.isChanged)

        choice.address = "192.168.1.5:50060"
        #expect(choice.isChanged)
        #expect(await choice.test() == false)
        #expect(choice.state == .failed(.badAddress))

        settings.speechServer = "http://127.0.0.1:50060"
        choice.address = ":1"
        #expect(await choice.test() == false)
        #expect(choice.state == .failed(.notRunning("http://127.0.0.1:1")))
        await choice.findModels()
        #expect(choice.state == .failed(.notRunning("http://127.0.0.1:1")))
        #expect(settings.speechServer == "http://127.0.0.1:50060")
    }
}
