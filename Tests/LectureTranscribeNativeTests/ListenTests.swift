import AppKit
import Foundation
import XCTest

@testable import LectureTranscribeNative

// MARK: - Fakes

/// A voice that "speaks" each sentence as a short burst of silence and records what it was asked to say and how
/// many at a time, so the reader can be tested without downloading or running the real models. Each word lasts
/// `secondsPerWord`, and each batch takes `secondsToMake` (cut short when the task is cancelled).
final class FakeSynthesizer: SpeechSynthesizer, @unchecked Sendable {
    let identifier: String
    let secondsPerWord: Double
    let secondsToMake: Double
    var failure: Error?
    static let sampleRate = 1_000
    private let lock = NSLock()
    private var said: [String] = []
    private var batches: [Int] = []
    private var loaded = false

    init(identifier: String = "fake-voice", secondsPerWord: Double = 0.1, secondsToMake: Double = 0) {
        self.identifier = identifier
        self.secondsPerWord = secondsPerWord
        self.secondsToMake = secondsToMake
    }

    var spoken: [String] { lock.withLock { said } }
    var batchSizes: [Int] { lock.withLock { batches } }
    var isLoaded: Bool { lock.withLock { loaded } }

    func load(progress: @escaping @Sendable (Double, String) -> Void) async throws {
        progress(1, "Loaded")
        lock.withLock { loaded = true }
    }

    func synthesize(_ texts: [String], voice: String, language: ListenLanguage) async throws -> [SynthesizedSpeech] {
        if secondsToMake > 0 { try await Task.sleep(for: .seconds(secondsToMake)) }
        if let failure { throw failure }
        lock.withLock {
            said.append(contentsOf: texts)
            batches.append(texts.count)
        }
        return texts.map { text in
            let words = text.split(separator: " ").count
            return SynthesizedSpeech(
                samples: [Float](repeating: 0, count: Int(Double(max(words, 1) * Self.sampleRate) * secondsPerWord)),
                sampleRate: Self.sampleRate
            )
        }
    }

    func unload() {
        lock.withLock { loaded = false }
    }
}

/// A voice whose takes are given in advance, batch by batch: clean, crackling, babbling, in a voice seven semitones up
/// (`high`), or drawn out at half the pace (`slow`). A clean take lasts as long as its sentence takes to say at 3.4
/// syllables a second. Records what each batch was asked to say.
final class ScriptedSynthesizer: SpeechSynthesizer, @unchecked Sendable {
    enum Take { case clean, crackle, babble, high, slow }
    let identifier = "scripted-voice"
    private let lock = NSLock()
    private var takes: [[Take]]
    private var said: [[String]] = []

    init(takes: [[Take]]) { self.takes = takes }

    var batches: [[String]] { lock.withLock { said } }
    var isLoaded: Bool { true }
    func load(progress: @escaping @Sendable (Double, String) -> Void) async throws {}
    func unload() {}

    func synthesize(_ texts: [String], voice: String, language: ListenLanguage) async throws -> [SynthesizedSpeech] {
        let batch = lock.withLock { () -> [Take] in
            said.append(texts)
            return takes.isEmpty ? [] : takes.removeFirst()
        }
        return texts.indices.map { index in
            let take = batch.indices.contains(index) ? batch[index] : .clean
            let rate = 24_000
            let natural = max(Double(SpeechTone.syllables(in: texts[index], language: .english)) / 3.4, 1)
            let seconds = take == .babble ? 30.0 : (take == .slow ? natural * 2 : natural)
            let pitch = take == .high ? 330.0 : 220.0
            var samples = (0..<Int(seconds * Double(rate))).map { Float(sin(Double($0) * 2 * .pi * pitch / Double(rate)) * 0.5) }
            if take == .crackle {
                for at in stride(from: 1_000, to: samples.count - 1, by: 1_000) { samples[at] = -samples[at - 1] - 0.4 }
            }
            return SynthesizedSpeech(samples: samples, sampleRate: rate)
        }
    }
}

/// Times each word a tenth of a second after the one before, as the fake voice speaks them.
final class FakeAligner: WordAligner, @unchecked Sendable {
    let identifier = "fake-aligner"
    var isLoaded = true

    func load(progress: @escaping @Sendable (Double, String) -> Void) async throws {}

    func align(samples: [Float], sampleRate: Int, text: String, language: ListenLanguage) async throws -> [AlignedWordTime] {
        text.split(separator: " ").enumerated().map { index, word in
            AlignedWordTime(text: String(word), start: Double(index) * 0.1, end: Double(index) * 0.1 + 0.08)
        }
    }

    func unload() {}
}

/// Hears what it's told to, one answer per take in the order they're listened to (silence once it runs out), and
/// counts the takes. `failure` makes every take fail to be heard.
final class ScriptedListener: SpeechListener, @unchecked Sendable {
    let identifier = "scripted-listener"
    var isLoaded: Bool { true }
    var failure: Error?
    private let lock = NSLock()
    private var answers: [String]
    private var count = 0

    init(hears answers: [String]) { self.answers = answers }

    var takesHeard: Int { lock.withLock { count } }
    func load(progress: @escaping @Sendable (Double, String) -> Void) async throws {}
    func unload() {}

    func transcribe(samples: [Float], sampleRate: Int, language: ListenLanguage) async throws -> String {
        if let failure { throw failure }
        return lock.withLock {
            count += 1
            return answers.isEmpty ? "" : answers.removeFirst()
        }
    }
}

/// A Listen model with a fake voice (already downloaded, unless `downloader` says otherwise), making `sentencesAtOnce` sentences at a time, with its own saved text, settings
/// and saved speech in `directory`. By default its audio device fails at once, so tests don't use this Mac's speakers.
@MainActor
func makeTestListenModel(
    directory: URL,
    synthesizer: FakeSynthesizer = FakeSynthesizer(),
    sentencesAtOnce: Int = 2,
    player: ListenAudioPlayer? = nil,
    mlxWork: MLXWorkGate = MLXWorkGate(),
    defaults: UserDefaults = InMemoryDefaults(),
    downloader: FakeDownloader = FakeDownloader(downloaded: true),
    listener: (any SpeechListener)? = nil
) -> ListenModel {
    let model = ListenModel(
        synthesizer: synthesizer,
        aligner: FakeAligner(),
        listener: listener,
        store: SpokenSentenceStore(root: directory.appendingPathComponent("listen_audio", isDirectory: true)),
        defaults: defaults,
        textFileURL: directory.appendingPathComponent("listen.txt"),
        player: player ?? makeSlowDevicePlayer(delay: 0),
        mlxWork: mlxWork,
        downloader: downloader
    )
    model.sentencesAtOnce = sentencesAtOnce
    return model
}

/// An audio device that takes `delay` to wake and then can't be used, so tests don't depend on this Mac's speakers.
struct SlowDeviceError: LocalizedError {
    var errorDescription: String? { "The device didn't start." }
}

@MainActor
func makeSlowDevicePlayer(delay: TimeInterval) -> ListenAudioPlayer {
    ListenAudioPlayer { _ in
        Thread.sleep(forTimeInterval: delay)
        throw SlowDeviceError()
    }
}

// MARK: - Splitting text

final class ReadingDocumentTests: XCTestCase {
    private func words(_ document: ReadingDocument, _ sentence: Int) -> [String] {
        document.sentences[sentence].words.map(\.text)
    }

    private func substring(_ text: String, _ range: NSRange) -> String {
        (text as NSString).substring(with: range)
    }

    func testSplitsSentencesAndTrimsPunctuationFromWords() {
        let text = "Hello, world! This is “Listen.” Isn't it (really) nice?"
        let document = ReadingDocument(text: text)
        XCTAssertEqual(document.sentences.count, 3)
        XCTAssertEqual(words(document, 0), ["Hello", "world"])
        XCTAssertEqual(words(document, 1), ["This", "is", "Listen"])
        XCTAssertEqual(words(document, 2), ["Isn't", "it", "really", "nice"])
        // Ranges point at exactly the word in the text, which is what gets highlighted.
        for sentence in document.sentences {
            for word in sentence.words {
                XCTAssertEqual(substring(text, word.range), word.text)
            }
        }
        XCTAssertEqual(substring(text, document.sentences[0].range), "Hello, world!")
    }

    func testHeadingsAndListItemsAreTheirOwnSentences() {
        let text = "# Chapter One\nIt was a dark night.\n- First point\n- Second point"
        let document = ReadingDocument(text: text)
        XCTAssertEqual(document.sentences.map(\.spokenText), ["Chapter One", "It was a dark night.", "- First point", "- Second point"])
        XCTAssertEqual(words(document, 2), ["First", "point"])
    }

    func testLinesWrappedMidSentenceAreJoined() {
        let text = "This sentence was wrapped\nby an email program. Next one.\nHeading\nA capitalised line stays apart."
        let document = ReadingDocument(text: text)
        XCTAssertEqual(document.sentences.map { words(document, document.sentences.firstIndex(of: $0)!).joined(separator: " ") }, [
            "This sentence was wrapped by an email program",
            "Next one",
            "Heading",
            "A capitalised line stays apart",
        ])
    }

    func testVeryLongSentencesAreSplitAtAPause() {
        let clause = "and the reading went on and on without a full stop in sight"
        let text = Array(repeating: clause, count: 12).joined(separator: ", ") + "."
        let document = ReadingDocument(text: text)
        XCTAssertGreaterThan(document.sentences.count, 1)
        for sentence in document.sentences {
            XCTAssertLessThanOrEqual(sentence.range.length, ReadingDocument.maxSentenceLength)
        }
        // Nothing is lost or read twice.
        XCTAssertEqual(document.wordCount, 12 * clause.split(separator: " ").count)
    }

    /// The sentence tokenizer ends a sentence at "p." and the like; the piece is joined onto the next.
    func testAnAbbreviationDoesntEndTheSentence() {
        let text = "Act 1: pp. 67–79 p. 67 (1.1.1–4) Spot it: the opening. See e.g. the storm."
        let document = ReadingDocument(text: text)
        XCTAssertEqual(document.sentences.map(\.spokenText), [
            "Act 1: pp. 67–79 p. 67 (1.1.1–4) Spot it: the opening.",
            "See e.g. the storm.",
        ])
    }

    /// A one-word sentence is read with the next (or, last in its paragraph, the one before): alone, the voice drags it
    /// out or babbles. Two words are fine alone, and a paragraph that's only one word stays as it is.
    func testOneWordSentencesAreReadWithTheirNeighbours() {
        let text = "Speak to the mariners. Bestir! Bestir! To cabin! Silence!\nHeading\nNext one. Here."
        let document = ReadingDocument(text: text)
        XCTAssertEqual(document.sentences.map(\.spokenText), [
            "Speak to the mariners.",
            "Bestir! Bestir!",
            "To cabin! Silence!",
            "Heading",
            "Next one. Here.",
        ])
        XCTAssertEqual(document.wordCount, 13)
    }

    func testChineseIsSplitIntoWords() {
        let document = ReadingDocument(text: "我喜欢读书。")
        XCTAssertEqual(document.sentences.count, 1)
        XCTAssertGreaterThan(document.sentences[0].words.count, 1)
    }

    func testTextWithNothingToSayHasNoSentences() {
        XCTAssertTrue(ReadingDocument(text: "  \n*** \n — \n").isEmpty)
        XCTAssertTrue(ReadingDocument(text: "").isEmpty)
    }

    func testSpokenTextDropsFormattingMarks() {
        let document = ReadingDocument(text: "## **Bold** idea")
        XCTAssertEqual(document.sentences[0].spokenText, "Bold idea")
    }

    func testClickFindsTheWordUnderIt() {
        let text = "One two. Three four."
        let document = ReadingDocument(text: text)
        let three = (text as NSString).range(of: "Three")
        XCTAssertEqual(document.position(at: three.location + 2), ReadingPosition(sentence: 1, word: 0))
        XCTAssertEqual(document.position(at: 0), ReadingPosition(sentence: 0, word: 0))
        // Between words: the next word.
        XCTAssertEqual(document.position(at: (text as NSString).range(of: " four").location), ReadingPosition(sentence: 1, word: 1))
        XCTAssertNil(document.position(at: (text as NSString).length))
    }
}

// MARK: - Word timing

final class WordTimingMatcherTests: XCTestCase {
    private func aligned(_ items: [(String, Double, Double)]) -> [AlignedWordTime] {
        items.map { AlignedWordTime(text: $0.0, start: $0.1, end: $0.2) }
    }

    func testMatchingWordsGetTheAlignersTimes() {
        let times = WordTimingMatcher.timings(
            for: ["Hello", "world"],
            aligned: aligned([("hello", 0.1, 0.4), ("world", 0.5, 0.9)]),
            duration: 1
        )
        XCTAssertEqual(times, [WordTime(start: 0.1, end: 0.4), WordTime(start: 0.5, end: 0.9)])
    }

    func testAWordTheAlignerSkippedIsPlacedBetweenItsNeighbours() {
        let times = WordTimingMatcher.timings(
            for: ["one", "two", "three"],
            aligned: aligned([("one", 0, 0.2), ("three", 0.6, 0.8)]),
            duration: 1
        )
        XCTAssertEqual(times[1].start, 0.2, accuracy: 1e-9)
        XCTAssertEqual(times[1].end, 0.6, accuracy: 1e-9)
        XCTAssertEqual(times[2], WordTime(start: 0.6, end: 0.8))
    }

    func testAnExtraAlignedWordIsSkipped() {
        let times = WordTimingMatcher.timings(
            for: ["one", "three"],
            aligned: aligned([("one", 0, 0.2), ("two", 0.3, 0.4), ("three", 0.6, 0.8)]),
            duration: 1
        )
        XCTAssertEqual(times, [WordTime(start: 0, end: 0.2), WordTime(start: 0.6, end: 0.8)])
    }

    func testAWordSplitInTwoByTheAlignerSpansBothParts() {
        let times = WordTimingMatcher.timings(
            for: ["a", "well-known", "fact"],
            aligned: aligned([("a", 0, 0.1), ("well", 0.2, 0.4), ("known", 0.4, 0.7), ("fact", 0.8, 1.0)]),
            duration: 1.2
        )
        XCTAssertEqual(times[1], WordTime(start: 0.2, end: 0.7))
        XCTAssertEqual(times[2], WordTime(start: 0.8, end: 1.0))
    }

    func testTwoWordsTheAlignerJoinedShareItsTime() {
        let times = WordTimingMatcher.timings(
            for: ["New", "York", "rocks"],
            aligned: aligned([("newyork", 0, 0.8), ("rocks", 1.0, 1.4)]),
            duration: 1.5
        )
        XCTAssertEqual(times[0].start, 0, accuracy: 1e-9)
        XCTAssertEqual(times[1].end, 0.8, accuracy: 1e-9)
        XCTAssertLessThan(times[0].end, times[1].end)
        XCTAssertEqual(times[2], WordTime(start: 1.0, end: 1.4))
    }

    func testWithoutAlignmentWordsAreSpreadByLength() {
        let times = WordTimingMatcher.timings(for: ["a", "bbb"], aligned: [], duration: 4)
        XCTAssertEqual(times[0].start, 0, accuracy: 1e-9)
        XCTAssertEqual(times[0].end, 1, accuracy: 1e-9)
        XCTAssertEqual(times[1].end, 4, accuracy: 1e-9)
    }

    func testTimesOnlyMoveForwardAndStayInsideTheAudio() {
        let times = WordTimingMatcher.timings(
            for: ["one", "two", "three"],
            aligned: aligned([("one", 0.5, 0.6), ("two", 0.2, 0.3), ("three", 3, 4)]),
            duration: 2
        )
        XCTAssertEqual(times.map(\.start), times.map(\.start).sorted())
        XCTAssertTrue(times.allSatisfy { $0.end <= 2 && $0.start <= $0.end })
    }

    func testTheWordBeingSpokenIsTheLastOneThatStarted() {
        let times = [WordTime(start: 0.2, end: 0.4), WordTime(start: 0.5, end: 0.7), WordTime(start: 0.9, end: 1.1)]
        XCTAssertEqual(WordTimingMatcher.wordIndex(at: 0, in: times), 0)
        XCTAssertEqual(WordTimingMatcher.wordIndex(at: 0.45, in: times), 0)
        XCTAssertEqual(WordTimingMatcher.wordIndex(at: 0.5, in: times), 1)
        XCTAssertEqual(WordTimingMatcher.wordIndex(at: 5, in: times), 2)
        XCTAssertNil(WordTimingMatcher.wordIndex(at: 1, in: []))
    }
}

// MARK: - Saved speech

final class SpokenSentenceStoreTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testSavedSentencesComeBackTheSame() {
        let store = SpokenSentenceStore(root: root)
        let sentence = SpokenSentence(samples: [0, 0.5, -0.25, 1], sampleRate: 24_000, wordTimes: [WordTime(start: 0, end: 0.1)])
        let key = SpokenSentenceStore.key(text: "Hi.", engine: "e", voice: "ryan", language: "english")
        XCTAssertNil(store.load(key))
        store.save(sentence, key: key)
        XCTAssertEqual(store.load(key), sentence)
        XCTAssertGreaterThan(store.size(), 0)
        store.removeAll()
        XCTAssertNil(store.load(key))
    }

    func testEverythingThatChangesTheSoundChangesTheKey() {
        let base = SpokenSentenceStore.key(text: "Hi.", engine: "e", voice: "ryan", language: "english")
        XCTAssertNotEqual(base, SpokenSentenceStore.key(text: "Hi!", engine: "e", voice: "ryan", language: "english"))
        XCTAssertNotEqual(base, SpokenSentenceStore.key(text: "Hi.", engine: "f", voice: "ryan", language: "english"))
        XCTAssertNotEqual(base, SpokenSentenceStore.key(text: "Hi.", engine: "e", voice: "aiden", language: "english"))
        XCTAssertNotEqual(base, SpokenSentenceStore.key(text: "Hi.", engine: "e", voice: "ryan", language: "french"))
    }

    func testOldSentencesArePruned() throws {
        let store = SpokenSentenceStore(root: root)
        let key = SpokenSentenceStore.key(text: "Old.", engine: "e", voice: "v", language: "l")
        store.save(SpokenSentence(samples: [0], sampleRate: 1, wordTimes: []), key: key)
        let old = Date().addingTimeInterval(-SpokenSentenceStore.maxAge - 60)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: root.appendingPathComponent("\(key).json").path)
        store.prune()
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("\(key).f32").path))
    }
}

// MARK: - Opening files

final class ListenDocumentImporterTests: XCTestCase {
    func testPDFLineBreaksAreJoinedButParagraphsKept() {
        let text = "This line was broken\nby the page, and a hyph-\nenated word too.\n\nNew paragraph."
        XCTAssertEqual(
            ListenDocumentImporter.unwrapLines(text),
            "This line was broken by the page, and a hyphenated word too.\n\nNew paragraph."
        )
    }

    /// A header and footer on every page ("Page 3 of 4" counts as the same line on each) aren't read between pages;
    /// the text, its paragraphs and a line that only repeats twice are.
    func testRepeatedHeadersAndFootersAreLeftOut() {
        let topics = ["Storms", "Islands", "Spirits", "Masques"]
        let pages = (1...4).map { number in
            "Course Reader — Week 3\n\n\(topics[number - 1]) come first\nand run on.\n\nA second paragraph.\n"
                + (number == 2 || number == 3 ? "Twice only\n" : "") + "Page \(number) of 4"
        }
        let cleaned = PDFPageText.withoutHeadersAndFooters(pages)
        // The first page keeps its first line: the document's title.
        XCTAssertEqual(cleaned[0], "Course Reader — Week 3\n\nStorms come first\nand run on.\n\nA second paragraph.")
        XCTAssertEqual(cleaned[1], "\nIslands come first\nand run on.\n\nA second paragraph.\nTwice only")
        // A sentence on every page is text; two pages are too few to tell.
        let sentences = (1...4).map { "Remember to cite your sources.\nBody \($0)." }
        XCTAssertEqual(PDFPageText.withoutHeadersAndFooters(sentences), sentences)
        let two = ["Header\nOne.", "Header\nTwo."]
        XCTAssertEqual(PDFPageText.withoutHeadersAndFooters(two), two)
    }

    func testAPDFsRunningFooterIsntRead() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("reader.pdf")
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, nil))
        for page in 1...4 {
            context.beginPDFPage(nil)
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            let font = [NSAttributedString.Key.font: NSFont.systemFont(ofSize: 12)]
            NSAttributedString(string: "The Tempest — Reading Guide", attributes: font).draw(at: CGPoint(x: 72, y: 740))
            NSAttributedString(string: "Prospero speaks on page \(page).", attributes: font).draw(at: CGPoint(x: 72, y: 400))
            NSAttributedString(string: "Page \(page) of 4", attributes: font).draw(at: CGPoint(x: 72, y: 40))
            NSGraphicsContext.current = nil
            context.endPDFPage()
        }
        context.closePDF()

        let text = try ListenDocumentImporter.text(from: url)
        // Read once, as the title, and not again on every page.
        XCTAssertTrue(text.hasPrefix("The Tempest — Reading Guide"), text)
        XCTAssertEqual(text.components(separatedBy: "Reading Guide").count, 2, text)
        XCTAssertFalse(text.contains("of 4"), text)
        for page in 1...4 { XCTAssertTrue(text.contains("Prospero speaks on page \(page)."), text) }
    }

    func testReadsTextAndHTMLFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let plain = directory.appendingPathComponent("notes.txt")
        try "Plain notes.".write(to: plain, atomically: true, encoding: .utf8)
        XCTAssertEqual(try ListenDocumentImporter.text(from: plain), "Plain notes.")

        let html = directory.appendingPathComponent("page.html")
        try "<html><body><h1>Title</h1><p>Some <b>bold</b> text.</p></body></html>".write(to: html, atomically: true, encoding: .utf8)
        let read = try ListenDocumentImporter.text(from: html)
        XCTAssertTrue(read.contains("Title"))
        XCTAssertTrue(read.contains("Some bold text."))
    }
}

// MARK: - Reading

@MainActor
private func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 5) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition(), Date() < deadline {
        try? await Task.sleep(for: .milliseconds(20))
    }
}

// MARK: - Quitting while speaking

/// Quitting used to crash when a sentence was being spoken: `exit()` destroyed MLX's compile cache while the MLX
/// queue was still using it. The app now waits for that work before it quits.
final class MLXWorkGateTests: XCTestCase {
    func testClosingWhenIdleIsReadyAtOnceAndRefusesNewWork() {
        let gate = MLXWorkGate()
        XCTAssertEqual(try gate.run { 1 }, 1)
        XCTAssertTrue(gate.close { XCTFail("Nothing was running") })
        XCTAssertThrowsError(try gate.run { XCTFail("Ran after the gate closed") }) { error in
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testClosingWaitsForTheWorkRunning() {
        let gate = MLXWorkGate()
        let started = DispatchSemaphore(value: 0)
        let finish = DispatchSemaphore(value: 0)
        let finished = Locked(false)
        DispatchQueue.global().async {
            try? gate.run {
                started.signal()
                finish.wait()
                finished.value = true
            }
        }
        started.wait()

        let idle = expectation(description: "idle")
        XCTAssertFalse(gate.close {
            XCTAssertTrue(finished.value, "Called before the work finished")
            idle.fulfill()
        })
        finish.signal()
        wait(for: [idle], timeout: 5)
    }
}

/// Settings kept in memory, for tests: each test's model gets its own, so tests don't see each other's, and nothing
/// is written to ~/Library/Preferences (a settings domain per test left a file there after every run, even emptied).
/// Every way ListenModel reads and saves its settings is overridden, so none reaches the real storage.
final class InMemoryDefaults: UserDefaults, @unchecked Sendable {
    private let values = Locked<[String: Any]>([:])

    init() {
        super.init(suiteName: nil)!
    }

    override func object(forKey defaultName: String) -> Any? { values.value[defaultName] }
    override func set(_ value: Any?, forKey defaultName: String) { values.update { $0[defaultName] = value } }
    override func set(_ value: Int, forKey defaultName: String) { set(value as Any?, forKey: defaultName) }
    override func set(_ value: Double, forKey defaultName: String) { set(value as Any?, forKey: defaultName) }
    override func set(_ value: Float, forKey defaultName: String) { set(value as Any?, forKey: defaultName) }
    override func set(_ value: Bool, forKey defaultName: String) { set(value as Any?, forKey: defaultName) }
    override func removeObject(forKey defaultName: String) { set(nil as Any?, forKey: defaultName) }
    override func string(forKey defaultName: String) -> String? { object(forKey: defaultName) as? String }
    override func integer(forKey defaultName: String) -> Int { (object(forKey: defaultName) as? NSNumber)?.intValue ?? 0 }
    override func double(forKey defaultName: String) -> Double { (object(forKey: defaultName) as? NSNumber)?.doubleValue ?? 0 }
    override func bool(forKey defaultName: String) -> Bool { (object(forKey: defaultName) as? NSNumber)?.boolValue ?? false }
    override func dictionary(forKey defaultName: String) -> [String: Any]? { object(forKey: defaultName) as? [String: Any] }
    override func dictionaryRepresentation() -> [String: Any] { values.value }
}

final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
    func update(_ change: (inout Value) -> Void) {
        lock.withLock { change(&stored) }
    }
}

final class QuitTests: XCTestCase {
    @MainActor
    func testQuitIsImmediateWhenNothingIsSpeaking() {
        let delegate = AppLifecycleDelegate()
        // So a window another test closes can't make it quit the test run.
        delegate.shouldTerminateAfterLastWindowClosed = { false }
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateNow)
        delegate.prepareToTerminate = { _ in true }
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateNow)
    }

    @MainActor
    func testStoppingForQuitStopsReadingAndClosesTheGate() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let synthesizer = FakeSynthesizer()
        let gate = MLXWorkGate()
        let model = makeTestListenModel(directory: directory, synthesizer: synthesizer, mlxWork: gate)
        model.text = (1...20).map { "Sentence number \($0) is here." }.joined(separator: " ")
        model.play()
        await waitUntil { !synthesizer.spoken.isEmpty }
        XCTAssertFalse(synthesizer.spoken.isEmpty)

        XCTAssertTrue(model.stopForQuit { XCTFail("Nothing was running in the gate") })
        let spokenAtQuit = synthesizer.spoken.count
        try? await Task.sleep(for: .milliseconds(200))
        // Making the speech stopped (a batch already being made may finish), and no more MLX work can start.
        XCTAssertLessThanOrEqual(synthesizer.spoken.count, spokenAtQuit + model.sentencesAtOnce)
        XCTAssertThrowsError(try gate.run {})
    }
}

final class ListenModelTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }


    private func sentences(_ count: Int) -> String {
        (1...count).map { "Sentence number \($0) is here." }.joined(separator: " ")
    }

    @MainActor
    func testPlayMakesEverySentenceInBatchesThenOpensTheReader() async {
        let synthesizer = FakeSynthesizer()
        let model = makeTestListenModel(directory: directory, synthesizer: synthesizer, sentencesAtOnce: 3)
        model.text = sentences(7)
        model.play()
        XCTAssertEqual(model.stage, .preparing)
        XCTAssertFalse(model.isReading)
        XCTAssertNil(model.currentWordRange, "Nothing is highlighted before the reader opens")

        await waitUntil { model.isReading }
        XCTAssertEqual(model.stage, .reading)
        // What the voice is given, numbers written out.
        XCTAssertEqual(Set(synthesizer.spoken), Set(ReadingDocument(text: sentences(7)).sentences.map { $0.voiceText(in: .english) }))
        XCTAssertTrue(synthesizer.spoken.contains("Sentence number seven is here."))
        XCTAssertEqual(synthesizer.batchSizes, [3, 3, 1])
        // After a wait the reader opens ready, at the top, without starting to talk by itself.
        XCTAssertEqual(model.position, ReadingPosition(sentence: 0, word: 0))
        XCTAssertEqual(model.playback, .paused)
        XCTAssertNil(model.preparation)
        model.editText()
    }

    @MainActor
    func testProgressCountsTheSentencesMade() async {
        let synthesizer = FakeSynthesizer(secondsToMake: 0.3)
        let model = makeTestListenModel(directory: directory, synthesizer: synthesizer, sentencesAtOnce: 2)
        model.text = sentences(6)
        model.play()
        await waitUntil { (model.preparation?.done ?? 0) >= 2 }
        XCTAssertEqual(model.preparation?.done, 2)
        XCTAssertEqual(model.preparation?.total, 6)
        XCTAssertEqual(model.preparation?.fraction ?? 0, 1.0 / 3, accuracy: 0.001)
        XCTAssertNotNil(model.preparation?.secondsLeft(at: Date()))
        XCTAssertTrue(model.isPreparing)
        model.cancelPreparing()
    }

    @MainActor
    func testProgressMovesWhileTheFirstBatchIsBeingMade() async throws {
        // One batch holds the whole document, so no sentence is done until it's all done.
        let synthesizer = FakeSynthesizer(secondsToMake: 0.6)
        let model = makeTestListenModel(directory: directory, synthesizer: synthesizer, sentencesAtOnce: 8)
        model.text = sentences(6)
        model.play()
        await waitUntil { model.preparation?.batchStarted != nil }
        let preparation = try XCTUnwrap(model.preparation)
        let started = try XCTUnwrap(preparation.batchStarted)
        XCTAssertEqual(preparation.done, 0)
        XCTAssertFalse(preparation.isMeasured)
        // A guess at how long it takes before anything is made, and a bar that moves with time.
        let leftAtStart = try XCTUnwrap(preparation.secondsLeft(at: started))
        XCTAssertGreaterThan(leftAtStart, 0)
        XCTAssertEqual(preparation.fraction(at: started), 0, accuracy: 0.001)
        XCTAssertGreaterThan(preparation.fraction(at: started.addingTimeInterval(1)), 0)
        XCTAssertLessThan(try XCTUnwrap(preparation.secondsLeft(at: started.addingTimeInterval(1))), leftAtStart)
        await waitUntil { model.isReading }
        // The speed is remembered for next time.
        let remembered = model.rememberedSecondsPerWork(sentencesAtOnce: 8)
        XCTAssertNotEqual(remembered, ListenModel.defaultSecondsPerWork(sentencesAtOnce: 8))
        XCTAssertGreaterThan(remembered, 0.05)
        model.editText()
    }

    func testABatchSlowerThanExpectedNeverLooksDone() {
        let start = Date()
        var preparation = ListenModel.Preparation(done: 0, total: 4)
        preparation.work = 10
        preparation.batchWork = 10
        preparation.batchStarted = start
        preparation.expectedSecondsPerWork = 1
        XCTAssertEqual(preparation.fraction(at: start.addingTimeInterval(5)), 0.5, accuracy: 0.001)
        let late = preparation.fraction(at: start.addingTimeInterval(12))
        let later = preparation.fraction(at: start.addingTimeInterval(60))
        XCTAssertGreaterThan(late, 0.9)
        XCTAssertGreaterThan(later, late, "It keeps creeping forward")
        XCTAssertLessThan(later, 1)
        // Saved sentences count as ready from the start.
        preparation.savedShare = 0.5
        XCTAssertEqual(preparation.fraction(at: start), 0.5, accuracy: 0.001)
        XCTAssertEqual(preparation.fraction(at: start.addingTimeInterval(5)), 0.75, accuracy: 0.001)
    }

    func testTimeLeftWording() {
        XCTAssertEqual(ListenPaneView.timeLeft(4), "almost done")
        XCTAssertEqual(ListenPaneView.timeLeft(42), "about 40 sec left")
        XCTAssertEqual(ListenPaneView.timeLeft(200), "about 3 min left")
    }

    @MainActor
    func testCancelGoesBackToTheTextAndKeepsWhatWasMade() async {
        let synthesizer = FakeSynthesizer(secondsToMake: 0.3)
        let model = makeTestListenModel(directory: directory, synthesizer: synthesizer, sentencesAtOnce: 2)
        model.text = sentences(6)
        model.play()
        await waitUntil { (model.preparation?.done ?? 0) == 2 }
        model.cancelPreparing()
        XCTAssertEqual(model.stage, .editing)
        XCTAssertNil(model.document)
        XCTAssertNil(model.preparation)
        try? await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(synthesizer.spoken.count, 2, "The batch being made stops")

        // Playing again makes only what's left.
        model.play()
        await waitUntil({ model.isReading }, timeout: 10)
        XCTAssertEqual(synthesizer.spoken.count, 6)
        XCTAssertEqual(Set(synthesizer.spoken).count, 6)
        model.editText()
    }

    @MainActor
    func testADocumentAlreadyMadeIsReadAtOnce() async {
        let synthesizer = FakeSynthesizer()
        let model = makeTestListenModel(directory: directory, synthesizer: synthesizer, player: makeSlowDevicePlayer(delay: 1))
        model.text = sentences(3)
        model.play()
        await waitUntil { model.isReading }
        model.editText()

        model.play()
        await waitUntil { model.isReading }
        XCTAssertEqual(synthesizer.spoken.count, 3, "Nothing is made twice")
        // Nothing had to be made, so reading starts by itself, waiting for the audio device.
        await waitUntil { model.playback == .waiting }
        XCTAssertEqual(model.playback, .waiting)
        await waitUntil({ model.errorMessage != nil }, timeout: 3)
        XCTAssertEqual(model.errorMessage, "Couldn't play the audio: The device didn't start.")
        XCTAssertEqual(model.playback, .paused)
        model.editText()
    }

    @MainActor
    func testPausingWhileTheAudioDeviceStartsStaysPaused() async {
        let model = makeTestListenModel(directory: directory, player: makeSlowDevicePlayer(delay: 0.5))
        model.text = "One sentence. And another."
        model.play()
        await waitUntil { model.isReading }
        model.play()
        await waitUntil { model.playback == .waiting }
        model.pause()
        XCTAssertEqual(model.playback, .paused)

        // The device finishing its start doesn't play the sentence (or report on it) after the pause.
        try? await Task.sleep(for: .milliseconds(800))
        XCTAssertEqual(model.playback, .paused)
        XCTAssertNil(model.errorMessage)
        model.editText()
    }

    @MainActor
    func testJumpingToAWordMovesThere() async {
        let model = makeTestListenModel(directory: directory)
        model.text = (1...10).map { "Line \($0) goes here." }.joined(separator: " ")
        model.play()
        await waitUntil { model.isReading }

        let target = (model.text as NSString).range(of: "Line 9")
        model.jump(toLocation: target.location + 5)
        XCTAssertEqual(model.position, ReadingPosition(sentence: 8, word: 1))
        XCTAssertEqual(model.currentWordRange.map { (model.text as NSString).substring(with: $0) }, "9")
        model.editText()
    }

    @MainActor
    func testReadingPicksUpWhereItStopped() async {
        let model = makeTestListenModel(directory: directory)
        model.text = "The first. The second. The third. The fourth."
        model.play()
        await waitUntil { model.isReading }
        model.jump(to: ReadingPosition(sentence: 2, word: 0))
        model.editText()
        XCTAssertFalse(model.isReading)

        model.play()
        await waitUntil { model.isReading }
        XCTAssertEqual(model.position?.sentence, 2)
        model.editText()
    }

    @MainActor
    func testTextIsKeptBetweenLaunches() async {
        let model = makeTestListenModel(directory: directory)
        model.text = "Remember me."
        let file = directory.appendingPathComponent("listen.txt")
        await waitUntil { (try? String(contentsOf: file, encoding: .utf8)) == "Remember me." }
        XCTAssertEqual(try? String(contentsOf: file, encoding: .utf8), "Remember me.")
    }

    @MainActor
    func testChangingTheVoiceWhileReadingMakesTheSpeechAgainAndKeepsThePlace() async {
        let synthesizer = FakeSynthesizer()
        let model = makeTestListenModel(directory: directory, synthesizer: synthesizer)
        model.text = sentences(4)
        model.play()
        await waitUntil { model.isReading }
        model.jump(to: ReadingPosition(sentence: 2, word: 0))

        model.voiceID = "aiden"
        XCTAssertEqual(model.stage, .preparing)
        await waitUntil { model.isReading }
        XCTAssertEqual(synthesizer.spoken.count, 8, "Every sentence is made again in the new voice")
        XCTAssertEqual(model.position, ReadingPosition(sentence: 2, word: 0))
        model.editText()
    }

    @MainActor
    func testNumbersAreWrittenOutForTheVoice() async {
        let synthesizer = FakeSynthesizer()
        let model = makeTestListenModel(directory: directory, synthesizer: synthesizer)
        model.language = .english
        model.text = "In 1990 a ticket cost $5."
        model.play()
        await waitUntil { model.isReading }
        XCTAssertEqual(synthesizer.spoken, ["In nineteen ninety a ticket cost five dollars."])
        model.editText()
    }

    @MainActor
    func testAVoiceThatFailsSaysSoAndGoesBackToTheText() async {
        let synthesizer = FakeSynthesizer()
        synthesizer.failure = SlowDeviceError()
        let model = makeTestListenModel(directory: directory, synthesizer: synthesizer)
        model.text = sentences(2)
        model.play()
        await waitUntil { model.errorMessage != nil }
        XCTAssertEqual(model.errorMessage, "Couldn't make the speech: The device didn't start.")
        XCTAssertEqual(model.stage, .editing)
    }

    /// Tests' settings stay in memory, each test's its own, instead of piling up as files in ~/Library/Preferences.
    @MainActor
    func testTestSettingsStayInMemory() {
        let defaults = InMemoryDefaults()
        let model = makeTestListenModel(directory: directory, sentencesAtOnce: 4, defaults: defaults)
        model.speed = 1.5
        model.voiceID = "aiden"
        model.language = .french
        let reopened = makeTestListenModel(directory: directory, defaults: defaults)
        XCTAssertEqual(reopened.speed, 1.5)
        XCTAssertEqual(reopened.voiceID, "aiden")
        XCTAssertEqual(reopened.language, .french)
        XCTAssertEqual(defaults.integer(forKey: "listen.sentencesAtOnce"), 2)
        XCTAssertNil(InMemoryDefaults().object(forKey: "listen.speed"), "Another test's settings were seen")
        XCTAssertNil(UserDefaults.standard.object(forKey: "listen.speed"), "A test's setting reached the real settings")
    }

    func testSentencesAtOnceDependsOnTheMacsGPUAndMemory() {
        let gigabyte: UInt64 = 1_073_741_824
        // A base M4 with 16 GB: 24, where making more at once stopped getting faster.
        XCTAssertEqual(ListenVoiceModel.defaultSentencesAtOnce(physicalMemory: 16 * gigabyte, gpuCores: 10), 24)
        XCTAssertEqual(ListenVoiceModel.defaultSentencesAtOnce(physicalMemory: 64 * gigabyte, gpuCores: 40), 24)
        // A GPU with fewer cores fills sooner.
        XCTAssertEqual(ListenVoiceModel.defaultSentencesAtOnce(physicalMemory: 16 * gigabyte, gpuCores: 8), 16)
        // Little memory beside the model wins over a big GPU.
        XCTAssertEqual(ListenVoiceModel.defaultSentencesAtOnce(physicalMemory: 8 * gigabyte, gpuCores: 10), 4)
        XCTAssertEqual(ListenVoiceModel.defaultSentencesAtOnce(physicalMemory: 4 * gigabyte, gpuCores: 10), 2)
        // When the GPU's size can't be read, a safe middle.
        XCTAssertEqual(ListenVoiceModel.defaultSentencesAtOnce(physicalMemory: 16 * gigabyte, gpuCores: nil), 8)
        XCTAssertTrue(ListenVoiceModel.sentencesAtOnceChoices.contains(ListenVoiceModel.defaultSentencesAtOnce()))
        XCTAssertNotNil(ListenVoiceModel.voice(ListenVoiceModel.defaultVoiceID))
    }

    @MainActor
    func testAutomaticLanguageFollowsTheText() {
        XCTAssertEqual(ListenLanguage.automatic.resolved(for: "Bonjour tout le monde, comment allez-vous aujourd'hui ?"), .french)
        XCTAssertEqual(ListenLanguage.automatic.resolved(for: "The quick brown fox jumps over the lazy dog."), .english)
        XCTAssertEqual(ListenLanguage.german.resolved(for: "The quick brown fox."), .german)
    }
}

// MARK: - Pauses

final class SpeechPausesTests: XCTestCase {
    /// Half a second of sound, `gap` seconds of silence, then half a second of sound, at 1 kHz.
    private func audio(gap: Double) -> [Float] {
        let tone = (0..<500).map { Float(sin(Double($0) * 0.5)) * 0.5 }
        return tone + [Float](repeating: 0, count: Int(gap * 1_000)) + tone
    }

    func testFindsAPauseButNotAShortGap() {
        let pauses = SpeechPauses.find(in: audio(gap: 0.4), sampleRate: 1_000)
        XCTAssertEqual(pauses.count, 1)
        XCTAssertEqual(pauses[0].lowerBound, 0.5, accuracy: 0.02)
        XCTAssertEqual(pauses[0].upperBound, 0.9, accuracy: 0.02)
        XCTAssertTrue(SpeechPauses.find(in: audio(gap: 0.08), sampleRate: 1_000).isEmpty)
    }

    func testAWordStartedInAPauseMovesToWhereSpeechResumes() {
        let times = [WordTime(start: 0, end: 0.5), WordTime(start: 0.55, end: 1.0), WordTime(start: 1.1, end: 1.4)]
        let moved = SpeechPauses.movingStarts(of: times, outOf: [0.5...0.9], words: ["one", "two", "three"], duration: 1.4)
        XCTAssertEqual(moved[0], times[0])
        XCTAssertEqual(moved[1].start, 0.9)
        XCTAssertEqual(moved[2], times[2])
    }

    func testSeveralWordsInOnePauseAreSpreadAfterIt() {
        let times = [WordTime(start: 0.6, end: 0.6), WordTime(start: 0.7, end: 0.7), WordTime(start: 1.5, end: 1.8)]
        let moved = SpeechPauses.movingStarts(of: times, outOf: [0.5...0.9], words: ["ab", "ab", "end"], duration: 2)
        XCTAssertEqual(moved[0].start, 0.9, accuracy: 0.001)
        XCTAssertEqual(moved[1].start, 1.2, accuracy: 0.001)
        XCTAssertEqual(moved[2], times[2])
    }

    func testTheHeardPositionTrailsWhatThePlayerHandedOnByTheOutputLatency() {
        // At double speed 0.1 s of latency holds 0.2 s of the sentence.
        XCTAssertEqual(ListenAudioPlayer.heardTime(rendered: 1, from: 2, length: 10, latency: 0.1, rate: 2), 2.8, accuracy: 1e-9)
        // Just after playing from a word, it stays at that word rather than going back before it.
        XCTAssertEqual(ListenAudioPlayer.heardTime(rendered: 0.05, from: 2, length: 10, latency: 0.1, rate: 1), 2)
        XCTAssertEqual(ListenAudioPlayer.heardTime(rendered: 20, from: 2, length: 10, latency: 0.1, rate: 1), 10)
    }
}

// MARK: - Speaking sentences

final class SentenceSpeakerTests: XCTestCase {
    func testSentencesAreMadeTogetherAndEachIsTimed() async throws {
        let synthesizer = FakeSynthesizer()
        let speaker = SentenceSpeaker(synthesizer: synthesizer, aligner: FakeAligner())
        let sentences = ReadingDocument(text: "Cells need energy. They get it from food.").sentences
        let spoken = try await speaker.speak(sentences, voice: "ryan", language: .english)
        XCTAssertEqual(synthesizer.batchSizes, [2])
        XCTAssertEqual(spoken.map(\.wordTimes.count), [3, 5])
        for (time, expected) in zip(spoken[1].wordTimes.map(\.start), [0, 0.1, 0.2, 0.3, 0.4]) {
            XCTAssertEqual(time, expected, accuracy: 1e-9)
        }
    }

    /// A crackling take, or one that babbles on, is made again (up to twice), and the best take is kept.
    func testSpeechThatComesOutWrongIsMadeAgain() async throws {
        let synthesizer = ScriptedSynthesizer(takes: [
            // First the batch: "Cells need energy." crackles; "They get it from food." is fine.
            [.crackle, .clean],
            // Made again: it babbles on this time, which is worse than one crackle, so the first take stays…
            [.babble],
            // …until a clean take.
            [.clean],
        ])
        let speaker = SentenceSpeaker(synthesizer: synthesizer, aligner: FakeAligner())
        let sentences = ReadingDocument(text: "Cells need energy. They get it from food.").sentences
        let spoken = try await speaker.speak(sentences, voice: "ryan", language: .english)
        XCTAssertEqual(synthesizer.batches, [["Cells need energy.", "They get it from food."], ["Cells need energy."], ["Cells need energy."]])
        XCTAssertEqual(SpeechCheck.clicks(in: spoken[0].samples), 0)
        XCTAssertEqual(SpeechCheck.clicks(in: spoken[1].samples), 0)
    }

    func testASentenceThatNeverComesOutRightIsTriedTwiceMore() async throws {
        let synthesizer = ScriptedSynthesizer(takes: [[.crackle], [.crackle], [.crackle], [.clean]])
        let speaker = SentenceSpeaker(synthesizer: synthesizer, aligner: FakeAligner())
        let sentences = ReadingDocument(text: "Cells need energy.").sentences
        _ = try await speaker.speak(sentences, voice: "ryan", language: .english)
        XCTAssertEqual(synthesizer.batches.count, 1 + SentenceSpeaker.retries)
    }

    func testCracklesAndBabblingAreFaults() {
        let tone = (0..<24_000).map { Float(sin(Double($0) * 2 * .pi * 220 / 24_000) * 0.5) }
        XCTAssertEqual(SpeechCheck.faults(in: SynthesizedSpeech(samples: tone, sampleRate: 24_000), words: 2), 0)
        // A few sharp jumps are a consonant; many are a crackle.
        var crackle = tone
        for at in stride(from: 1_000, to: 21_000, by: 1_000) { crackle[at] = -crackle[at - 1] - 0.4 }
        XCTAssertGreaterThan(SpeechCheck.clicks(in: crackle), SpeechCheck.allowedClicks)
        XCTAssertGreaterThan(SpeechCheck.faults(in: SynthesizedSpeech(samples: crackle, sampleRate: 24_000), words: 2), 0)
        // The hiss of an "s" jumps as far from sample to sample, but all through it, so none of it is a click.
        var hiss = tone
        var seed: UInt32 = 12_345
        for at in 6_000..<6_240 {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            hiss[at] = (Float(seed >> 8) / Float(1 << 24) * 2 - 1) * 0.35
        }
        XCTAssertEqual(SpeechCheck.clicks(in: hiss), 0)
        // Ten seconds for two words is babbling; nothing at all is a fault too.
        let long = [Float](repeating: 0.1, count: 240_000)
        XCTAssertGreaterThan(SpeechCheck.faults(in: SynthesizedSpeech(samples: long, sampleRate: 24_000), words: 2), 0)
        XCTAssertEqual(SpeechCheck.faults(in: SynthesizedSpeech(samples: long, sampleRate: 24_000), words: 12), 0)
        XCTAssertGreaterThan(SpeechCheck.faults(in: SynthesizedSpeech(samples: [], sampleRate: 24_000), words: 2), 0)
    }

    func testANumberIsHighlightedForAllTheWordsItsReadAs() {
        // "1990" is said as "nineteen ninety": the aligner times those two words, and the number on screen spans
        // both, so the word after it starts when it's heard.
        let sentence = ReadingDocument(text: "In 1990 we left.").sentences[0]
        let aligned = ["in", "nineteen", "ninety", "we", "left"].enumerated().map { index, word in
            AlignedWordTime(text: word, start: Double(index) * 0.4, end: Double(index) * 0.4 + 0.3)
        }
        let times = SentenceSpeaker.wordTimes(for: sentence, aligned: aligned, samples: [Float](repeating: 0.3, count: 2_000), sampleRate: 1_000, language: .english)
        for (time, expected) in zip(times.map(\.start), [0, 0.4, 1.2, 1.6]) {
            XCTAssertEqual(time, expected, accuracy: 1e-9)
        }
        XCTAssertEqual(times[1].end, 1.1, accuracy: 1e-9)
    }
}

// MARK: - Numbers

final class SpokenNumbersTests: XCTestCase {
    private func spoken(_ text: String, _ language: ListenLanguage = .english) -> String {
        SpokenNumbers.spoken(text, language: language)
    }

    func testPagesAndLineReferencesAreReadAsTheyAreMeant() {
        // Not the letter p, and not "one point one" with a stray ".1".
        XCTAssertEqual(spoken("p. 67 (1.1.1–4)"), "page sixty-seven (one one one to four)")
        XCTAssertEqual(spoken("pp. 67–79, and 1.2.345"), "pages sixty-seven to seventy-nine, and one two three hundred forty-five")
        // A decimal is still a decimal, and "p" before a word is left alone.
        XCTAssertEqual(spoken("It rose 1.5 points, p for pressure."), "It rose one point five points, p for pressure.")
        let sentence = ReadingDocument(text: "See p. 67 (1.1.1–4).").sentences[0]
        XCTAssertEqual(sentence.voiceText(in: .english), "See page sixty-seven (one one one to four).")
        XCTAssertEqual(sentence.spokenWords(in: .english), [["See"], ["page"], ["sixty-seven"], ["one", "one", "one", "to", "four"]])
    }

    func testYearsAreReadAsYears() {
        XCTAssertEqual(spoken("In 1990 and 1905, then 2005 and 2024."), "In nineteen ninety and nineteen oh five, then two thousand five and twenty twenty-four.")
        XCTAssertEqual(spoken("By 1900."), "By nineteen hundred.")
    }

    func testCountsDecimalsAndPercentages() {
        XCTAssertEqual(spoken("About 1,250 cells, 3.5 mm and 40% of them."), "About one thousand two hundred fifty cells, three point five mm and forty percent of them.")
        XCTAssertEqual(spoken("It has 7 parts."), "It has seven parts.")
    }

    func testOrdinalsDecadesMoneyAndRanges() {
        XCTAssertEqual(spoken("The 21st and 3rd, in the 1990s."), "The twenty-first and third, in the nineteen nineties.")
        XCTAssertEqual(spoken("It cost $5.50, or $12."), "It cost five dollars fifty cents, or twelve dollars.")
        XCTAssertEqual(spoken("Pages 10-20."), "Pages ten to twenty.")
    }

    func testTextWithoutNumbersAndUnspacedLanguagesAreLeftAlone() {
        XCTAssertEqual(spoken("No numbers here."), "No numbers here.")
        XCTAssertEqual(spoken("2024年", .chinese), "2024年")
        XCTAssertEqual(spoken("COVID19 and B12"), "COVID19 and B12")
    }

    func testOtherLanguagesSpellOutWholeNumbers() {
        XCTAssertEqual(spoken("Es gibt 21 Zellen.", .german), "Es gibt einundzwanzig Zellen.")
    }

    func testEachWordKnowsTheWordsItsSpokenAs() {
        let sentence = ReadingDocument(text: "From 1990 to 2000.").sentences[0]
        XCTAssertEqual(sentence.spokenWords(in: .english), [["From"], ["nineteen", "ninety"], ["to"], ["two", "thousand"]])
        XCTAssertEqual(sentence.voiceText(in: .english), "From nineteen ninety to two thousand.")
    }
}

/// Unloading a voice model lets go of it entirely, so its memory goes back to macOS.
final class ModelBoxTests: XCTestCase {
    final class Model {
        var unloaded = false
    }

    /// Counts the times MLX would be asked to hand its memory back (MLX itself isn't started).
    final class MemoryReturns: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var times: Int { lock.withLock { count } }
        func returned() { lock.withLock { count += 1 } }
    }

    /// The model is unloaded first (the Qwen voice's decoder otherwise keeps its weights alive after the model is
    /// dropped), then dropped, then MLX's spare memory goes back to macOS.
    func testReleasingUnloadsTheModelThenDropsIt() async {
        let returns = MemoryReturns()
        let box = ModelBox<Model>(free: { $0.unloaded = true }, returnMemory: returns.returned)
        var model: Model? = Model()
        weak var dropped = model
        box.value = model
        let held = model!
        model = nil
        box.release()
        XCTAssertNil(box.value)
        await mlxQueueIdle()
        XCTAssertTrue(held.unloaded)
        XCTAssertEqual(returns.times, 1)
        _ = consume held
        XCTAssertNil(dropped)
    }

    /// Unloading a voice that was never loaded (deleting the voice models, say) has nothing to free and leaves MLX
    /// alone.
    func testReleasingAnEmptyBoxDoesNothing() async {
        let returns = MemoryReturns()
        let box = ModelBox<Model>(free: { _ in XCTFail("Nothing to unload") }, returnMemory: returns.returned)
        box.release()
        await mlxQueueIdle()
        XCTAssertEqual(returns.times, 0)
    }
}

// MARK: - Symbols

final class SpokenSymbolsTests: XCTestCase {
    private func voice(_ text: String, _ language: ListenLanguage = .english) -> String {
        ReadingDocument(text: text).sentences[0].voiceText(in: language)
    }

    /// The voice chuckled or breathed at a colon; it's a pause now, or the end of the sentence when nothing follows.
    func testAColonIsAPause() {
        XCTAssertEqual(voice("Step 1: start with a guess."), "Step one, start with a guess.")
        XCTAssertEqual(voice("Here's the neat part: the residuals already tell you."), "Here's the neat part, the residuals already tell you.")
        XCTAssertEqual(voice("New guess = old guess + the tree's correction:"), "New guess equals old guess plus the tree's correction.")
        // Not a time or a link.
        XCTAssertEqual(SpokenSymbols.spoken("Meet at 10:30 on https://example.com", language: .english), "Meet at 10:30 on https://example.com")
    }

    /// "89,000 – 64,000" was read as a range ("to"), and "=" and the signs were guessed at.
    func testAnEquationIsReadAsOne() {
        XCTAssertEqual(
            voice("CS student: 89,000 – 64,000 = +25,000 (we guessed too low)"),
            "CS student, eighty-nine thousand minus sixty-four thousand equals plus twenty-five thousand (we guessed too low)")
        XCTAssertEqual(voice("Psych student: 45,000 – 64,000 = −19,000"), "Psych student, forty-five thousand minus sixty-four thousand equals minus nineteen thousand")
        XCTAssertEqual(voice("So 5-3=2."), "So five minus three equals two.")
        XCTAssertEqual(voice("Then 2 × 3 = 6."), "Then two times three equals six.")
    }

    func testArrowsAndDashesBetweenWordsArePauses() {
        XCTAssertEqual(voice("Residual –19,000 → guess too high → move it down"), "Residual minus nineteen thousand, guess too high, move it down")
        XCTAssertEqual(voice("For each student: actual – guess."), "For each student, actual, guess.")
        XCTAssertEqual(voice("The model—which is wrong—still learns."), "The model, which is wrong, still learns.")
        XCTAssertEqual(voice("Compute new residuals (actual – new guess), then repeat."), "Compute new residuals (actual, new guess), then repeat.")
    }

    /// Ranges, words with hyphens and the like stay as they were.
    func testRangesAndHyphensAreLeftAlone() {
        XCTAssertEqual(voice("From 1990–1995 it grew."), "From nineteen ninety to nineteen ninety-five it grew.")
        // Its number written out, but no "minus".
        XCTAssertEqual(voice("A well-known COVID-19 study."), "A well-known COVID-nineteen study.")
        XCTAssertEqual(voice("Pages 10-20."), "Pages ten to twenty.")
    }

    func testLanguagesWithoutSpacesAreLeftAlone() {
        XCTAssertEqual(SpokenSymbols.spoken("步骤一：开始 → 结束", language: .chinese), "步骤一：开始 → 结束")
        // Other spaced languages get the pauses but keep their own symbols.
        XCTAssertEqual(SpokenSymbols.spoken("Schritt 1: raten.", language: .german), "Schritt 1, raten.")
    }

    /// What's said for a symbol is highlighted on it: "=" while "equals" is said, a number with its sign.
    func testSaidSymbolsAreWordsOnScreen() {
        let sentence = ReadingDocument(text: "89,000 – 64,000 = +25,000 (we guessed too low)").sentences[0]
        XCTAssertEqual(sentence.words.map(\.text), ["89,000", "–", "64,000", "=", "+25,000", "we", "guessed", "too", "low"])
        XCTAssertEqual(sentence.spokenWords(in: .english), [
            ["eighty-nine", "thousand"], ["minus"], ["sixty-four", "thousand"], ["equals"], ["plus", "twenty-five", "thousand"],
            ["we"], ["guessed"], ["too"], ["low"],
        ])
        // Every word the voice is given belongs to a word on screen, so the highlight keeps up.
        XCTAssertEqual(sentence.spokenWords(in: .english).flatMap { $0 }.joined(separator: " "),
                       sentence.voiceText(in: .english).replacingOccurrences(of: "(", with: "").replacingOccurrences(of: ")", with: ""))
        // A dash in a sentence that isn't an equation is a pause, not a word.
        XCTAssertEqual(ReadingDocument(text: "For each student: actual – guess.").sentences[0].words.map(\.text),
                       ["For", "each", "student", "actual", "guess"])
    }
}

// MARK: - Listening back

final class ListeningBackTests: XCTestCase {
    func testTakesThatSayTheirSentenceAgree() {
        XCTAssertEqual(SpeechCheck.mismatch(heard: "Step 1, start with a guess.", expected: "Step one, start with a guess.", language: .english), 0)
        XCTAssertEqual(SpeechCheck.mismatch(heard: "It costs $51,000.", expected: "It costs fifty-one thousand dollars.", language: .english), 0)
        // A misheard name or two is the listener's mistake, not the voice's.
        XCTAssertEqual(SpeechCheck.mismatch(heard: "Pascale calls it gradient descent on a tree.", expected: "Pascal calls it gradient descent on a tree.", language: .english), 0)
    }

    /// Moaning, mumbling and made-up words don't say the sentence.
    func testTakesThatSaySomethingElseAreFaults() {
        let expected = "Each tree fixes a bit of what's still wrong."
        XCTAssertEqual(SpeechCheck.mismatch(heard: "", expected: expected, language: .english), 100)
        XCTAssertGreaterThan(SpeechCheck.mismatch(heard: "Mmm. Hmm.", expected: expected, language: .english), 90)
        XCTAssertGreaterThan(SpeechCheck.mismatch(heard: "The weather is nice today, isn't it?", expected: expected, language: .english), 50)
        XCTAssertGreaterThan(SpeechCheck.mismatch(heard: "Each tree.", expected: expected, language: .english), 0)
        // Saying it and then running on with more is wrong too.
        XCTAssertGreaterThan(SpeechCheck.mismatch(heard: expected + " And then the model laughed and kept on talking about trees.", expected: expected, language: .english), 0)
    }

    func testLanguagesWithoutSpacesAreComparedByCharacter() {
        XCTAssertEqual(SpeechCheck.mismatch(heard: "今天天气很好。", expected: "今天天气很好", language: .chinese), 0)
        XCTAssertGreaterThan(SpeechCheck.mismatch(heard: "嗯", expected: "今天天气很好", language: .chinese), 0)
    }

    /// The take the listener heard as moaning is made again; the one that said its sentence is kept.
    func testASentenceThatWasntSaidIsMadeAgain() async throws {
        let synthesizer = ScriptedSynthesizer(takes: [[.clean, .clean], [.clean]])
        let listener = ScriptedListener(hears: ["Mmm, ahh.", "They get it from food.", "Cells need energy."])
        let speaker = SentenceSpeaker(synthesizer: synthesizer, aligner: FakeAligner(), listener: listener)
        let sentences = ReadingDocument(text: "Cells need energy. They get it from food.").sentences
        _ = try await speaker.speak(sentences, voice: "ryan", language: .english)
        XCTAssertEqual(synthesizer.batches, [["Cells need energy.", "They get it from food."], ["Cells need energy."]])
        XCTAssertEqual(listener.takesHeard, 3)
    }

    /// A take that babbles to its cap isn't worth listening to; it's made again either way.
    func testABabblingTakeIsntListenedTo() async throws {
        let synthesizer = ScriptedSynthesizer(takes: [[.babble], [.clean]])
        let listener = ScriptedListener(hears: ["Cells need energy."])
        let speaker = SentenceSpeaker(synthesizer: synthesizer, aligner: FakeAligner(), listener: listener)
        _ = try await speaker.speak(ReadingDocument(text: "Cells need energy.").sentences, voice: "ryan", language: .english)
        XCTAssertEqual(synthesizer.batches.count, 2)
        XCTAssertEqual(listener.takesHeard, 1)
    }

    func testAListenerThatFailsDoesntLoseTheSentence() async throws {
        let synthesizer = ScriptedSynthesizer(takes: [[.clean]])
        let listener = ScriptedListener(hears: [])
        listener.failure = SpeechEngineError.notLoaded
        let speaker = SentenceSpeaker(synthesizer: synthesizer, aligner: FakeAligner(), listener: listener)
        let spoken = try await speaker.speak(ReadingDocument(text: "Cells need energy.").sentences, voice: "ryan", language: .english)
        XCTAssertEqual(spoken.count, 1)
        XCTAssertEqual(synthesizer.batches.count, 1)
    }

    /// Speech saved before it was listened to (some of it moaned) is made again, checked this time.
    func testCheckedSpeechIsSavedApart() {
        let unchecked = SentenceSpeaker(synthesizer: FakeSynthesizer(), aligner: FakeAligner())
        let checked = SentenceSpeaker(synthesizer: FakeSynthesizer(), aligner: FakeAligner(), listener: ScriptedListener(hears: []))
        XCTAssertNotEqual(unchecked.identifier, checked.identifier)
    }

    func testTheListenerIsDownloadedWithTheVoice() {
        XCTAssertTrue(ListenVoiceModel.modelIDs.contains(SpeechModelFiles.listenerModelID))
        XCTAssertTrue(SpeechModelBundle.listen.contains { $0.id == SpeechModelFiles.listenerModelID })
    }
}

// MARK: - Tone

final class SpeechToneTests: XCTestCase {
    private func tone(_ hertz: Double, amplitude: Float = 0.5, seconds: Double = 1) -> [Float] {
        (0..<Int(seconds * 24_000)).map { Float(sin(Double($0) * 2 * .pi * hertz / 24_000)) * amplitude }
    }

    func testPitchIsMeasured() throws {
        // Across the range of speaking voices, including ones that land between whole samples (no octave errors).
        for hertz in [85.0, 110, 133, 140, 165, 220, 262, 330, 440] {
            let pitch = try XCTUnwrap(SpeechTone.medianPitch(of: tone(hertz), sampleRate: 24_000))
            XCTAssertEqual(pitch, hertz, accuracy: hertz * 0.02, "\(hertz) Hz")
        }
        XCTAssertNil(SpeechTone.medianPitch(of: [Float](repeating: 0, count: 24_000), sampleRate: 24_000))
    }

    /// Within three semitones of the usual pitch is fine; further off is a fault that grows with the distance.
    func testATakeFarOffTheUsualPitchIsAFault() {
        XCTAssertEqual(SpeechTone.pitchFaults(pitch: 140 * pow(2, 2.5 / 12), usual: 140), 0)
        XCTAssertEqual(SpeechTone.pitchFaults(pitch: 140 * pow(2, -2.5 / 12), usual: 140), 0)
        let five = SpeechTone.pitchFaults(pitch: 140 * pow(2, 5.0 / 12), usual: 140)
        let seven = SpeechTone.pitchFaults(pitch: 140 * pow(2, 7.0 / 12), usual: 140)
        XCTAssertGreaterThan(five, 0)
        XCTAssertGreaterThan(seven, five)
        // Without a pitch, or too few takes to know the usual one, nothing is judged.
        XCTAssertEqual(SpeechTone.pitchFaults(pitch: nil, usual: 140), 0)
        XCTAssertNil(SpeechTone.usualPitch(of: [140, 150, nil, 160]))
        XCTAssertEqual(SpeechTone.usualPitch(of: [140, 150, 145, nil, 160, 300]), 150)
    }

    func testEveryTakeIsBroughtToOneLoudness() {
        // A loud take is turned down to the target…
        let loud = SpeechTone.leveled(tone(140, amplitude: 0.3), sampleRate: 24_000)
        XCTAssertEqual(ToneMeasure.loudness(of: loud, sampleRate: 24_000), SpeechTone.loudness, accuracy: 0.5)
        // …a quiet one is turned up, but never past a factor of four or a peak of 0.95…
        let quiet = SpeechTone.leveled(tone(140, amplitude: 0.01), sampleRate: 24_000)
        XCTAssertEqual(quiet.map { abs($0) }.max()!, 0.04, accuracy: 0.001)
        let peaky = SpeechTone.leveled(tone(140, amplitude: 0.05) + [0.9] + tone(140, amplitude: 0.05), sampleRate: 24_000)
        XCTAssertLessThanOrEqual(peaky.map { abs($0) }.max()!, 0.95 + 1e-6)
        // …and silence stays silent.
        XCTAssertEqual(SpeechTone.leveled([0, 0, 0], sampleRate: 24_000), [0, 0, 0])
    }

    /// One take of six comes out seven semitones up (an odd tone): it's made again, and the take in the usual voice kept.
    func testASentenceInAnOddToneIsMadeAgain() async throws {
        let synthesizer = ScriptedSynthesizer(takes: [[.clean, .clean, .high, .clean, .clean, .clean], [.clean]])
        let speaker = SentenceSpeaker(synthesizer: synthesizer, aligner: FakeAligner())
        let sentences = ReadingDocument(text: "Cells need energy. They get it from food. Plants make sugar. Animals eat plants. "
            + "Fungi break things down. Bacteria are everywhere.").sentences
        try XCTSkipUnless(sentences.count == 6, "Expected six sentences.")
        let spoken = try await speaker.speak(sentences, voice: "ryan", language: .english)
        XCTAssertEqual(synthesizer.batches.count, 2)
        XCTAssertEqual(synthesizer.batches.last, ["Plants make sugar."])
        let pitch = try XCTUnwrap(SpeechTone.medianPitch(of: spoken[2].samples, sampleRate: 24_000))
        XCTAssertEqual(pitch, 220, accuracy: 220 * 0.03)
    }
}

// MARK: - Pace

final class SpeechPaceTests: XCTestCase {
    func testSyllablesAreCounted() {
        XCTAssertEqual(SpeechTone.syllables(in: "Step one, start with a guess.", language: .english), 6)
        XCTAssertEqual(SpeechTone.syllables(in: "Each tree fixes a bit of what's still wrong.", language: .english), 10)
        // An estimate: "residuals" (four) counts as three. Each take is held to takes of the same batch, so a
        // sentence's count only has to be about right.
        XCTAssertEqual(SpeechTone.syllables(in: "The residuals tell you which way is downhill.", language: .english), 11)
        XCTAssertEqual(SpeechTone.syllables(in: "今天天气很好", language: .chinese), 6)
    }

    /// Up to a fifth slower or two fifths faster than usual is fine; further off is a fault that grows with the
    /// distance.
    func testATakeFarOffTheUsualPaceIsAFault() {
        XCTAssertEqual(SpeechTone.paceFaults(pace: 3.4 * 0.82, usual: 3.4), 0)
        XCTAssertEqual(SpeechTone.paceFaults(pace: 3.4 * 1.35, usual: 3.4), 0)
        let drawnOut = SpeechTone.paceFaults(pace: 3.4 * 0.7, usual: 3.4)
        let slowedRightDown = SpeechTone.paceFaults(pace: 3.4 * 0.5, usual: 3.4)
        XCTAssertGreaterThan(drawnOut, 0)
        XCTAssertGreaterThan(slowedRightDown, drawnOut)
        XCTAssertGreaterThan(SpeechTone.paceFaults(pace: 3.4 * 1.5, usual: 3.4), 0)
        XCTAssertEqual(SpeechTone.paceFaults(pace: nil, usual: 3.4), 0)
        XCTAssertNil(SpeechTone.usualPace(of: [3, 3.5, nil]))
    }

    func testPaceIsSyllablesOverTheSpanOfSpeech() throws {
        // A second of silence, two seconds of sound, a second of silence: ten syllables over the two seconds.
        let sound = (0..<48_000).map { Float(sin(Double($0) * 2 * .pi * 140 / 24_000) * 0.4) }
        let take = [Float](repeating: 0, count: 24_000) + sound + [Float](repeating: 0, count: 24_000)
        let pace = try XCTUnwrap(SpeechTone.pace(of: take, sampleRate: 24_000, syllables: 10))
        XCTAssertEqual(pace, 5, accuracy: 0.1)
    }

    /// One take of six is read at half the pace: it's made again, and the take at the usual pace kept.
    func testASentenceReadSlowedDownIsMadeAgain() async throws {
        let synthesizer = ScriptedSynthesizer(takes: [[.clean, .clean, .clean, .slow, .clean, .clean], [.clean]])
        let speaker = SentenceSpeaker(synthesizer: synthesizer, aligner: FakeAligner())
        let sentences = ReadingDocument(text: "Cells need energy. They get it from food. Plants make sugar. Animals eat plants. "
            + "Fungi break things down. Bacteria are everywhere.").sentences
        try XCTSkipUnless(sentences.count == 6, "Expected six sentences.")
        let spoken = try await speaker.speak(sentences, voice: "ryan", language: .english)
        XCTAssertEqual(synthesizer.batches.count, 2)
        XCTAssertEqual(synthesizer.batches.last, ["Animals eat plants."])
        let natural = Double(SpeechTone.syllables(in: "Animals eat plants.", language: .english)) / 3.4
        XCTAssertEqual(Double(spoken[3].samples.count) / 24_000, max(natural, 1), accuracy: 0.05)
    }

    /// Sped up, a take is shorter by the speed and keeps its pitch, loudness and smoothness (no clicks where the
    /// windows join).
    func testATakeIsSpedUpAtTheSamePitch() throws {
        for hertz in [110.0, 140, 220] {
            let take = (0..<48_000).map { Float(sin(Double($0) * 2 * .pi * hertz / 24_000) * 0.4) }
            let faster = SpeechTone.stretched(take, sampleRate: 24_000, speed: 1.25)
            XCTAssertEqual(faster.count, 38_400)
            let pitch = try XCTUnwrap(SpeechTone.medianPitch(of: faster, sampleRate: 24_000))
            XCTAssertEqual(pitch, hertz, accuracy: hertz * 0.02, "\(hertz) Hz")
            XCTAssertEqual(ToneMeasure.loudness(of: faster, sampleRate: 24_000), ToneMeasure.loudness(of: take, sampleRate: 24_000), accuracy: 1)
            XCTAssertEqual(SpeechCheck.clicks(in: faster), 0, "\(hertz) Hz")
        }
        XCTAssertEqual(SpeechTone.stretched([0.1, 0.2], sampleRate: 24_000, speed: 1), [0.1, 0.2])
    }

    /// A kept take more than `allowedDrag` slower than usual is sped up to the usual pace, by at most
    /// `fastestSpeedUp`; one a little slower, or faster, is left alone.
    func testOnlyADrawnOutTakeIsSpedUp() {
        let take = [Float](repeating: 0.2, count: 24_000)
        XCTAssertEqual(SpeechTone.paced(take, sampleRate: 24_000, pace: 3.3, usual: 3.4).count, 24_000)
        XCTAssertEqual(SpeechTone.paced(take, sampleRate: 24_000, pace: 4.5, usual: 3.4).count, 24_000)
        XCTAssertEqual(SpeechTone.paced(take, sampleRate: 24_000, pace: nil, usual: 3.4).count, 24_000)
        XCTAssertEqual(SpeechTone.paced(take, sampleRate: 24_000, pace: 2.72, usual: 3.4).count, 19_200)
        XCTAssertEqual(SpeechTone.paced(take, sampleRate: 24_000, pace: 1.7, usual: 3.4).count, 16_000)
    }

    /// One sentence comes out drawn out at half the pace every time it's made: the take is kept, but sped up as far
    /// as `fastestSpeedUp` goes, still at its pitch.
    func testASentenceSlowEveryTimeIsSpedUp() async throws {
        let synthesizer = ScriptedSynthesizer(takes: [[.clean, .clean, .clean, .slow, .clean, .clean], [.slow], [.slow]])
        let speaker = SentenceSpeaker(synthesizer: synthesizer, aligner: FakeAligner())
        let sentences = ReadingDocument(text: "Cells need energy. They get it from food. Plants make sugar. Animals eat plants. "
            + "Fungi break things down. Bacteria are everywhere.").sentences
        try XCTSkipUnless(sentences.count == 6, "Expected six sentences.")
        let spoken = try await speaker.speak(sentences, voice: "ryan", language: .english)
        XCTAssertEqual(synthesizer.batches.count, 3)
        let natural = Double(SpeechTone.syllables(in: "Animals eat plants.", language: .english)) / 3.4
        XCTAssertEqual(Double(spoken[3].samples.count) / 24_000, 2 * natural / SpeechTone.fastestSpeedUp, accuracy: 0.05)
        let pitch = try XCTUnwrap(SpeechTone.medianPitch(of: spoken[3].samples, sampleRate: 24_000))
        XCTAssertEqual(pitch, 220, accuracy: 220 * 0.02)
        // The others, at the usual pace, are left as long as they were.
        let plants = Double(SpeechTone.syllables(in: "Plants make sugar.", language: .english)) / 3.4
        XCTAssertEqual(Double(spoken[2].samples.count) / 24_000, max(plants, 1), accuracy: 0.02)
    }
}
