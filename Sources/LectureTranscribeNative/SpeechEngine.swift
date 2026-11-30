import Accelerate
import AudioCommon
import Foundation
import IOKit
import NaturalLanguage
import Qwen3ASR
import Qwen3TTSLocal

// The Listen pane talks to a voice and an aligner only through these two protocols, so either can be swapped for
// another model (another speech-swift engine, the system voices, a cloud voice) without touching the reader.

/// Turns text into speech, several texts at once.
protocol SpeechSynthesizer: AnyObject, Sendable {
    /// Names the model and its settings; part of the key sentences are saved under, so a new model never reuses
    /// another's audio.
    var identifier: String { get }
    var isLoaded: Bool { get }
    func load(progress: @escaping @Sendable (Double, String) -> Void) async throws
    /// Speaks each of `texts` in one voice, returning them in order. Making several at once is much faster than one
    /// after another (see `Qwen3TTSModel.synthesizeVoiceBatch`). Throws `CancellationError` soon after the task is
    /// cancelled.
    func synthesize(_ texts: [String], voice: String, language: ListenLanguage) async throws -> [SynthesizedSpeech]
    func unload()
}

/// A voice's speech for a text.
struct SynthesizedSpeech: Sendable {
    var samples: [Float]
    var sampleRate: Int
}

/// Finds when each word of a text is spoken in a recording of it.
protocol WordAligner: AnyObject, Sendable {
    var identifier: String { get }
    var isLoaded: Bool { get }
    func load(progress: @escaping @Sendable (Double, String) -> Void) async throws
    func align(samples: [Float], sampleRate: Int, text: String, language: ListenLanguage) async throws -> [AlignedWordTime]
    func unload()
}

/// Writes down what a recording says, so the voice's speech can be checked against the text it was asked to say
/// (`SpeechCheck.mismatch`).
protocol SpeechListener: AnyObject, Sendable {
    var identifier: String { get }
    var isLoaded: Bool { get }
    func load(progress: @escaping @Sendable (Double, String) -> Void) async throws
    func transcribe(samples: [Float], sampleRate: Int, language: ListenLanguage) async throws -> String
    func unload()
}

// MARK: - Languages and voices

/// The languages Qwen3-TTS speaks. `automatic` picks one from the text.
enum ListenLanguage: String, CaseIterable, Identifiable, Sendable {
    case automatic
    case english, chinese, japanese, korean, german, french, spanish, italian, portuguese, russian

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .automatic: return "Automatic"
        default: return rawValue.prefix(1).uppercased() + rawValue.dropFirst()
        }
    }

    /// The language to speak `text` in: this one, or for `automatic` the text's own language when it's one of
    /// these (English otherwise).
    func resolved(for text: String) -> ListenLanguage {
        guard self == .automatic else { return self }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(String(text.prefix(4000)))
        let byCode: [NLLanguage: ListenLanguage] = [
            .english: .english, .simplifiedChinese: .chinese, .traditionalChinese: .chinese, .japanese: .japanese,
            .korean: .korean, .german: .german, .french: .french, .spanish: .spanish, .italian: .italian,
            .portuguese: .portuguese, .russian: .russian,
        ]
        return recognizer.dominantLanguage.flatMap { byCode[$0] } ?? .english
    }
}

/// The voice model Listen reads with: Qwen3-TTS 1.7B CustomVoice on the GPU (MLX), timed by Qwen3-ForcedAligner.
enum ListenVoiceModel {
    static let displayName = "Qwen3-TTS"
    static let defaultVoiceID = "ryan"
    static var voices: [ListenVoice] { ListenVoice.qwen }
    /// The languages it reads, in menu order, `automatic` first.
    static let languages = ListenLanguage.allCases

    static func voice(_ id: String) -> ListenVoice? {
        voices.first { $0.id == id }
    }

    /// The models it downloads, the word aligner and the listener that checks its speech included.
    static let modelIDs = [SpeechModelFiles.ttsModelID, SpeechModelFiles.ttsTokenizerID, SpeechModelFiles.alignerModelID,
                           SpeechModelFiles.listenerModelID]

    /// What its downloads add up to, for telling people before they start.
    static let approximateDownloadSize: Int64 = 6_220_000_000

    /// How many sentences it makes at once on this Mac, by its GPU and memory. Making more at once is faster until
    /// the GPU is full, and each extra sentence needs little memory beside the model's own 3.8 GB. Measured on a
    /// base M4 (10 GPU cores, 16 GB) with `ListenBenchmarkTests.testHowManyAtOnceStopsPayingOff`: seconds of work per
    /// second of audio were 0.84 one at a time, 0.36 at 8, 0.26 at 16, 0.23 at 24 and 0.23 again at 32, with the
    /// same peak GPU memory throughout, so 24 is where it stops getting faster. GPUs with fewer cores fill sooner;
    /// Pro and Max chips weren't measured, so they get 24 too (more can be picked in Settings ▸ Listen).
    static func defaultSentencesAtOnce(physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory,
                                       gpuCores: Int? = thisMacGPUCores) -> Int {
        let gigabytes = physicalMemory / 1_073_741_824
        // Little memory left beside the model: fewer at once, so the rest of the Mac keeps room.
        let byMemory = gigabytes >= 15 ? 32 : (gigabytes >= 8 ? 4 : 2)
        let byGPU: Int
        switch gpuCores {
        case let cores? where cores >= 10: byGPU = 24
        case .some: byGPU = 16
        // Virtual Macs (and any the system doesn't describe) don't say: the old default, which suits most.
        case nil: byGPU = 8
        }
        return min(byMemory, byGPU)
    }

    /// 48 and 64 are for big GPUs (Pro and Max chips). On a base M4, 64 sentences made 48 and 64 at a time came to 0.16
    /// and 0.14 seconds of work per second of audio, every sentence ending normally and peak GPU memory still 3.8 GB
    /// (`ListenBenchmarkTests.testTheLargestBatchesStillSoundRight`; one run each). The voice step is only
    /// part of the work: on a base M4 with 32 at once it took 30% of the time, decoding the codes into audio 47% and
    /// the aligner 22%, both of which go one sentence at a time (`ListenBenchmarkTests.testWhereTheTimeGoes`).
    static let sentencesAtOnceChoices = [1, 2, 4, 8, 16, 24, 32, 48, 64]

    /// Read once: it doesn't change while the app runs.
    static let thisMacGPUCores = gpuCoreCount()

    /// How many cores this Mac's GPU has (10 on a base M4, 16–20 on a Pro, 32–40 on a Max), or nil when the system
    /// doesn't say.
    static func gpuCoreCount() -> Int? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AGXAccelerator"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        let property = IORegistryEntryCreateCFProperty(service, "gpu-core-count" as CFString, kCFAllocatorDefault, 0)
        return (property?.takeRetainedValue() as? NSNumber)?.intValue
    }
}

/// A voice of the voice model. Any voice can read any language; each sounds most natural in its own.
struct ListenVoice: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let summary: String
    let nativeLanguage: ListenLanguage

    /// The voices built into Qwen3-TTS CustomVoice.
    static let qwen: [ListenVoice] = [
        ListenVoice(id: "ryan", name: "Ryan", summary: "Male, energetic", nativeLanguage: .english),
        ListenVoice(id: "aiden", name: "Aiden", summary: "Male, bright American", nativeLanguage: .english),
        ListenVoice(id: "vivian", name: "Vivian", summary: "Female, bright", nativeLanguage: .chinese),
        ListenVoice(id: "serena", name: "Serena", summary: "Female, warm and gentle", nativeLanguage: .chinese),
        ListenVoice(id: "uncle_fu", name: "Uncle Fu", summary: "Male, low and mellow", nativeLanguage: .chinese),
        ListenVoice(id: "dylan", name: "Dylan", summary: "Male, Beijing accent", nativeLanguage: .chinese),
        ListenVoice(id: "eric", name: "Eric", summary: "Male, Sichuan accent", nativeLanguage: .chinese),
        ListenVoice(id: "ono_anna", name: "Ono Anna", summary: "Female, playful", nativeLanguage: .japanese),
        ListenVoice(id: "sohee", name: "Sohee", summary: "Female, warm", nativeLanguage: .korean),
    ]
}

// MARK: - Model files

/// Where the downloaded speech models live: `~/Library/Application Support/LectureTranscribe/SpeechModels`. Not in
/// Caches, so macOS never clears a multi-gigabyte download on its own.
enum SpeechModelFiles {
    /// The 1.7B voice, unquantized. The 0.6B one it replaced read now and then in an odd tone (pleading, breathy) from
    /// sentence to sentence, and can't be told how to read: only the 1.7B models were trained with an instruction.
    static let ttsModelID = "mlx-community/Qwen3-TTS-12Hz-1.7B-CustomVoice-bf16"
    static let ttsTokenizerID = "Qwen/Qwen3-TTS-Tokenizer-12Hz"
    static let alignerModelID = "aufklarer/Qwen3-ForcedAligner-0.6B-4bit"
    /// Qwen3-ASR, which listens to each sentence the voice makes so one that came out as something else is made again.
    static let listenerModelID = "aufklarer/Qwen3-ASR-0.6B-MLX-4bit"

    static var root: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return support
            .appendingPathComponent("LectureTranscribe", isDirectory: true)
            .appendingPathComponent("SpeechModels", isDirectory: true)
    }

    static func directory(for modelID: String) throws -> URL {
        try HuggingFaceDownloader.getCacheDirectory(for: modelID, basePath: root)
    }

    /// Whether all of the voice model's files are on disk (they may still need loading).
    static func isDownloaded() -> Bool {
        ListenVoiceModel.modelIDs.allSatisfy { id in
            guard let directory = try? directory(for: id) else { return false }
            return HuggingFaceDownloader.weightsExist(in: directory)
        }
    }

    static func size() -> Int64 {
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey]) else {
            return 0
        }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey])
            if values?.isRegularFile == true { total += Int64(values?.totalFileAllocatedSize ?? 0) }
        }
        return total
    }

    static func removeAll() throws {
        if FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.removeItem(at: root)
        }
    }
}

// MARK: - Qwen3 (speech-swift, MLX)

/// The models run on the GPU and aren't safe to use from two threads at once, so the voice and the aligner share
/// one serial queue. Running them there also keeps seconds-long GPU work off Swift's shared threads.
private let mlxQueue = DispatchQueue(label: "LectureTranscribe.Listen.MLX", qos: .userInitiated)

private func onMLXQueue<T>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await onMLXQueue { _ in try work() }
}

/// Runs `work` on the MLX queue; `isCancelled` turns true once the calling task is cancelled, so long work can stop
/// between steps.
private func onMLXQueue<T>(_ work: @escaping @Sendable (_ isCancelled: @escaping @Sendable () -> Bool) throws -> T) async throws -> T {
    try Task.checkCancellation()
    let cancelled = CancellationFlag()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            mlxQueue.async {
                continuation.resume(with: Result { try MLXWorkGate.shared.run { try work { cancelled.isSet } } })
            }
        }
    } onCancel: {
        cancelled.set()
    }
}

/// Returns once the MLX work queued so far, a model being freed among it, is done.
func mlxQueueIdle() async {
    await withCheckedContinuation { continuation in mlxQueue.async { continuation.resume() } }
}

private final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

/// Counts the MLX work running (a model loading, a sentence being spoken) so the app can wait for it before it
/// quits. `exit()` destroys MLX's C++ statics, its compile cache among them, so quitting while a sentence was being
/// spoken crashed the thread still using that cache.
final class MLXWorkGate: @unchecked Sendable {
    static let shared = MLXWorkGate()

    private let lock = NSLock()
    private var running = 0
    private var closed = false
    private var whenIdle: [@Sendable () -> Void] = []

    /// Runs `work`, or throws `CancellationError` without running it once the gate is closed.
    func run<T>(_ work: () throws -> T) throws -> T {
        try enter()
        defer { leave() }
        return try work()
    }

    func run<T>(_ work: () async throws -> T) async throws -> T {
        try enter()
        defer { leave() }
        return try await work()
    }

    /// Lets no more work start. Returns true when nothing is running; otherwise `whenIdle` is called, on the thread
    /// that finishes it, once the work already running is done.
    func close(whenIdle: @escaping @Sendable () -> Void) -> Bool {
        lock.withLock {
            closed = true
            guard running > 0 else { return true }
            self.whenIdle.append(whenIdle)
            return false
        }
    }

    private func enter() throws {
        try lock.withLock {
            if closed { throw CancellationError() }
            running += 1
        }
    }

    private func leave() {
        let callbacks = lock.withLock { () -> [@Sendable () -> Void] in
            running -= 1
            guard running == 0 else { return [] }
            defer { whenIdle = [] }
            return whenIdle
        }
        callbacks.forEach { $0() }
    }
}

/// Holds a model that isn't Sendable. Only touched on `mlxQueue` (and while loading, before anything else can
/// reach it).
final class ModelBox<Model>: @unchecked Sendable {
    private let lock = NSLock()
    private var model: Model?
    private let free: (Model) -> Void
    private let returnMemory: () -> Void

    /// `free` lets go of what the model holds before it's dropped, for models that keep part of themselves alive.
    /// `returnMemory` hands what MLX kept back to macOS afterwards (tests pass their own, since starting MLX without
    /// its shaders, as on GitHub's runner, stops the test run).
    init(free: @escaping (Model) -> Void = { _ in }, returnMemory: @escaping () -> Void = MetalBudget.returnSpareMemory) {
        self.free = free
        self.returnMemory = returnMemory
    }

    var value: Model? {
        get { lock.withLock { model } }
        set { lock.withLock { model = newValue } }
    }

    /// Frees the model on `mlxQueue` and hands its memory back to macOS. Freeing it removes its compiled graphs from
    /// MLX's compile cache, which must not happen while the other model is using that cache there. Without a model
    /// (the voice was never loaded) there's nothing to free, and MLX isn't touched.
    func release() {
        let old: Model? = lock.withLock {
            defer { model = nil }
            return model
        }
        guard let old else { return }
        let held = ModelBox(free: free, returnMemory: returnMemory)
        held.value = old
        let free = free
        let returnMemory = returnMemory
        mlxQueue.async {
            // Once the app is quitting the model stays until the process ends.
            try? MLXWorkGate.shared.run {
                if let model = held.value { free(model) }
                held.value = nil
                // MLX keeps freed memory to reuse it, so without this the app kept the models' gigabytes until it
                // quit.
                returnMemory()
            }
        }
    }
}

enum SpeechEngineError: LocalizedError {
    case notLoaded
    case noAudio
    case noVoice(String)

    var errorDescription: String? {
        switch self {
        case .notLoaded: return "The voice isn't loaded yet."
        case .noAudio: return "The voice didn't produce any audio for this sentence."
        case .noVoice(let voice): return "The voice “\(voice)” isn't in the downloaded voice model."
        }
    }
}

/// Qwen3-TTS 1.7B CustomVoice: nine built-in voices, ten languages, 24 kHz audio, told how to read (`instruction`).
final class Qwen3Synthesizer: SpeechSynthesizer, @unchecked Sendable {
    /// How every sentence is read. Each sentence is made on its own, with no memory of the one before, so without
    /// this the voice picked a mood for each: now and then pleading or breathy in the middle of a calm reading.
    static let instruction = "Read this aloud like a calm, clear lecturer: an even, neutral tone and a steady pace."

    /// `whole-text` marks speech made with each sentence's whole text in the prompt, and `whole-decode` speech decoded
    /// in one pass, both as Qwen's own code does, so sentences saved before (fed a word at a time and read word by
    /// word, or missing a little at every 2-second seam) are made again. The instruction is part of it too, so
    /// changing it makes the speech again.
    let identifier = "qwen3-tts|\(SpeechModelFiles.ttsModelID)|whole-text|whole-decode|\(Qwen3Synthesizer.instruction)"
    /// Unloaded before it's dropped: its audio decoder's compiled pass keeps the decoder, and its half a gigabyte of
    /// weights, alive after the model is gone.
    private let box = ModelBox<Qwen3TTSModel>(free: { $0.unload() })

    var isLoaded: Bool { box.value != nil }

    func load(progress: @escaping @Sendable (Double, String) -> Void) async throws {
        guard box.value == nil else { return }
        // Waits for a model being freed on the MLX queue, since loading compiles graphs into the same cache.
        try await onMLXQueue {}
        let model = try await MLXWorkGate.shared.run { try await Qwen3TTSModel.fromPretrained(
            modelId: SpeechModelFiles.ttsModelID,
            tokenizerModelId: SpeechModelFiles.ttsTokenizerID,
            cacheDir: try SpeechModelFiles.directory(for: SpeechModelFiles.ttsModelID),
            tokenizerCacheDir: try SpeechModelFiles.directory(for: SpeechModelFiles.ttsTokenizerID),
            progressHandler: { fraction, message in progress(fraction, message) }
        ) }
        box.value = model
    }

    func synthesize(_ texts: [String], voice: String, language: ListenLanguage) async throws -> [SynthesizedSpeech] {
        let box = box
        let made = try await onMLXQueue { isCancelled in
            guard let model = box.value else { throw SpeechEngineError.notLoaded }
            return try model.synthesizeVoiceBatch(
                texts: texts, language: language.rawValue, speaker: voice, instruct: Self.instruction
            ) {
                if isCancelled() { throw CancellationError() }
            }
        }
        return made.map { SynthesizedSpeech(samples: $0, sampleRate: 24_000) }
    }

    func unload() {
        box.release()
    }
}

/// Qwen3-ForcedAligner 0.6B (4-bit): word times for any speech and its text, whatever voice made it.
final class Qwen3Aligner: WordAligner, @unchecked Sendable {
    let identifier = "qwen3-aligner|\(SpeechModelFiles.alignerModelID)"
    private let box = ModelBox<Qwen3ForcedAligner>()

    var isLoaded: Bool { box.value != nil }

    func load(progress: @escaping @Sendable (Double, String) -> Void) async throws {
        guard box.value == nil else { return }
        try await onMLXQueue {}
        let aligner = try await MLXWorkGate.shared.run { try await Qwen3ForcedAligner.fromPretrained(
            modelId: SpeechModelFiles.alignerModelID,
            cacheDir: try SpeechModelFiles.directory(for: SpeechModelFiles.alignerModelID),
            progressHandler: { fraction, message in progress(fraction, message) }
        ) }
        box.value = aligner
    }

    func align(samples: [Float], sampleRate: Int, text: String, language: ListenLanguage) async throws -> [AlignedWordTime] {
        let box = box
        return try await onMLXQueue {
            guard let aligner = box.value else { throw SpeechEngineError.notLoaded }
            return aligner.align(audio: samples, text: text, sampleRate: sampleRate, language: language.displayName)
                .map { AlignedWordTime(text: $0.text, start: Double($0.startTime), end: Double($0.endTime)) }
        }
    }

    func unload() {
        box.release()
    }
}

/// Qwen3-ASR 0.6B (4-bit): writes down what the voice said, so a sentence it moaned, mumbled or made up is caught.
final class Qwen3Listener: SpeechListener, @unchecked Sendable {
    let identifier = "qwen3-asr|\(SpeechModelFiles.listenerModelID)"
    private let box = ModelBox<Qwen3ASRModel>(free: { $0.unload() })

    var isLoaded: Bool { box.value != nil }

    func load(progress: @escaping @Sendable (Double, String) -> Void) async throws {
        guard box.value == nil else { return }
        try await onMLXQueue {}
        let model = try await MLXWorkGate.shared.run { try await Qwen3ASRModel.fromPretrained(
            modelId: SpeechModelFiles.listenerModelID,
            cacheDir: try SpeechModelFiles.directory(for: SpeechModelFiles.listenerModelID),
            progressHandler: { fraction, message in progress(fraction, message) }
        ) }
        box.value = model
    }

    func transcribe(samples: [Float], sampleRate: Int, language: ListenLanguage) async throws -> String {
        let box = box
        return try await onMLXQueue {
            guard let model = box.value else { throw SpeechEngineError.notLoaded }
            let hint = language == .automatic ? nil : language.displayName
            return model.transcribe(audio: samples, sampleRate: sampleRate, language: hint)
        }
    }

    func unload() {
        box.release()
    }
}

// MARK: - Speaking sentences

/// Spots speech the voice got wrong, so it can be made again. Qwen3-TTS now and then crackles through a sentence:
/// made eight times, most takes of a sentence had no crackle and one or two had 20 or 30 clicks, alone or in a batch,
/// in speech-swift's own path too, and lowering the temperature made it worse. It can also run on, babbling, to its
/// length cap, or say nothing.
enum SpeechCheck {
    /// More clicks than this is a crackle. A clean take has a few at most, from a sharp "t" or "s".
    static let allowedClicks = 5

    /// How wrong a take sounds: 0 when it's fine, more the worse it is.
    static func faults(in speech: SynthesizedSpeech, words: Int) -> Int {
        guard !speech.samples.isEmpty else { return 1_000 }
        var faults = 0
        let clickCount = clicks(in: speech.samples)
        if clickCount > allowedClicks { faults += clickCount }
        // People say about 2.5 words a second; two seconds plus a second a word is babbling.
        let seconds = Double(speech.samples.count) / Double(max(speech.sampleRate, 1))
        if seconds > 2 + Double(max(words, 1)) { faults += 1_000 }
        return faults
    }

    /// Least share of the words a take must get right: below this it said something else (moaned, mumbled, made words
    /// up) and is made again. Lenient, since the listener mishears now and then too, mostly names and rare words.
    static let leastAgreement = 0.6

    /// How far what was heard is from what the voice was asked to say: 0 when they agree well enough, else up to 100
    /// (nothing like it at all). Comparable with a crackle's clicks; a take that babbles to its cap is worse still.
    static func mismatch(heard: String, expected: String, language: ListenLanguage) -> Int {
        let score = agreement(heard: heard, expected: expected, language: language)
        return score >= leastAgreement ? 0 : Int(((1 - score) * 100).rounded())
    }

    /// From 0 to 1, how well what was heard matches what was expected: the words both say in the same order, over
    /// the larger count of the two, so saying other words, more words or none all score low. The listener writes
    /// numbers as digits, so both are compared written out. Languages without spaces are compared a character at a
    /// time.
    static func agreement(heard: String, expected: String, language: ListenLanguage) -> Double {
        let mine = tokens(expected, language: language)
        let theirs = tokens(SpokenNumbers.spoken(SpokenSymbols.spoken(heard, language: language), language: language), language: language)
        guard !mine.isEmpty else { return 1 }
        guard !theirs.isEmpty else { return 0 }
        return Double(commonInOrder(mine, theirs)) / Double(max(mine.count, theirs.count))
    }

    private static func tokens(_ text: String, language: ListenLanguage) -> [String] {
        let lowered = text.lowercased()
        if !SpokenSymbols.isSpaced(language) {
            return lowered.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map { String($0) }
        }
        return lowered.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    /// The length of the longest run of words the two share in the same order (not necessarily next to each other).
    private static func commonInOrder(_ a: [String], _ b: [String]) -> Int {
        var previous = [Int](repeating: 0, count: b.count + 1)
        for word in a {
            var current = [Int](repeating: 0, count: b.count + 1)
            for (index, other) in b.enumerated() {
                current[index + 1] = word == other ? previous[index] + 1 : max(previous[index + 1], current[index])
            }
            previous = current
        }
        return previous[b.count]
    }

    /// Samples that jump from the one before by more than a quarter of full scale and half the take's peak, and by
    /// several times more than the samples around them do: a click stands alone in smooth speech. The hiss of an "s"
    /// or "t" swings as far from sample to sample for a few milliseconds on end; the 1.7B voice's crisper consonants
    /// made a jump-size rule alone take nearly half its clean sentences for crackles.
    static func clicks(in samples: [Float]) -> Int {
        guard samples.count > 1 else { return 0 }
        var peak: Float = 0
        vDSP_maxmgv(samples, 1, &peak, vDSP_Length(samples.count))
        let threshold = max(0.25, peak * 0.5)
        // Each sample's step from the one before (Accelerate, since the app runs as a debug build from source).
        var steps = [Float](repeating: 0, count: samples.count - 1)
        samples.withUnsafeBufferPointer { buffer in
            vDSP_vsub(buffer.baseAddress!, 1, buffer.baseAddress! + 1, 1, &steps, 1, vDSP_Length(samples.count - 1))
        }
        var largest: Float = 0
        vDSP_maxmgv(steps, 1, &largest, vDSP_Length(steps.count))
        guard largest > threshold else { return 0 }
        var count = 0
        steps.withUnsafeBufferPointer { buffer in
            let base = buffer.baseAddress!
            func squared(_ range: Range<Int>) -> Float {
                guard !range.isEmpty else { return 0 }
                var sum: Float = 0
                vDSP_svesq(base + range.lowerBound, 1, &sum, vDSP_Length(range.count))
                return sum
            }
            for index in steps.indices where abs(steps[index]) > threshold {
                // The steps within 2 ms either side (at 24 kHz), leaving out the jump and the step just before and
                // after it.
                let low = max(0, index - clickNeighbourhood)
                let high = min(steps.count, index + clickNeighbourhood + 1)
                let gapLow = max(low, index - 1)
                let gapHigh = min(high, index + 2)
                let around = squared(low..<gapLow) + squared(gapHigh..<high)
                let others = (gapLow - low) + (high - gapHigh)
                let typical = (around / Float(max(others, 1))).squareRoot()
                if abs(steps[index]) > Float(clickStandout) * typical { count += 1 }
            }
        }
        return count
    }

    /// How many samples either side a jump is compared with, and how many times bigger than their steps it must be.
    static let clickNeighbourhood = 48
    static let clickStandout = 4.0
}

/// Speaks sentences and times their words: the voice makes the audio, several sentences at once, and the aligner
/// listens to each for when its words are said.
struct SentenceSpeaker: Sendable {
    let synthesizer: any SpeechSynthesizer
    let aligner: any WordAligner
    /// Listens to each take and has it made again when it didn't say its sentence. Without one, only how a take
    /// sounds is checked (crackling, babbling on, silence).
    var listener: (any SpeechListener)? = nil

    /// Part of the key sentences are saved under. `spoken-numbers` marks speech made with numbers written out as
    /// words (`SpokenNumbers`), so sentences saved before, with numbers that were never highlighted in time, are
    /// made again; `listened` marks speech checked by the listener, so takes saved unchecked (a sentence moaned or
    /// made up, played every time after) are made again too; `even-tone` marks speech kept for its pitch and pace and
    /// brought to one loudness, and `paced` speech with drawn-out takes sped up to the usual pace (`SpeechTone`).
    var identifier: String {
        "\(synthesizer.identifier)+\(aligner.identifier)+spoken-numbers+even-tone+paced" + (listener == nil ? "" : "+listened")
    }

    /// How many more times a sentence that came out wrong (`SpeechCheck`) is made, keeping the best take.
    static let retries = 2

    func speak(_ sentences: [ReadingSentence], voice: String, language: ListenLanguage) async throws -> [SpokenSentence] {
        let texts = sentences.map { $0.voiceText(in: language) }
        var audio = try await synthesizer.synthesize(texts, voice: voice, language: language)
        guard audio.count == sentences.count else { throw SpeechEngineError.noAudio }
        // Sentences that came out wrong are made again together, and the take with the fewest faults is kept.
        let wordCounts = texts.map { $0.split(whereSeparator: \.isWhitespace).count }
        // A take in an odd tone shows as a pitch, or a pace, well off the voice's usual one in this batch (`SpeechTone`).
        let syllables = texts.map { SpeechTone.syllables(in: $0, language: language) }
        let pitches = audio.map { SpeechTone.medianPitch(of: $0.samples, sampleRate: $0.sampleRate) }
        var paces = audio.indices.map { SpeechTone.pace(of: audio[$0].samples, sampleRate: audio[$0].sampleRate, syllables: syllables[$0]) }
        let usual = UsualDelivery(pitch: SpeechTone.usualPitch(of: pitches), pace: SpeechTone.usualPace(of: paces))
        var faults: [Int] = []
        for index in audio.indices {
            faults.append(try await self.faults(in: audio[index], pitch: pitches[index], pace: paces[index], usual: usual,
                                                text: texts[index], words: wordCounts[index], language: language))
        }
        for _ in 0..<Self.retries {
            let redo = faults.indices.filter { faults[$0] > 0 }
            guard !redo.isEmpty else { break }
            try Task.checkCancellation()
            let again = try await synthesizer.synthesize(redo.map { texts[$0] }, voice: voice, language: language)
            guard again.count == redo.count else { break }
            for (take, index) in zip(again, redo) {
                let pitch = SpeechTone.medianPitch(of: take.samples, sampleRate: take.sampleRate)
                let pace = SpeechTone.pace(of: take.samples, sampleRate: take.sampleRate, syllables: syllables[index])
                let takeFaults = try await self.faults(in: take, pitch: pitch, pace: pace, usual: usual,
                                                       text: texts[index], words: wordCounts[index], language: language)
                if takeFaults < faults[index] {
                    audio[index] = take
                    faults[index] = takeFaults
                    paces[index] = pace
                }
            }
        }
        var spoken: [SpokenSentence] = []
        for (index, sentence) in sentences.enumerated() {
            try Task.checkCancellation()
            var speech = audio[index]
            if speech.samples.isEmpty {
                // Rarely the voice ends a sentence before saying anything. A short silence keeps the reading going
                // (its words are highlighted in turn) rather than losing the whole document over it.
                speech.samples = [Float](repeating: 0, count: speech.sampleRate / 2)
            }
            // A take still drawn out is sped up to the usual pace, and every sentence is brought to one loudness, so
            // none drags or stands out louder or quieter than the one before.
            speech.samples = SpeechTone.paced(speech.samples, sampleRate: speech.sampleRate, pace: paces[index], usual: usual.pace)
            speech.samples = SpeechTone.leveled(speech.samples, sampleRate: speech.sampleRate)
            // A sentence still plays if timing fails; its words are then spread over it by length.
            let aligned = (try? await aligner.align(samples: speech.samples, sampleRate: speech.sampleRate, text: texts[index], language: language)) ?? []
            spoken.append(SpokenSentence(
                samples: speech.samples,
                sampleRate: speech.sampleRate,
                wordTimes: Self.wordTimes(for: sentence, aligned: aligned, samples: speech.samples, sampleRate: speech.sampleRate, language: language)
            ))
        }
        return spoken
    }

    /// The voice's usual pitch and pace in a batch, which each take is held to.
    private struct UsualDelivery {
        var pitch: Double?
        var pace: Double?
    }

    /// How wrong a take is: how it sounds (`SpeechCheck.faults`), how far its pitch and pace are from the voice's
    /// usual ones (`SpeechTone`) and, with a listener, how far what it says is from `text`. A take that babbled to its
    /// cap or said nothing isn't judged further; it's already as bad as it gets.
    private func faults(in speech: SynthesizedSpeech, pitch: Double?, pace: Double?, usual: UsualDelivery, text: String,
                        words: Int, language: ListenLanguage) async throws -> Int {
        let sound = SpeechCheck.faults(in: speech, words: words)
        guard sound < 1_000 else { return sound }
        let judged = sound + SpeechTone.pitchFaults(pitch: pitch, usual: usual.pitch)
            + SpeechTone.paceFaults(pace: pace, usual: usual.pace)
        guard let listener else { return judged }
        do {
            let heard = try await listener.transcribe(samples: speech.samples, sampleRate: speech.sampleRate, language: language)
            return judged + SpeechCheck.mismatch(heard: heard, expected: text, language: language)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // The listener failing is no reason to lose the sentence: it's judged on how it sounds alone.
            return judged
        }
    }

    /// When each of the sentence's words is said. The aligner times the words the voice said (a number is several),
    /// so each word of the sentence runs from the start of the first of its spoken words to the end of the last.
    static func wordTimes(for sentence: ReadingSentence, aligned: [AlignedWordTime], samples: [Float], sampleRate: Int, language: ListenLanguage) -> [WordTime] {
        let groups = sentence.spokenWords(in: language)
        let spokenWords = groups.flatMap { $0 }
        let duration = Double(samples.count) / Double(max(sampleRate, 1))
        // The aligner tends to start the word after a pause where the pause begins.
        let times = SpeechPauses.movingStarts(
            of: WordTimingMatcher.timings(for: spokenWords, aligned: aligned, duration: duration),
            outOf: SpeechPauses.find(in: samples, sampleRate: sampleRate),
            words: spokenWords,
            duration: duration
        )
        var result: [WordTime] = []
        var next = 0
        for group in groups {
            let first = times[next]
            let last = times[next + group.count - 1]
            result.append(WordTime(start: first.start, end: max(last.end, first.start)))
            next += group.count
        }
        return result
    }
}
