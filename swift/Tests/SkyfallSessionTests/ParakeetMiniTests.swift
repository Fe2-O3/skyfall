import Foundation
import Testing
@testable import SkyfallSession

@Suite struct ParakeetMiniTests {
    @Test("Up to 15 seconds stay in one piece, more is cut where it is quiet")
    func windows() {
        #expect(ParakeetMini.windows([]).isEmpty)
        #expect(ParakeetMini.windows([Float](repeating: 1, count: ParakeetMini.window)).count == 1)

        var speech = [Float](repeating: 1, count: 600_000)
        for index in 208_000..<209_600 { speech[index] = 0 }
        let pieces = ParakeetMini.windows(speech)
        #expect(pieces.first?.count == 208_800)
        #expect(pieces.allSatisfy { !$0.isEmpty && $0.count <= ParakeetMini.window })
        #expect(pieces.reduce(0) { $0 + $1.count } == speech.count)
    }

    @Test("A model folder counts only when all of it is there")
    func completeFolder() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("mini-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(!ParakeetMini.isComplete(folder))
        for name in ["Preprocessor", "Decoder", "JointDecision"] + ParakeetMini.encoderPieces {
            let model = folder.appendingPathComponent("\(name).mlmodelc")
            try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
            try Data().write(to: model.appendingPathComponent("coremldata.bin"))
        }
        #expect(!ParakeetMini.isComplete(folder))
        try Data().write(to: folder.appendingPathComponent(ParakeetMini.vocabularyFile))
        #expect(ParakeetMini.isComplete(folder))
    }
}
