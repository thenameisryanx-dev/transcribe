import Accelerate
import Foundation

/// Keeps the voice's tone even from sentence to sentence. Each sentence is made on its own, with no memory of the one
/// before, so now and then one comes out in a different voice than the rest: pleading, breathy, keyed up, or drawn out
/// and slowed right down. That shows as a pitch or a pace well off the voice's usual one. A take more than
/// `allowedPitchOffset` off, or slower or faster than `allowedSlower` and `allowedFaster` allow, is made again with the other faulty takes, keeping the nearest
/// (`SentenceSpeaker`); a kept take still slower than usual is sped up to the usual pace (`paced`), and every take is
/// brought to one loudness.
///
/// Measured with the 1.7B voice on lines from a lecture's notes, six takes each (`ListenToneTests`): most of the
/// spread in pitch (2.2 of 2.6 semitones) was the same line coming out differently, and keeping the nearest of up to
/// three takes brought it from 2.4 to 1.5 semitones. Pace was the same: takes of one line ran up to 41% slower than the
/// voice's usual 3.4 syllables a second, and keeping the nearest of three brought the spread from 20% to 8%. Lowering
/// the sampling temperature (0.9, 0.7, 0.5) helped neither.
enum SpeechTone {
    /// How far, in semitones, a take's pitch may be from the voice's usual pitch before it's made again.
    static let allowedPitchOffset = 3.0
    /// The fewest takes with a pitch it takes to say what the voice's usual pitch is.
    static let fewestForUsualPitch = 5
    /// The loudness every take is brought to, in dB (the 1.7B voice's own is about this).
    static let loudness = -19.0

    /// The voice's usual pitch in a batch of takes: the median of their pitches, or nil with too few to tell.
    static func usualPitch(of pitches: [Double?]) -> Double? {
        let known = pitches.compactMap { $0 }.sorted()
        guard known.count >= fewestForUsualPitch else { return nil }
        return known[known.count / 2]
    }

    /// How far off the voice's usual pitch a take is, as faults: none within `allowedPitchOffset`, then ten a
    /// semitone past it (a take five semitones off has 21), so the nearest of several takes is kept.
    static func pitchFaults(pitch: Double?, usual: Double?) -> Int {
        guard let pitch, let usual, pitch > 0, usual > 0 else { return 0 }
        let offset = abs(12 * log2(pitch / usual))
        guard offset > allowedPitchOffset else { return 0 }
        return Int(((offset - allowedPitchOffset) * 10).rounded()) + 1
    }

    /// The median pitch, in Hz, of the take's voiced 40 ms frames (60–500 Hz, room for a high voice keyed up), or nil
    /// when there are none. Worked out at a third of the sample rate (8 kHz from the voice's 24 kHz), which is plenty
    /// for a speaking voice's pitch, with Accelerate, since the app runs as a debug build from source.
    static func medianPitch(of samples: [Float], sampleRate: Int) -> Double? {
        let step = max(sampleRate / 8_000, 1)
        let rate = sampleRate / step
        let count = samples.count / step
        guard count > 0 else { return nil }
        // Each group of `step` samples averaged (a crude low-pass before keeping every third).
        var audio = [Float](repeating: 0, count: count)
        let filter = [Float](repeating: 1 / Float(step), count: step)
        vDSP_desamp(samples, vDSP_Stride(step), filter, &audio, vDSP_Length(count), vDSP_Length(step))
        let frame = rate * 40 / 1_000
        let shortest = rate / 500
        let longest = rate / 60
        guard audio.count > frame + longest + 1 else { return nil }
        var peak: Float = 0
        vDSP_maxmgv(audio, 1, &peak, vDSP_Length(audio.count))
        // Energy of any run of `frame` samples, from running sums of squares.
        var squares = [Float](repeating: 0, count: audio.count)
        vDSP_vsq(audio, 1, &squares, 1, vDSP_Length(audio.count))
        var sums = [Double](repeating: 0, count: audio.count + 1)
        for index in squares.indices { sums[index + 1] = sums[index] + Double(squares[index]) }
        func energy(at start: Int) -> Float { Float(sums[start + frame] - sums[start]) }

        var pitches: [Double] = []
        var scores = [Float](repeating: 0, count: longest + 2)
        var start = 0
        audio.withUnsafeBufferPointer { buffer in
            let base = buffer.baseAddress!
            while start + frame + longest + 1 < audio.count {
                let mine = energy(at: start)
                if (mine / Float(frame)).squareRoot() > peak * 0.1 {
                    var best: Float = 0
                    for lag in shortest...(longest + 1) {
                        var together: Float = 0
                        vDSP_dotpr(base + start, 1, base + start + lag, 1, &together, vDSP_Length(frame))
                        scores[lag] = together / max((mine * energy(at: start + lag)).squareRoot(), 1e-9)
                        if lag <= longest { best = max(best, scores[lag]) }
                    }
                    // The shortest lag nearly as good as the best: whole periods later line up as well, and one of
                    // them can edge ahead by landing closer to a whole sample, reading the pitch an octave or two low.
                    if best > 0.6, let lag = (shortest...longest).first(where: { scores[$0] >= best * 0.9 && scores[$0] >= scores[$0 + 1] }) {
                        // Between samples, from the scores either side.
                        let before = scores[max(lag - 1, shortest)]
                        let after = scores[lag + 1]
                        let curve = before - 2 * scores[lag] + after
                        let shift = curve < 0 ? Double(0.5 * (before - after) / curve) : 0
                        pitches.append(Double(rate) / (Double(lag) + max(min(shift, 0.5), -0.5)))
                    }
                }
                start += frame / 2
            }
        }
        guard !pitches.isEmpty else { return nil }
        return pitches.sorted()[pitches.count / 2]
    }

    // MARK: - Pace

    /// How much slower than the voice's usual pace a take may be, as a share, before it's made again: a take read
    /// drawn out, slowed right down, sounds as odd as one in the wrong pitch.
    static let allowedSlower = 0.2
    /// How much faster it may be. More leeway: a brisk take doesn't sound odd the way a dragged one does, and some
    /// lines read quicker than the syllable count says ("here's" counts as two).
    static let allowedFaster = 0.4

    /// The voice's usual pace in a batch of takes, in syllables a second: the median, or nil with too few to tell.
    static func usualPace(of paces: [Double?]) -> Double? {
        let known = paces.compactMap { $0 }.sorted()
        guard known.count >= fewestForUsualPitch else { return nil }
        return known[known.count / 2]
    }

    /// How far off the voice's usual pace a take is, as faults: none within `allowedSlower` and `allowedFaster`, then
    /// one for each percent past them, so the nearest of several takes is kept.
    static func paceFaults(pace: Double?, usual: Double?) -> Int {
        guard let pace, let usual, pace > 0, usual > 0 else { return 0 }
        let ratio = pace / usual
        let past = ratio < 1 ? (1 - allowedSlower) - ratio : ratio - (1 + allowedFaster)
        guard past > 0 else { return 0 }
        return Int((past * 100).rounded()) + 1
    }

    /// How fast a take is read: `syllables` over the time from the start of its speech to the end, pauses inside it
    /// included, since a drawn-out reading drags its pauses too. Nil without speech.
    static func pace(of samples: [Float], sampleRate: Int, syllables: Int) -> Double? {
        guard syllables > 0, let span = speechSpan(of: samples, sampleRate: sampleRate), span > 0.2 else { return nil }
        return Double(syllables) / span
    }

    /// About how many syllables `text` has: runs of vowels in each word (a final silent "e" left out), at least one a
    /// word; in languages written without spaces, a character each.
    static func syllables(in text: String, language: ListenLanguage) -> Int {
        guard SpokenSymbols.isSpaced(language) else {
            return text.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
        }
        let vowels = Set("aeiouyàáâãäåèéêëìíîïòóôõöùúûüýÿæœаеёиоуыэюя")
        var total = 0
        // An apostrophe stays inside its word ("what's" is one syllable, not "what" and "s").
        for word in text.lowercased().split(whereSeparator: { !$0.isLetter && $0 != "'" && $0 != "’" }) {
            var count = 0
            var inVowels = false
            for character in word {
                let vowel = vowels.contains(character)
                if vowel, !inVowels { count += 1 }
                inVowels = vowel
            }
            if language == .english, count > 1, word.hasSuffix("e"), !word.hasSuffix("le"), !word.hasSuffix("ee") { count -= 1 }
            total += max(count, 1)
        }
        return total
    }

    /// How much slower than the usual pace a kept take may be before it's sped up to it. Making a take again is a
    /// fresh roll of the dice, and some lines come out drawn out every time; sped up, they keep pace with the rest.
    static let allowedDrag = 0.08
    /// The most a take is sped up: much past this the voice starts to sound hurried and smeared.
    static let fastestSpeedUp = 1.5

    /// The take sped up to the usual pace, pitch unchanged, when it's more than `allowedDrag` slower; otherwise as it
    /// is. Never slowed down: a brisk take sounds fine, a dragged one doesn't.
    static func paced(_ samples: [Float], sampleRate: Int, pace: Double?, usual: Double?) -> [Float] {
        guard let pace, let usual, pace > 0, pace < usual * (1 - allowedDrag) else { return samples }
        return stretched(samples, sampleRate: sampleRate, speed: min(usual / pace, fastestSpeedUp))
    }

    /// The samples played `speed` times as fast at the same pitch (WSOLA): 30 ms windows of the take are laid
    /// half-overlapping at the new pace, each one shifted by up to a low voice's pitch period to where it lines up
    /// with how the window before it carried on, so the voice's waveform runs on without a break.
    static func stretched(_ samples: [Float], sampleRate: Int, speed: Double) -> [Float] {
        guard speed > 1.001, !samples.isEmpty else { return samples }
        let size = max(sampleRate * 3 / 100 / 2 * 2, 64)
        let hop = size / 2
        let tolerance = max(sampleRate / 80, 1)
        let outputCount = Int((Double(samples.count) / speed).rounded())
        // Padded so every window, and the stretch searched around it, lies inside.
        let padded = [Float](repeating: 0, count: tolerance) + samples
            + [Float](repeating: 0, count: size + hop + 2 * tolerance)
        var window = [Float](repeating: 0, count: size)
        vDSP_hann_window(&window, vDSP_Length(size), Int32(vDSP_HANN_DENORM))
        var output = [Float](repeating: 0, count: outputCount + size)
        var weights = [Float](repeating: 0, count: outputCount + size)
        var piece = [Float](repeating: 0, count: size)
        var scores = [Float](repeating: 0, count: 2 * tolerance + 1)
        padded.withUnsafeBufferPointer { input in
            output.withUnsafeMutableBufferPointer { out in
                weights.withUnsafeMutableBufferPointer { weight in
                    let base = input.baseAddress!
                    var previous = tolerance
                    var at = 0
                    while at < outputCount {
                        var position = Int((Double(at) * speed).rounded()) + tolerance
                        if at > 0 {
                            // How well each nearby window lines up with the one before carried on by a hop.
                            vDSP_conv(base + position - tolerance, 1, base + previous + hop, 1, &scores, 1,
                                      vDSP_Length(scores.count), vDSP_Length(size))
                            var best: Float = 0
                            var index: vDSP_Length = 0
                            vDSP_maxvi(scores, 1, &best, &index, vDSP_Length(scores.count))
                            position += Int(index) - tolerance
                        }
                        vDSP_vmul(base + position, 1, window, 1, &piece, 1, vDSP_Length(size))
                        vDSP_vadd(out.baseAddress! + at, 1, piece, 1, out.baseAddress! + at, 1, vDSP_Length(size))
                        vDSP_vadd(weight.baseAddress! + at, 1, window, 1, weight.baseAddress! + at, 1, vDSP_Length(size))
                        previous = position
                        at += hop
                    }
                }
            }
        }
        // The windows overlap to one everywhere but the very start, which is evened out by how much of it there is.
        for index in 0..<outputCount where weights[index] > 1e-4 && weights[index] < 0.999 {
            output[index] /= weights[index]
        }
        return Array(output.prefix(outputCount))
    }

    /// Seconds from the first 20 ms frame of speech (louder than a tenth of the peak) to the end of the last.
    static func speechSpan(of samples: [Float], sampleRate: Int) -> Double? {
        let frame = max(sampleRate / 50, 1)
        var peak: Float = 0
        vDSP_maxmgv(samples, 1, &peak, vDSP_Length(samples.count))
        guard peak > 0 else { return nil }
        var first: Int?
        var last: Int?
        samples.withUnsafeBufferPointer { buffer in
            var start = 0
            while start + frame <= samples.count {
                var power: Float = 0
                vDSP_measqv(buffer.baseAddress! + start, 1, &power, vDSP_Length(frame))
                if power.squareRoot() > peak * 0.1 {
                    if first == nil { first = start }
                    last = start + frame
                }
                start += frame
            }
        }
        guard let first, let last else { return nil }
        return Double(last - first) / Double(sampleRate)
    }

    /// The take at `loudness`: the mean power of its speech (20 ms frames louder than a tenth of its peak) set to it,
    /// by at most a factor of four either way, and never past 0.95 at its peak. Silence is left as it is.
    static func leveled(_ samples: [Float], sampleRate: Int) -> [Float] {
        let frame = max(sampleRate / 50, 1)
        var peak: Float = 0
        vDSP_maxmgv(samples, 1, &peak, vDSP_Length(samples.count))
        guard peak > 0 else { return samples }
        var total: Double = 0
        var frames = 0
        var start = 0
        samples.withUnsafeBufferPointer { buffer in
            while start + frame <= samples.count {
                var power: Float = 0
                vDSP_measqv(buffer.baseAddress! + start, 1, &power, vDSP_Length(frame))
                if power.squareRoot() > peak * 0.1 {
                    total += Double(power)
                    frames += 1
                }
                start += frame
            }
        }
        guard frames > 0, total > 0 else { return samples }
        let current = 10 * log10(total / Double(frames))
        var gain = Float(pow(10, (loudness - current) / 20))
        gain = min(max(gain, 0.25), 4)
        gain = min(gain, 0.95 / peak)
        var result = [Float](repeating: 0, count: samples.count)
        vDSP_vsmul(samples, 1, &gain, &result, 1, vDSP_Length(samples.count))
        return result
    }
}
