import Foundation

/// Rewrites the punctuation and math symbols the voice stumbles on as what a person reading aloud would say or pause
/// for. The text on screen is unchanged; only what the voice and the aligner are given.
///
/// Qwen3-TTS reads plain words well but guesses at symbols. It chuckled or breathed at a colon, skipped or garbled
/// "=", "+25,000" and "→", and with `SpokenNumbers` reading every dash between numbers as a range, "89,000 – 64,000 =
/// +25,000" came out as "eighty-nine thousand to sixty-four thousand". So:
/// - a colon, an arrow and a dash set apart by spaces are a pause (a comma, or a full stop at the end);
/// - in English, "=" is "equals", "+" and "×" on their own are "plus" and "times", a sign on a number is "plus" or
///   "minus", and in an equation (a sentence with "=") a dash between numbers or on its own is "minus".
///
/// Languages written without spaces are left as they are, as `SpokenNumbers` leaves them.
enum SpokenSymbols {
    /// Whether `text` reads as an equation, where a dash is a minus sign rather than a range or a pause.
    static func isEquation(_ text: String) -> Bool {
        replacing(arrow, in: text, with: " ").contains("=")
    }

    /// `text` as the voice should be given it. `equation` says whether it's (part of) an equation; by default, whether
    /// `text` itself is one.
    static func spoken(_ text: String, language: ListenLanguage, equation: Bool? = nil) -> String {
        guard isSpaced(language) else { return text }
        let equation = equation ?? isEquation(text)
        var result = replacing(arrow, in: text, with: ", ")
        if language == .english {
            // A sign on a number: "+25,000", "(−19,000)". Not a hyphen inside a word or a range ("COVID-19", "10-20").
            result = replacing(#"(?<![\p{L}\p{N}.,])\+(?=\p{N})"#, in: result, with: "plus ")
            result = replacing(#"(?<![\p{L}\p{N}.,])[-–−](?=\p{N})"#, in: result, with: "minus ")
            if equation {
                result = replacing(#"(?<=\p{N})\s?[-–—−]\s?(?=\p{N})"#, in: result, with: " minus ")
                result = replacing(#"(?<!\S)[-–—−](?!\S)"#, in: result, with: "minus")
            }
            result = replacing(#"(?<!\S)\+(?!\S)"#, in: result, with: "plus")
            result = replacing(#"(?<!\S)[×✕](?!\S)"#, in: result, with: "times")
            result = replacing(#"\s*=\s*"#, in: result, with: " equals ")
        }
        // A dash set apart by spaces, and an em dash between words, is a pause.
        result = replacing(#"(?<!\S)[-–—−](?!\S)"#, in: result, with: ",")
        result = replacing(#"(?<=\p{L})—(?=\p{L})"#, in: result, with: ", ")
        // A colon before more of the sentence is a pause; one at the end ends it. Not "10:30" or "https://".
        result = replacing(#":\s*$"#, in: result, with: ".")
        result = replacing(#":(?=\s)"#, in: result, with: ",")
        return tidied(result)
    }

    /// Whether the language is written with spaces between words (the ones `SpokenNumbers` writes numbers out for).
    static func isSpaced(_ language: ListenLanguage) -> Bool {
        switch language {
        case .automatic, .chinese, .japanese, .korean: return false
        default: return true
        }
    }

    /// "→", "⇒", "->" and "=>", with the spaces around them.
    private static let arrow = #"\s*(?:→|⇒|⟶|➔|->|=>)\s*"#

    /// Pauses that ran together or into the end of the sentence, and the spaces left over.
    private static func tidied(_ text: String) -> String {
        var result = replacing(#"\s+,"#, in: text, with: ",")
        result = replacing(#",(?:\s*,)+"#, in: result, with: ",")
        result = replacing(#"^\s*,\s*"#, in: result, with: "")
        result = replacing(#",\s*([.!?…])"#, in: result, with: "$1")
        // A pause just inside a closing bracket or quote isn't wanted either.
        result = replacing(#",\s+([)\]"”’])"#, in: result, with: "$1")
        result = replacing(#",([)\]”’])"#, in: result, with: "$1")
        result = replacing(#",\s*$"#, in: result, with: "")
        result = replacing(#"\s+"#, in: result, with: " ")
        return result.trimmingCharacters(in: .whitespaces)
    }

    private static func replacing(_ pattern: String, in text: String, with template: String) -> String {
        text.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
    }
}
