import Foundation
import MLX
@testable import Qwen3TTSLocal
import XCTest

@testable import LectureTranscribeNative

/// How evenly the voice reads from sentence to sentence at a few sampling temperatures: each line from a lecture's
/// notes is made several times, and for every take it measures the pitch (against the voice's usual pitch), the
/// loudness and the pace (words a second, against each line's own average), and whether the listener hears its words.
/// Writes each temperature's reading of the lines to LISTEN_CLIPS, to listen to. Needs the models downloaded:
///
///     LISTEN_BENCHMARK=1 LISTEN_CLIPS=/path swift test --filter ListenToneTests
final class ListenToneTests: XCTestCase {
    func testHowEvenlyEachTemperatureReads() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["LISTEN_BENCHMARK"] == "1" else { throw XCTSkip("Set LISTEN_BENCHMARK=1 to measure the voice's tone.") }
        try XCTSkipUnless(SpeechModelFiles.isDownloaded(), "The models aren't downloaded.")
        setvbuf(stdout, nil, _IONBF, 0)
        let takes = Int(environment["LISTEN_TAKES"] ?? "") ?? 4
        let temperatures = (environment["LISTEN_TEMPERATURES"] ?? "0.9,0.7,0.5").split(separator: ",").compactMap { Float($0) }
        let clips = environment["LISTEN_CLIPS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let texts = ReadingDocument(text: ListenListeningBackBenchmarkTests.lines).sentences.map { $0.voiceText(in: .english) }

        let model = try await Qwen3TTSModel.fromPretrained(
            modelId: SpeechModelFiles.ttsModelID,
            tokenizerModelId: SpeechModelFiles.ttsTokenizerID,
            cacheDir: try SpeechModelFiles.directory(for: SpeechModelFiles.ttsModelID),
            tokenizerCacheDir: try SpeechModelFiles.directory(for: SpeechModelFiles.ttsTokenizerID)
        )
        let listener = Qwen3Listener()
        try await listener.load { _, _ in }
        let instruction = Qwen3Synthesizer.instruction

        for temperature in temperatures {
            var sampling = SamplingConfig.default
            sampling.temperature = temperature
            let all = Array(repeating: texts, count: takes).flatMap { $0 }
            var audio: [[Float]] = []
            for first in stride(from: 0, to: all.count, by: 24) {
                audio += try model.synthesizeVoiceBatch(
                    texts: Array(all[first..<min(first + 24, all.count)]), language: "english", speaker: "ryan",
                    sampling: sampling, instruct: instruction)
            }
            var pitches: [Double?] = []
            var loudness: [Double] = []
            var paces: [Double] = []
            var wrong = 0
            for (index, samples) in audio.enumerated() {
                let text = all[index]
                pitches.append(SpeechTone.medianPitch(of: samples, sampleRate: 24_000))
                loudness.append(ToneMeasure.loudness(of: samples, sampleRate: 24_000))
                paces.append(Double(text.split(separator: " ").count) / max(ToneMeasure.spokenSeconds(of: samples, sampleRate: 24_000), 0.1))
                let heard = try await listener.transcribe(samples: samples, sampleRate: 24_000, language: .english)
                let faults = SpeechCheck.mismatch(heard: heard, expected: text, language: .english)
                    + SpeechCheck.faults(in: SynthesizedSpeech(samples: samples, sampleRate: 24_000), words: text.split(separator: " ").count)
                if faults > 0 { wrong += 1 }
            }
            let known = pitches.compactMap { $0 }
            let usual = known.sorted()[known.count / 2]
            let pitchOffsets = known.map { 12 * log2($0 / usual) }
            let usualLoudness = loudness.sorted()[loudness.count / 2]
            // Pace against each line's own average pace, since some lines are naturally quicker.
            var paceOffsets: [Double] = []
            for line in texts.indices {
                let mine = stride(from: line, to: paces.count, by: texts.count).map { paces[$0] }
                let mean = mine.reduce(0, +) / Double(mine.count)
                paceOffsets += mine.map { 100 * ($0 - mean) / mean }
            }
            print(String(format: "BENCH tone %.1f: pitch spread %.2f st (%d of %d over 3 st), loudness spread %.2f dB (%d over 3 dB), "
                         + "pace spread %.1f%%, %d of %d takes wrong",
                         temperature, ToneMeasure.rms(pitchOffsets), pitchOffsets.filter { abs($0) > 3 }.count, pitchOffsets.count,
                         ToneMeasure.rms(loudness.map { $0 - usualLoudness }), loudness.filter { abs($0 - usualLoudness) > 3 }.count,
                         ToneMeasure.rms(paceOffsets), wrong, audio.count))
            // How much of the pitch spread is the same line's takes disagreeing (which making a take again can fix),
            // and what keeping the take nearest the usual pitch, of the first one, two or three made, would leave.
            let offsetsByTake = pitches.map { $0.map { 12 * log2($0 / usual) } }
            var withinLine: [Double] = []
            var kept: [Int: [Double]] = [1: [], 2: [], 3: []]
            for line in texts.indices {
                let mine = stride(from: line, to: offsetsByTake.count, by: texts.count).compactMap { offsetsByTake[$0] }
                guard !mine.isEmpty else { continue }
                let mean = mine.reduce(0, +) / Double(mine.count)
                withinLine += mine.map { $0 - mean }
                for tries in 1...3 { kept[tries]!.append(mine.prefix(tries).min { abs($0) < abs($1) }!) }
                print("BENCH tone \(temperature) line \(line): " + mine.map { String(format: "%+.1f", $0) }.joined(separator: " ")
                      + " | " + texts[line].prefix(50))
            }
            // The same for pace, in syllables a second over the span of the speech, as a share off the usual pace.
            let rates = audio.indices.map { SpeechTone.pace(of: audio[$0], sampleRate: 24_000, syllables: SpeechTone.syllables(in: all[$0], language: .english)) }
            let usualRate = SpeechTone.usualPace(of: rates)!
            var paceWithin: [Double] = []
            var paceKept: [Int: [Double]] = [1: [], 2: [], 3: []]
            for line in texts.indices {
                let mine = stride(from: line, to: rates.count, by: texts.count).compactMap { rates[$0] }.map { log($0 / usualRate) }
                guard !mine.isEmpty else { continue }
                let mean = mine.reduce(0, +) / Double(mine.count)
                paceWithin += mine.map { $0 - mean }
                for tries in 1...3 { paceKept[tries]!.append(mine.prefix(tries).min { abs($0) < abs($1) }!) }
                print("BENCH tone \(temperature) pace line \(line): " + mine.map { String(format: "%+.0f%%", 100 * (exp($0) - 1)) }.joined(separator: " ")
                      + " | " + texts[line].prefix(50))
            }
            let far = log(1 + SpeechTone.allowedSlower)
            print(String(format: "BENCH tone %.1f: usual pace %.1f syllables/s; pace spread %.0f%%, within lines %.0f%%; keeping the nearest of 1, 2, 3 takes: "
                         + "%.0f%%, %.0f%%, %.0f%% (%d, %d, %d of %d lines off by more than %.0f%%)",
                         temperature, usualRate, 100 * ToneMeasure.rms(rates.compactMap { $0 }.map { log($0 / usualRate) }), 100 * ToneMeasure.rms(paceWithin),
                         100 * ToneMeasure.rms(paceKept[1]!), 100 * ToneMeasure.rms(paceKept[2]!), 100 * ToneMeasure.rms(paceKept[3]!),
                         paceKept[1]!.filter { abs($0) > far }.count, paceKept[2]!.filter { abs($0) > far }.count,
                         paceKept[3]!.filter { abs($0) > far }.count, texts.count, 100 * SpeechTone.allowedSlower))
            print(String(format: "BENCH tone %.1f: within-line pitch spread %.2f st; keeping the nearest of 1, 2, 3 takes: %.2f, %.2f, %.2f st "
                         + "(%d, %d, %d of %d lines over 3 st)",
                         temperature, ToneMeasure.rms(withinLine), ToneMeasure.rms(kept[1]!), ToneMeasure.rms(kept[2]!), ToneMeasure.rms(kept[3]!),
                         kept[1]!.filter { abs($0) > 3 }.count, kept[2]!.filter { abs($0) > 3 }.count, kept[3]!.filter { abs($0) > 3 }.count, texts.count))
            if let clips {
                try FileManager.default.createDirectory(at: clips, withIntermediateDirectories: true)
                let pause = [Float](repeating: 0, count: 24_000 * 4 / 10)
                try WAVFile.write(audio.prefix(texts.count).flatMap { $0 + pause }, sampleRate: 24_000,
                                  to: clips.appendingPathComponent(String(format: "1.7B temperature %.1f.wav", temperature)))
            }
        }
        model.unload()
        listener.unload()
        await mlxQueueIdle()
    }

    /// How fast and how evenly the voice reads with each instruction (LISTEN_INSTRUCTIONS, separated by "|", "none" for
    /// no instruction): the usual pace in syllables a second, how many takes drag (more than `allowedSlower` under
    /// a brisk 4.2 syllables a second), the pitch spread, and how many takes the listener hears wrong. Writes each
    /// instruction's first reading to LISTEN_CLIPS.
    func testHowFastEachInstructionReads() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["LISTEN_BENCHMARK"] == "1" else { throw XCTSkip("Set LISTEN_BENCHMARK=1 to measure the voice's pace.") }
        try XCTSkipUnless(SpeechModelFiles.isDownloaded(), "The models aren't downloaded.")
        setvbuf(stdout, nil, _IONBF, 0)
        let takes = Int(environment["LISTEN_TAKES"] ?? "") ?? 2
        let clips = environment["LISTEN_CLIPS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let instructions: [String?] = (environment["LISTEN_INSTRUCTIONS"] ?? Qwen3Synthesizer.instruction)
            .split(separator: "|").map { $0 == "none" ? nil : String($0) }
        let texts = ReadingDocument(text: ListenListeningBackBenchmarkTests.lines).sentences.map { $0.voiceText(in: .english) }
        let model = try await Qwen3TTSModel.fromPretrained(
            modelId: SpeechModelFiles.ttsModelID,
            tokenizerModelId: SpeechModelFiles.ttsTokenizerID,
            cacheDir: try SpeechModelFiles.directory(for: SpeechModelFiles.ttsModelID),
            tokenizerCacheDir: try SpeechModelFiles.directory(for: SpeechModelFiles.ttsTokenizerID)
        )
        let listener = Qwen3Listener()
        try await listener.load { _, _ in }

        for (number, instruction) in instructions.enumerated() {
            let all = Array(repeating: texts, count: takes).flatMap { $0 }
            var audio: [[Float]] = []
            let start = Date()
            for first in stride(from: 0, to: all.count, by: 64) {
                audio += try model.synthesizeVoiceBatch(texts: Array(all[first..<min(first + 64, all.count)]),
                                                        language: "english", speaker: "ryan", instruct: instruction)
            }
            let seconds = Date().timeIntervalSince(start)
            let audioSeconds = audio.reduce(0.0) { $0 + Double($1.count) / 24_000 }
            var wrong = 0
            for (index, samples) in audio.enumerated() {
                let heard = try await listener.transcribe(samples: samples, sampleRate: 24_000, language: .english)
                if SpeechCheck.mismatch(heard: heard, expected: all[index], language: .english) > 0 { wrong += 1 }
            }
            let rates = audio.indices.compactMap {
                SpeechTone.pace(of: audio[$0], sampleRate: 24_000, syllables: SpeechTone.syllables(in: all[$0], language: .english))
            }
            let usualRate = rates.sorted()[rates.count / 2]
            let dragging = rates.filter { $0 < 4.2 * (1 - SpeechTone.allowedSlower) }.count
            let pitches = audio.compactMap { SpeechTone.medianPitch(of: $0, sampleRate: 24_000) }
            let usualPitch = pitches.sorted()[pitches.count / 2]
            let offsets = pitches.map { 12 * log2($0 / usualPitch) }
            print(String(format: "BENCH instruction %d: usual pace %.2f syllables/s, %d of %d takes dragging, pace spread %.0f%%, "
                         + "pitch spread %.2f st (%d over 3 st), %d wrong, %.2f s per second | %@",
                         number, usualRate, dragging, rates.count, 100 * ToneMeasure.rms(rates.map { log($0 / usualRate) }),
                         ToneMeasure.rms(offsets), offsets.filter { abs($0) > 3 }.count, wrong, seconds / audioSeconds,
                         instruction ?? "none"))
            // Where the time goes: silence before and after the speech, pauses inside it, and the speech itself.
            var lead = 0.0, tail = 0.0, inside = 0.0, speaking = 0.0, longest = 0.0, total = 0.0, syllableCount = 0
            for (index, samples) in audio.enumerated() {
                let length = Double(samples.count) / 24_000
                let pauses = SpeechPauses.find(in: samples, sampleRate: 24_000)
                let leading = pauses.first.map { $0.lowerBound < 0.02 ? $0.upperBound : 0 } ?? 0
                let trailing = pauses.last.map { $0.upperBound > length - 0.02 ? length - $0.lowerBound : 0 } ?? 0
                let middle = pauses.filter { $0.lowerBound >= 0.02 && $0.upperBound <= length - 0.02 }
                lead += leading; tail += trailing; total += length
                inside += middle.reduce(0) { $0 + $1.upperBound - $1.lowerBound }
                longest = max(longest, middle.map { $0.upperBound - $0.lowerBound }.max() ?? 0)
                speaking += length - leading - trailing - middle.reduce(0) { $0 + $1.upperBound - $1.lowerBound }
                syllableCount += SpeechTone.syllables(in: all[index], language: .english)
            }
            print(String(format: "BENCH instruction %d time: %.0f s in all; lead %.2f s a take, tail %.2f s a take, pauses inside %.0f%% "
                         + "(longest %.2f s), speaking %.0f%%, %.2f syllables a second while speaking",
                         number, total, lead / Double(audio.count), tail / Double(audio.count), 100 * inside / total, longest,
                         100 * speaking / total, Double(syllableCount) / speaking))
            if let clips {
                try FileManager.default.createDirectory(at: clips, withIntermediateDirectories: true)
                let pause = [Float](repeating: 0, count: 24_000 * 4 / 10)
                try WAVFile.write(audio.prefix(texts.count).flatMap { SpeechTone.leveled($0, sampleRate: 24_000) + pause },
                                  sampleRate: 24_000, to: clips.appendingPathComponent("1.7B instruction \(number).wav"))
            }
        }
        model.unload()
        listener.unload()
        await mlxQueueIdle()
    }

    /// The lines read as the reader makes them, every check on: made together, listened to, remade when a take says
    /// something else, crackles or strays in pitch, and brought to one loudness. Prints how long it took and how even
    /// the kept takes are, and writes the first reading to LISTEN_CLIPS.
    func testTheCheckedReadingIsEven() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["LISTEN_BENCHMARK"] == "1" else { throw XCTSkip("Set LISTEN_BENCHMARK=1 to measure the voice's tone.") }
        try XCTSkipUnless(SpeechModelFiles.isDownloaded(), "The models aren't downloaded.")
        setvbuf(stdout, nil, _IONBF, 0)
        let rounds = Int(environment["LISTEN_TAKES"] ?? "") ?? 4
        let clips = environment["LISTEN_CLIPS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let sentences = ReadingDocument(text: ListenListeningBackBenchmarkTests.lines).sentences
        let synthesizer = Qwen3Synthesizer()
        let speaker = SentenceSpeaker(synthesizer: synthesizer, aligner: Qwen3Aligner(), listener: Qwen3Listener())
        try await synthesizer.load { _, _ in }
        try await speaker.aligner.load { _, _ in }
        try await speaker.listener!.load { _, _ in }
        _ = try await synthesizer.synthesize(["Warming up."], voice: "ryan", language: .english)

        var pitches: [Double] = []
        var loudness: [Double] = []
        var paces: [Double] = []
        var seconds = 0.0
        var audioSeconds = 0.0
        // All the rounds in one batch, as the reader makes a document 64 sentences at a time.
        let start = Date()
        let everything = try await speaker.speak(Array(repeating: sentences, count: rounds).flatMap { $0 }, voice: "ryan", language: .english)
        seconds = Date().timeIntervalSince(start)
        for round in 0..<rounds {
            let spoken = Array(everything[(round * sentences.count)..<((round + 1) * sentences.count)])
            audioSeconds += spoken.reduce(0) { $0 + Double($1.samples.count) / Double($1.sampleRate) }
            pitches += spoken.compactMap { SpeechTone.medianPitch(of: $0.samples, sampleRate: $0.sampleRate) }
            loudness += spoken.map { ToneMeasure.loudness(of: $0.samples, sampleRate: $0.sampleRate) }
            paces += zip(sentences, spoken).compactMap { sentence, take in
                SpeechTone.pace(of: take.samples, sampleRate: take.sampleRate,
                                syllables: SpeechTone.syllables(in: sentence.voiceText(in: .english), language: .english))
            }
            if round == 0, let clips {
                try FileManager.default.createDirectory(at: clips, withIntermediateDirectories: true)
                let pause = [Float](repeating: 0, count: 24_000 * 4 / 10)
                try WAVFile.write(spoken.flatMap { $0.samples + pause }, sampleRate: 24_000,
                                  to: clips.appendingPathComponent("1.7B checked.wav"))
            }
        }
        let usual = pitches.sorted()[pitches.count / 2]
        let offsets = pitches.map { 12 * log2($0 / usual) }
        let usualLoudness = loudness.sorted()[loudness.count / 2]
        let usualPace = paces.sorted()[paces.count / 2]
        let paceOffsets = paces.map { log($0 / usualPace) }
        let slow = paceOffsets.filter { exp($0) < 1 - SpeechTone.allowedSlower }.count
        let fast = paceOffsets.filter { exp($0) > 1 + SpeechTone.allowedFaster }.count
        let dragging = paceOffsets.filter { exp($0) < 1 - SpeechTone.allowedDrag - 0.02 }.count
        print(String(format: "BENCH checked: %.1f s to make %.1f s of audio (%.2f s per second); pitch spread %.2f st (%d of %d over 3 st), "
                     + "loudness spread %.2f dB, pace %.2f syllables/s, spread %.0f%% (%d of %d too slow, %d more than %.0f%% slow, %d too fast)",
                     seconds, audioSeconds, seconds / audioSeconds, ToneMeasure.rms(offsets), offsets.filter { abs($0) > 3 }.count,
                     offsets.count, ToneMeasure.rms(loudness.map { $0 - usualLoudness }), usualPace, 100 * ToneMeasure.rms(paceOffsets),
                     slow, paceOffsets.count, dragging, 100 * SpeechTone.allowedDrag + 2, fast))
        synthesizer.unload()
        speaker.aligner.unload()
        speaker.listener?.unload()
        await mlxQueueIdle()
    }
}

/// Loudness and length of speech, for comparing takes.
enum ToneMeasure {
    /// The loudness of the take's speech in dB: the RMS of its 20 ms frames louder than a tenth of its peak.
    static func loudness(of samples: [Float], sampleRate: Int) -> Double {
        let frames = speechFrames(of: samples, sampleRate: sampleRate)
        guard !frames.isEmpty else { return -100 }
        let power = frames.reduce(0.0) { $0 + $1 } / Double(frames.count)
        return 10 * log10(max(power, 1e-12))
    }

    /// Seconds of the take that are speech (frames louder than a tenth of its peak).
    static func spokenSeconds(of samples: [Float], sampleRate: Int) -> Double {
        Double(speechFrames(of: samples, sampleRate: sampleRate).count) * 0.02
    }

    static func rms(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        return (values.map { $0 * $0 }.reduce(0, +) / Double(values.count)).squareRoot()
    }

    /// The mean power of each 20 ms frame that's speech.
    private static func speechFrames(of samples: [Float], sampleRate: Int) -> [Double] {
        let frame = max(sampleRate / 50, 1)
        var peak: Float = 0
        for sample in samples { peak = max(peak, abs(sample)) }
        var powers: [Double] = []
        var start = 0
        while start + frame <= samples.count {
            var sum: Double = 0
            for index in start..<(start + frame) { sum += Double(samples[index] * samples[index]) }
            let power = sum / Double(frame)
            if power.squareRoot() > Double(peak) * 0.1 { powers.append(power) }
            start += frame
        }
        return powers
    }
}

/// How long the checks that run on the CPU take on 260 s of speech-like audio, in the build being tested.
final class SpeechCheckCostTests: XCTestCase {
    func testTheCPUChecksAreCheap() throws {
        guard ProcessInfo.processInfo.environment["LISTEN_BENCHMARK"] == "1" else { throw XCTSkip("Set LISTEN_BENCHMARK=1 to time the checks.") }
        var samples = [Float](repeating: 0, count: 260 * 24_000)
        for index in samples.indices {
            let time = Double(index) / 24_000
            let voice: Double = sin(time * 2 * Double.pi * 133) * 0.3
            let breath: Double = sin(Double(index) * 0.37) * 0.05
            samples[index] = Float(voice + breath)
        }
        var start = Date()
        _ = SpeechTone.medianPitch(of: samples, sampleRate: 24_000)
        print(String(format: "BENCH cost: pitch %.2fs", Date().timeIntervalSince(start)))
        start = Date()
        _ = SpeechCheck.clicks(in: samples)
        print(String(format: "BENCH cost: clicks %.2fs", Date().timeIntervalSince(start)))
        start = Date()
        _ = SpeechTone.leveled(samples, sampleRate: 24_000)
        print(String(format: "BENCH cost: leveling %.2fs", Date().timeIntervalSince(start)))
    }
}
