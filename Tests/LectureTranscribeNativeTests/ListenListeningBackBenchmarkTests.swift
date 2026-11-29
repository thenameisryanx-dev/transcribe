import Foundation
import XCTest

@testable import LectureTranscribeNative

/// Makes lines from a lecture's notes that the voice stumbled on (colons, equations, arrows), several takes each, as
/// it was given them before (symbols left in, a dash between numbers read as "to") and as it's given them now
/// (`SpokenSymbols`), and has the listener write down every take. Prints what each take was heard as and how many
/// came out wrong (`SpeechCheck.mismatch`), compared with how the line should be read. Needs the voice and the
/// listener downloaded, so it runs only when asked (LISTEN_TAKES sets the takes per line, 4 by default):
///
///     LISTEN_BENCHMARK=1 swift test --filter ListenListeningBackBenchmarkTests
final class ListenListeningBackBenchmarkTests: XCTestCase {
    static let lines = """
    Step 1: start with a guess.
    For each student: actual – guess.
    CS student: 89,000 – 64,000 = +25,000 (we guessed too low)
    Psych student: 45,000 – 64,000 = –19,000 (we guessed too high)
    Okay so far? Next is the key step: what the next tree does with these residuals.
    New guess = old guess + the tree's correction:
    Bio/Psych: 64,000 – 13,000 = $51,000
    Compute new residuals (actual – new guess), build another tree on those, and add its correction.
    Step 6: why it's called "gradient."
    Here's the neat part: the residuals already tell you which way is downhill.
    Residual +25,000 → guess too low → move it up
    Each tree fixes a bit of what's still wrong.
    """

    func testHowOftenEachLineIsSaidRight() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["LISTEN_BENCHMARK"] == "1" else {
            throw XCTSkip("Set LISTEN_BENCHMARK=1 to make and listen to the real voice.")
        }
        try XCTSkipUnless(SpeechModelFiles.isDownloaded(), "The voice and the listener aren't downloaded.")
        let takes = Int(environment["LISTEN_TAKES"] ?? "") ?? 4
        let sentences = ReadingDocument(text: Self.lines).sentences
        let synthesizer = Qwen3Synthesizer()
        let listener = Qwen3Listener()
        try await synthesizer.load { _, _ in }
        try await listener.load { _, _ in }

        let ways: [(name: String, text: (ReadingSentence) -> String)] = [
            ("before", { SpokenNumbers.spoken($0.spokenText, language: .english) }),
            ("now", { $0.voiceText(in: .english) }),
        ]
        for way in ways {
            let texts = sentences.flatMap { sentence in Array(repeating: way.text(sentence), count: takes) }
            let speech = try await synthesizer.synthesize(texts, voice: "ryan", language: .english)
            var wrong = 0
            for (index, take) in speech.enumerated() {
                let sentence = sentences[index / takes]
                // Judged against how the line should be read, whichever way the voice was given it.
                let expected = sentence.voiceText(in: .english)
                let heard = try await listener.transcribe(samples: take.samples, sampleRate: take.sampleRate, language: .english)
                let mismatch = SpeechCheck.mismatch(heard: heard, expected: expected, language: .english)
                let sound = SpeechCheck.faults(in: take, words: expected.split(separator: " ").count)
                if mismatch > 0 || sound > 0 { wrong += 1 }
                let seconds = Double(take.samples.count) / Double(take.sampleRate)
                print(String(format: "BENCH %@ %4.1fs mismatch %3d sound %4d | %@ | heard: %@",
                             way.name, seconds, mismatch, sound, way.text(sentence), String(heard.prefix(120))))
            }
            print("BENCH \(way.name): \(wrong) of \(texts.count) takes came out wrong")
        }

        // The whole of it as the reader does it: made 24 at a time, each take listened to and made again when wrong.
        // Then each kept take is listened to once more, to count the ones that still came out wrong.
        let speaker = SentenceSpeaker(synthesizer: synthesizer, aligner: Qwen3Aligner(), listener: listener)
        try await speaker.aligner.load { _, _ in }
        let rounds = Array(repeating: sentences, count: takes).flatMap { $0 }
        var stillWrong = 0
        for start in stride(from: 0, to: rounds.count, by: 24) {
            let batch = Array(rounds[start..<min(start + 24, rounds.count)])
            let spoken = try await speaker.speak(batch, voice: "ryan", language: .english)
            for (sentence, take) in zip(batch, spoken) {
                let expected = sentence.voiceText(in: .english)
                let heard = try await listener.transcribe(samples: take.samples, sampleRate: take.sampleRate, language: .english)
                let mismatch = SpeechCheck.mismatch(heard: heard, expected: expected, language: .english)
                if mismatch > 0 {
                    stillWrong += 1
                    print("BENCH checked: still wrong (\(mismatch)) | \(expected) | heard: \(heard.prefix(120))")
                }
            }
        }
        print("BENCH checked: \(stillWrong) of \(rounds.count) sentences still came out wrong")
        synthesizer.unload()
        listener.unload()
        speaker.aligner.unload()
        // Quitting while a model is being freed crashes MLX (see `MLXWorkGate`).
        await mlxQueueIdle()
    }
}
