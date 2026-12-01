import SwiftUI
import UniformTypeIdentifiers

/// Reads text aloud with an on-device voice, highlighting each word as it's spoken. Click any word to jump to it.
/// Until the voice is on this Mac, the bar at the bottom offers to download it (the text can be written meanwhile)
/// instead of Play. Play then makes the speech for the whole text, showing how far along it is (Cancel goes back to
/// the text), and the reader opens once it's all made.
struct ListenPaneView: View {
    @ObservedObject var model: ListenModel
    @State private var isDropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            if model.isPreparing {
                preparingView
            } else {
                ZStack(alignment: .topLeading) {
                    ReadingTextView(
                        text: $model.text,
                        readingText: model.isReading ? model.document?.text : nil,
                        sentenceRange: model.currentSentenceRange,
                        wordRange: model.currentWordRange,
                        onClickLocation: model.jump(toLocation:)
                    )
                    if model.text.isEmpty && !model.isReading {
                        placeholder
                    }
                }
            }
            if let message = model.errorMessage {
                errorBanner(message)
            }
            if !model.isPreparing {
                Divider()
                Group {
                    if model.modelsDownloaded {
                        transportBar
                    } else {
                        VoiceSetupBar(model: model)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
        }
        .onAppear(perform: model.refreshVoiceDownload)
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                    .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .padding(12)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [UTType.fileURL.identifier], isTargeted: $isDropTargeted, perform: handleDrop(providers:))
        .navigationTitle("Listen")
        .navigationSubtitle(model.documentName ?? "")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    model.chooseFile()
                } label: {
                    Label("Open…", systemImage: "doc.badge.plus")
                }
                .help("Open a PDF, Word document or text file to listen to")
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Picker("Voice", selection: $model.voiceID) {
                        // Grouped by the language each voice sounds most natural in.
                        ForEach(voiceLanguages, id: \.self) { language in
                            Section(language.displayName) {
                                ForEach(ListenVoiceModel.voices.filter { $0.nativeLanguage == language }) { voice in
                                    Text("\(voice.name) — \(voice.summary)").tag(voice.id)
                                }
                            }
                        }
                    }
                    .pickerStyle(.inline)
                    Picker("Language", selection: $model.language) {
                        ForEach(ListenVoiceModel.languages) { language in
                            Text(language.displayName).tag(language)
                        }
                    }
                } label: {
                    Label(model.voice.name, systemImage: "person.wave.2")
                }
                .help("Voice and language. Every voice reads every language; each sounds most natural in its own. Changing either while reading makes the speech again in the new one.")
            }
        }
    }

    /// The languages the voices are native to, in menu order.
    private var voiceLanguages: [ListenLanguage] {
        let native = Set(ListenVoiceModel.voices.map(\.nativeLanguage))
        return ListenLanguage.allCases.filter(native.contains)
    }

    private var placeholder: some View {
        VStack(alignment: .leading, spacing: 8) {
            // The words let clicks through to the text underneath, so a click anywhere starts typing.
            Group {
                Text("Type or paste text here, or open a file.")
                    .font(.system(size: 18))
                Text(Self.placeholderDetail(voiceDownloaded: model.modelsDownloaded))
                    .font(.callout)
            }
            .allowsHitTesting(false)
            Button("Open File…", action: model.chooseFile)
                .padding(.top, 4)
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: 520, alignment: .leading)
        .padding(.horizontal, 33)
        .padding(.vertical, 24)
    }

    /// What can be opened, and what happens next once the voice is (or isn't yet) downloaded. Built from separate
    /// strings: one long `+` expression around the choice took Xcode 26's compiler too long to type-check.
    static func placeholderDetail(voiceDownloaded: Bool) -> String {
        let files: String = "PDFs, Word documents, web pages saved as HTML, and text or Markdown files all work. "
            + "You can also drop a file here. "
        let next: String
        if voiceDownloaded {
            next = "Press Play to make the speech on this Mac; then it's read aloud with each word highlighted as it's "
                + "spoken. Click any word to jump to it."
        } else {
            next = "Once the voice below is downloaded, it's read aloud with each word highlighted as it's spoken."
        }
        return files + next
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
            Text(message)
                .lineLimit(3)
                .textSelection(.enabled)
            Spacer()
            Button("Dismiss") { model.errorMessage = nil }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(.bar)
    }

    // MARK: - Preparing

    private var preparingView: some View {
        VStack(spacing: 14) {
            Image(systemName: "waveform")
                .font(.system(size: 34))
                .foregroundStyle(.secondary)
            Text(model.documentName.map { "Making the speech for “\($0)”" } ?? "Making the speech")
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
            // Ticks so the bar and time left move while a batch is being made, not only when one finishes.
            TimelineView(.periodic(from: .now, by: 0.25)) { context in
                VStack(spacing: 14) {
                    ProgressView(value: preparingFraction(at: context.date))
                        .frame(width: 360)
                    Text(preparingStatus(at: context.date))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .multilineTextAlignment(.center)
                }
            }
            Text("The reader opens when it's done. Speech already made is kept, so cancelling loses nothing.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
            Button("Cancel", action: model.cancelPreparing)
                .keyboardShortcut(.cancelAction)
                .padding(.top, 4)
                .help("Stop making the speech and go back to the text")
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func preparingFraction(at now: Date) -> Double {
        if case .loading(let progress, _) = model.voiceState { return progress }
        return model.preparation?.fraction(at: now) ?? 0
    }

    private func preparingStatus(at now: Date) -> String {
        if case .loading(_, let message) = model.voiceState {
            return message
        }
        guard let preparation = model.preparation else { return "" }
        guard let seconds = preparation.secondsLeft(at: now) else { return "Checking what's already made…" }
        var parts = ["\(preparation.done) of \(preparation.total) sentences"]
        let left = Self.timeLeft(seconds)
        // Until a batch is made this time, the time left is from how fast it was before (or a guess).
        parts.append(preparation.isMeasured ? left : "\(left) (estimate)")
        parts.append("\(model.sentencesAtOnce) at once")
        return parts.joined(separator: " · ")
    }

    static func timeLeft(_ seconds: Double) -> String {
        if seconds < 10 { return "almost done" }
        if seconds < 60 { return "about \(Int((seconds / 5).rounded()) * 5) sec left" }
        return "about \(Int((seconds / 60).rounded())) min left"
    }

    // MARK: - Transport

    private var transportBar: some View {
        HStack(spacing: 14) {
            Button(action: model.previousSentence) {
                Image(systemName: "backward.end.fill")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Previous Sentence")
            .disabled(!model.canGoBack)
            .help("Back to the start of the sentence, or the one before (←)")
            .readerShortcut(.leftArrow, enabled: model.isReading)

            Button(action: model.togglePlayPause) {
                Image(systemName: isPlayingOrWaiting ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 34))
            }
            .buttonStyle(.borderless)
            .disabled(!model.isReading && model.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .help(isPlayingOrWaiting ? "Pause (Space)" : (model.isReading ? "Read aloud (Space)" : "Make the speech, then read it aloud"))
            .readerShortcut(.space, enabled: model.isReading)

            Button(action: model.nextSentence) {
                Image(systemName: "forward.end.fill")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Next Sentence")
            .disabled(!model.canGoForward)
            .help("Next sentence (→)")
            .readerShortcut(.rightArrow, enabled: model.isReading)

            status
                .frame(maxWidth: .infinity, alignment: .leading)

            Menu {
                Picker("Speed", selection: $model.speed) {
                    ForEach(ListenModel.speeds, id: \.self) { speed in
                        Text(Self.speedLabel(speed)).tag(speed)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                Text(Self.speedLabel(model.speed))
                    .monospacedDigit()
            }
            .menuStyle(.button)
            .fixedSize()
            .help("Reading speed. The voice keeps its pitch at every speed.")

            if model.isReading {
                Button("Edit Text", action: model.editText)
                    .help("Stop reading and change the text. Your place is kept.")
            } else if !model.text.isEmpty {
                Button("Clear", action: model.clearText)
                    .help("Start again with empty text")
            }
        }
    }

    private var isPlayingOrWaiting: Bool {
        model.playback == .playing || model.playback == .waiting
    }

    @ViewBuilder
    private var status: some View {
        if case .failed(let message) = model.voiceState, !model.isReading {
            Text(message)
                .font(.callout)
                .foregroundStyle(.red)
                .lineLimit(2)
        } else if model.isReading {
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: model.progress)
                    .frame(maxWidth: 320)
                Text(readingSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        } else if model.voiceJustDownloaded {
            Label("The voice is ready. Press Play to listen.", systemImage: "checkmark.circle.fill")
                .font(.callout)
                .foregroundStyle(.secondary)
                .symbolRenderingMode(.multicolor)
        } else {
            // Holds the space, so the controls stay at the leading edge instead of drifting to the middle.
            Color.clear.frame(height: 1)
        }
    }

    private var readingSummary: String {
        guard let document = model.document, let position = model.position else { return "" }
        var parts = ["Sentence \(position.sentence + 1) of \(document.sentences.count)"]
        if let minutes = model.minutesLeft {
            parts.append(minutes < 1 ? "under a minute left" : "about \(Int(minutes.rounded())) min left")
        }
        return parts.joined(separator: " · ")
    }

    static func speedLabel(_ speed: Double) -> String {
        let text = speed.truncatingRemainder(dividingBy: 1) == 0 ? String(Int(speed)) : String(speed)
        return "\(text)×"
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard !model.isPreparing,
              let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) })
        else {
            return false
        }
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
            guard let url else { return }
            Task { @MainActor in model.open(url) }
        }
        return true
    }
}

private extension View {
    /// A keyboard shortcut that only applies while reading, so Space and the arrows still type and move the cursor
    /// while the text is being edited.
    @ViewBuilder
    func readerShortcut(_ key: KeyEquivalent, enabled: Bool) -> some View {
        if enabled {
            keyboardShortcut(key, modifiers: [])
        } else {
            self
        }
    }
}
