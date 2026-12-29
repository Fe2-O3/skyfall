@preconcurrency import CoreML
import Foundation

// ---------------------------------------------------------------------------
// ParakeetMini — Fluid Parakeet Mini on Core ML. Only the recognizer: Silero
// VAD still finds the speech (makeSpeechDetector). The model is the copy
// FluidVoice downloaded; Skyfall never fetches or deletes it.
//
// Sound -> preprocessor -> four encoder pieces -> one vector for each 80 ms.
// Then the token-and-duration loop of Parakeet TDT: the joint model names a
// token and how many vectors to move on, and the decoder remembers the tokens.
// ---------------------------------------------------------------------------

/// The complete Parakeet Mini folder on this Mac, nil without one.
public func parakeetMiniDirectory() -> URL? {
    guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    else { return nil }
    let directory = support.appendingPathComponent("FluidAudio/Models/fluid-parakeet-mini-coreml")
    return ParakeetMini.isComplete(directory) ? directory : nil
}

public actor ParakeetMini {
    static let encoderPieces = (1...4).map { "Encoder-\($0)" }
    static let vocabularyFile = "parakeet_vocab.json"
    /// What the model takes at once: 15 s at 16 kHz.
    static let window = 240_000
    private static let samplesPerFrame = 1_280
    private static let blank = 8_192
    /// Tokens on one frame before the loop moves on by itself.
    private static let tokensPerFrame = 10

    private let preprocessor: MLModel
    private let encoder: [MLModel]
    private let decoder: MLModel
    private let joint: MLModel
    private let vocabulary: [Int: String]

    static func isComplete(_ directory: URL) -> Bool {
        let models = (["Preprocessor", "Decoder", "JointDecision"] + encoderPieces).map { "\($0).mlmodelc/coremldata.bin" }
        return (models + [vocabularyFile]).allSatisfy {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
    }

    /// The first load after the model was downloaded takes some seconds: macOS prepares it for the Neural Engine.
    public init(directory: URL) throws {
        func load(_ name: String, _ units: MLComputeUnits = .cpuAndNeuralEngine) throws -> MLModel {
            let configuration = MLModelConfiguration()
            configuration.computeUnits = units
            return try MLModel(
                contentsOf: directory.appendingPathComponent("\(name).mlmodelc"), configuration: configuration
            )
        }
        preprocessor = try load("Preprocessor", .cpuOnly)
        encoder = try Self.encoderPieces.map { try load($0) }
        decoder = try load("Decoder")
        joint = try load("JointDecision")
        vocabulary = try JSONDecoder().decode(
            [Int: String].self, from: Data(contentsOf: directory.appendingPathComponent(Self.vocabularyFile))
        )
    }

    /// 16 kHz mono samples to text.
    public func transcribe(_ samples: [Float]) throws -> String {
        try Self.windows(samples).map(recognize).filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// Pieces the model can take, cut at the quietest tenth of a second in the last three seconds.
    static func windows(_ samples: [Float]) -> [ArraySlice<Float>] {
        var rest = samples[...]
        var pieces: [ArraySlice<Float>] = []
        while rest.count > window {
            let end = rest.startIndex + window
            let cut = stride(from: end - 48_000, to: end, by: 1_600).min {
                loudness(rest[$0..<($0 + 1_600)]) < loudness(rest[$1..<($1 + 1_600)])
            }! + 800
            pieces.append(rest[..<cut])
            rest = rest[cut...]
        }
        return rest.isEmpty ? pieces : pieces + [rest]
    }

    private static func loudness(_ samples: ArraySlice<Float>) -> Float {
        samples.reduce(0) { $0 + $1 * $1 }
    }

    private func recognize(_ samples: ArraySlice<Float>) throws -> String {
        let audio = try MLMultiArray(shape: [1, NSNumber(value: Self.window)], dataType: .float32)
        audio.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, _ in
            buffer.update(repeating: 0)
            _ = buffer.update(fromContentsOf: samples)
        }
        // "Stop" is shorter than a second, and the model hears it better with silence after it.
        let length = samples.count < 16_000 ? 19_200 : samples.count
        let frames = (length + Self.samplesPerFrame - 1) / Self.samplesPerFrame
        var output = try run(preprocessor, [
            "audio_signal": audio,
            "audio_length": number(min(frames * Self.samplesPerFrame, Self.window), shape: [1]),
        ])
        let melLength = try output.array("mel_length")
        var input = ["mel": try output.array("mel")]
        for (index, piece) in encoder.enumerated() {
            input["mel_length"] = melLength
            output = try run(piece, input)
            if index < encoder.count - 1 { input = ["hidden_in": try output.array("hidden_out")] }
        }
        return try text(
            of: output.array("encoder"), frames: min(frames, output.array("encoder_length")[0].intValue)
        )
    }

    /// The token-and-duration loop over `encoded`, one column of 1024 numbers for each frame.
    private func text(of encoded: MLMultiArray, frames: Int) throws -> String {
        let columns = MLShapedArray<Float>(encoded)
        let frame = try MLMultiArray(shape: [1, NSNumber(value: columns.shape[1]), 1], dataType: .float32)
        let zero = MLMultiArray(MLShapedArray<Float>(repeating: 0, shape: [2, 1, 640]))

        func remember(_ token: Int, _ h: MLMultiArray, _ c: MLMultiArray) throws -> any MLFeatureProvider {
            try run(decoder, [
                "targets": number(token, shape: [1, 1]), "target_length": number(1, shape: [1]), "h_in": h, "c_in": c,
            ])
        }
        var memory = try remember(Self.blank, zero, zero)
        var tokens: [Int] = []
        var time = 0
        var here = 0
        while time < frames {
            columns.withUnsafeShapedBufferPointer { source, _, strides in
                frame.withUnsafeMutableBytes { bytes, targetStrides in
                    let target = bytes.bindMemory(to: Float.self)
                    for row in 0..<columns.shape[1] {
                        target[row * targetStrides[1]] = source[row * strides[1] + time * strides[2]]
                    }
                }
            }
            let next = try run(joint, ["encoder_step": frame, "decoder_step": memory.array("decoder")])
            let token = try next.array("token_id")[0].intValue
            let duration = try next.array("duration")[0].intValue
            if token == Self.blank {
                time += max(duration, 1)
                here = 0
                continue
            }
            tokens.append(token)
            memory = try remember(token, memory.array("h_out"), memory.array("c_out"))
            here = duration == 0 ? here + 1 : 0
            time += here == Self.tokensPerFrame ? 1 : duration
            if here == Self.tokensPerFrame { here = 0 }
        }
        return tokens.compactMap { vocabulary[$0] }.joined()
            .replacingOccurrences(of: "\u{2581}", with: " ").trimmingCharacters(in: .whitespaces)
    }

    private func run(_ model: MLModel, _ input: [String: MLMultiArray]) throws -> any MLFeatureProvider {
        try model.prediction(from: MLDictionaryFeatureProvider(dictionary: input))
    }

    private func number(_ value: Int, shape: [NSNumber]) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: shape, dataType: .int32)
        array[0] = NSNumber(value: value)
        return array
    }
}

private extension MLFeatureProvider {
    func array(_ name: String) throws -> MLMultiArray {
        guard let array = featureValue(for: name)?.multiArrayValue else {
            throw VoiceEngineError.parakeetMiniOutputMissing(name)
        }
        return array
    }
}
