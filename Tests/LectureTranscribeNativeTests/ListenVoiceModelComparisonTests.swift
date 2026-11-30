import Foundation
import MLX
@testable import Qwen3TTSLocal
import XCTest

@testable import LectureTranscribeNative

/// Compares the 0.6B voice Listen used to read with and the 1.7B one it reads with now (told to read calmly), on lines
/// from a lecture's notes: how long each takes to make, peak GPU memory, how many takes came out as something else
/// (heard back by the listener), and how far each take's pitch strays from the voice's usual pitch, which is where an
/// odd tone (pleading, breathy) shows. Writes each model's reading of the lines to LISTEN_CLIPS (a folder), to listen
/// to. Needs both voices and the listener downloaded, so it runs only when asked:
///
///     LISTEN_BENCHMARK=1 LISTEN_CLIPS=/path/to/folder swift test --filter ListenVoiceModelComparisonTests
final class ListenVoiceModelComparisonTests: XCTestCase {
    static let oldModelID = "aufklarer/Qwen3-TTS-12Hz-0.6B-CustomVoice-MLX-bf16"

    func testTheNewVoiceAgainstTheOld() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["LISTEN_BENCHMARK"] == "1" else {
            throw XCTSkip("Set LISTEN_BENCHMARK=1 to compare the voices.")
        }
        try XCTSkipUnless(SpeechModelFiles.isDownloaded(), "The voice and the listener aren't downloaded.")
        let oldDirectory = try SpeechModelFiles.directory(for: Self.oldModelID)
        try XCTSkipUnless(FileManager.default.fileExists(atPath: oldDirectory.appendingPathComponent("model.safetensors").path),
                          "The 0.6B voice isn't on disk to compare with.")
        let takes = Int(environment["LISTEN_TAKES"] ?? "") ?? 4
        let clips = environment["LISTEN_CLIPS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let sentences = ReadingDocument(text: ListenListeningBackBenchmarkTests.lines).sentences
        let texts = sentences.map { $0.voiceText(in: .english) }

        let listener = Qwen3Listener()
        try await listener.load { _, _ in }

        let models: [(name: String, id: String, instruction: String?)] = [
            ("0.6B", Self.oldModelID, nil),
            ("1.7B", SpeechModelFiles.ttsModelID, Qwen3Synthesizer.instruction),
        ]
        for entry in models {
            let model = try await Qwen3TTSModel.fromPretrained(
                modelId: entry.id,
                tokenizerModelId: SpeechModelFiles.ttsTokenizerID,
                cacheDir: try SpeechModelFiles.directory(for: entry.id),
                tokenizerCacheDir: try SpeechModelFiles.directory(for: SpeechModelFiles.ttsTokenizerID)
            )
            _ = try model.synthesizeVoiceBatch(texts: ["Warming up."], language: "english", speaker: "ryan", instruct: entry.instruction)
            Memory.peakMemory = 0

            // Each line `takes` times, 24 at a time as the reader makes them.
            let all = Array(repeating: texts, count: takes).flatMap { $0 }
            var audio: [[Float]] = []
            let start = Date()
            for first in stride(from: 0, to: all.count, by: 24) {
                let batch = Array(all[first..<min(first + 24, all.count)])
                audio += try model.synthesizeVoiceBatch(texts: batch, language: "english", speaker: "ryan", instruct: entry.instruction)
            }
            let seconds = Date().timeIntervalSince(start)
            let peak = Double(Memory.peakMemory) / 1_073_741_824
            let audioSeconds = audio.reduce(0.0) { $0 + Double($1.count) / 24_000 }

            var wrong = 0
            var pitches: [Double] = []
            for (index, samples) in audio.enumerated() {
                let expected = all[index]
                let heard = try await listener.transcribe(samples: samples, sampleRate: 24_000, language: .english)
                let mismatch = SpeechCheck.mismatch(heard: heard, expected: expected, language: .english)
                let sound = SpeechCheck.faults(in: SynthesizedSpeech(samples: samples, sampleRate: 24_000),
                                               words: expected.split(separator: " ").count)
                if mismatch > 0 || sound > 0 {
                    wrong += 1
                    print("BENCH \(entry.name) wrong (mismatch \(mismatch), sound \(sound)) | \(expected) | heard: \(heard.prefix(100))")
                }
                if let pitch = SpeechTone.medianPitch(of: samples, sampleRate: 24_000) { pitches.append(pitch) }
            }
            // How far each take's pitch is from the voice's usual pitch, in semitones.
            let usual = pitches.sorted()[pitches.count / 2]
            let offsets = pitches.map { 12 * log2($0 / usual) }
            let spread = (offsets.map { $0 * $0 }.reduce(0, +) / Double(max(offsets.count, 1))).squareRoot()
            let strays = offsets.filter { abs($0) > 3 }.count
            print(String(format: "BENCH %@: %.1f s to make %.1f s of audio (%.2f s per second), peak GPU %.1f GB, "
                         + "%d of %d takes wrong, pitch spread %.2f semitones, %d takes more than 3 semitones off (usual %.0f Hz)",
                         entry.name, seconds, audioSeconds, seconds / audioSeconds, peak, wrong, audio.count,
                         spread, strays, usual))

            if let clips {
                // The first take of every line, one after another with a short pause, as it would be read.
                try FileManager.default.createDirectory(at: clips, withIntermediateDirectories: true)
                let pause = [Float](repeating: 0, count: 24_000 * 4 / 10)
                let reading = audio.prefix(texts.count).flatMap { $0 + pause }
                try WAVFile.write(reading, sampleRate: 24_000, to: clips.appendingPathComponent("\(entry.name) voice.wav"))
            }
            model.unload()
            await mlxQueueIdle()
        }
        listener.unload()
        await mlxQueueIdle()
    }
}

/// Writes mono 16-bit PCM WAV files.
enum WAVFile {
    static func write(_ samples: [Float], sampleRate: Int, to url: URL) throws {
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let bytes = samples.count * 2
        data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36 + bytes))
        data.append(contentsOf: Array("WAVE".utf8)); data.append(contentsOf: Array("fmt ".utf8))
        append(UInt32(16)); append(UInt16(1)); append(UInt16(1)); append(UInt32(sampleRate))
        append(UInt32(sampleRate * 2)); append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(UInt32(bytes))
        for sample in samples { append(Int16(max(-1, min(1, sample)) * 32_767)) }
        try data.write(to: url)
    }
}
