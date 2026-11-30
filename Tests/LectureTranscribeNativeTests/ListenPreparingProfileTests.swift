import Foundation
import MLX
import Qwen3ASR
@testable import Qwen3TTSLocal
import XCTest

@testable import LectureTranscribeNative

/// Times each step of preparing 64 sentences with the real models: the voice's codes (made together), turning codes
/// into sound, listening back, and timing the words (each one sentence at a time). On an M5 Pro with the 1.7B voice:
/// 12.0 s, 8.3 s, 13.1 s and 5.5 s for 350 s of speech. Decoding two at once was no faster and peaked 1.5 GB higher,
/// and the listener's experimental batched decoding (clips padded to one length) garbled its text and was slower. Needs the models downloaded, so it runs only when asked:
///
///     LISTEN_BENCHMARK=1 swift test --filter ListenPreparingProfileTests
final class ListenPreparingProfileTests: XCTestCase {
    func testWhereEachStepSpendsItsTime() async throws {
        guard ProcessInfo.processInfo.environment["LISTEN_BENCHMARK"] == "1" else {
            throw XCTSkip("Set LISTEN_BENCHMARK=1 to time the real models.")
        }
        try XCTSkipUnless(SpeechModelFiles.isDownloaded(), "The models aren't downloaded.")
        setvbuf(stdout, nil, _IONBF, 0)
        let source = (ReadingDocument(text: ListenBenchmarkTests.longerText).sentences
            + ReadingDocument(text: ListenBenchmarkTests.text).sentences
            + ReadingDocument(text: ListenListeningBackBenchmarkTests.lines).sentences).map { $0.voiceText(in: .english) }
        let texts = (0..<64).map { source[$0 % source.count] }

        let model = try await Qwen3TTSModel.fromPretrained(
            modelId: SpeechModelFiles.ttsModelID,
            tokenizerModelId: SpeechModelFiles.ttsTokenizerID,
            cacheDir: try SpeechModelFiles.directory(for: SpeechModelFiles.ttsModelID),
            tokenizerCacheDir: try SpeechModelFiles.directory(for: SpeechModelFiles.ttsTokenizerID)
        )
        let instruction = Qwen3Synthesizer.instruction
        _ = try model.synthesizeVoiceBatch(texts: ["Warming up."], language: "english", speaker: "ryan", instruct: instruction)

        var start = Date()
        let codes = try model.makeVoiceBatchCodes(texts: texts, language: "english", speaker: "ryan", instruct: instruction)
            .compactMap { $0 }
        print(String(format: "BENCH profile: voice codes for %d sentences %.1fs", codes.count, Date().timeIntervalSince(start)))

        start = Date()
        let alone = codes.map { model.codecDecoder.decode(codes: $0) }
        let aloneTime = Date().timeIntervalSince(start)
        Memory.peakMemory = 0
        _ = model.codecDecoder.decode(codes: codes.max { $0.dim(2) < $1.dim(2) }!)
        print(String(format: "BENCH profile: longest sentence (%d frames) alone peaks at %.1f GB",
                     codes.map { $0.dim(2) }.max()!, Double(Memory.peakMemory) / 1_073_741_824))
        let audioSeconds = alone.reduce(0) { $0 + Double($1.count) / 24_000 }
        print(String(format: "BENCH profile: sound one at a time %.1fs (%.1fs of audio)", aloneTime, audioSeconds))
        model.unload()
        await mlxQueueIdle()

        let asr = try await Qwen3ASRModel.fromPretrained(
            modelId: SpeechModelFiles.listenerModelID,
            cacheDir: try SpeechModelFiles.directory(for: SpeechModelFiles.listenerModelID))
        _ = asr.transcribe(audio: alone[0], sampleRate: 24_000, language: "English")
        start = Date()
        let heardAlone = alone.map { asr.transcribe(audio: $0, sampleRate: 24_000, language: "English") }
        print(String(format: "BENCH profile: listening one at a time %.1fs", Date().timeIntervalSince(start)))
        asr.unload()

        let aligner = Qwen3Aligner()
        try await aligner.load { _, _ in }
        start = Date()
        for (text, samples) in zip(texts, alone) {
            _ = try await aligner.align(samples: samples, sampleRate: 24_000, text: text, language: .english)
        }
        print(String(format: "BENCH profile: word timing one at a time %.1fs", Date().timeIntervalSince(start)))
        aligner.unload()
        await mlxQueueIdle()
    }
}
