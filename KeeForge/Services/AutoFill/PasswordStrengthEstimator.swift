import Foundation

struct PasswordStrengthEstimate: Equatable, Sendable {
    enum Level: Equatable, Sendable, CaseIterable {
        case veryWeak
        case weak
        case good
        case veryGood

        var title: String {
            switch self {
            case .veryWeak:
                String(localized: "Very weak")
            case .weak:
                String(localized: "Weak")
            case .good:
                String(localized: "Good")
            case .veryGood:
                String(localized: "Very good")
            }
        }

        var filledSegments: Int {
            switch self {
            case .veryWeak:
                1
            case .weak:
                2
            case .good:
                3
            case .veryGood:
                4
            }
        }
    }

    let entropyBits: Double
    let level: Level

    var roundedEntropyBits: Int {
        Int(entropyBits.rounded())
    }

    var summary: String {
        String(localized: "\(level.title) (~\(roundedEntropyBits) bits)")
    }
}

enum PasswordStrengthEstimator {
    /// `generatedEntropyBits` is the rating when the caller generated the value
    /// and so knows what it is worth.
    static func estimate(
        _ password: String,
        generatedEntropyBits: Double? = nil
    ) -> PasswordStrengthEstimate? {
        guard password.isEmpty == false else { return nil }

        let entropy = generatedEntropyBits ?? entropyBits(of: password)

        return PasswordStrengthEstimate(
            entropyBits: entropy,
            level: level(forEntropyBits: entropy)
        )
    }

    private static let passphraseWords = Set(PasswordGenerator.passphraseWords)

    /// Three or more different EFF words look like the generator's work, which
    /// picks each at random, so how common a word is elsewhere does not matter.
    /// Two may as well be anyone's `monkey-dragon`.
    private static func entropyBits(of password: String) -> Double {
        guard let phrase = passphrase(password) else { return PasswordPatterns.bits(of: password) }
        return phrase.wordCount >= 3 ? phrase.bits : min(phrase.bits, PasswordPatterns.bits(of: password))
    }

    /// The different EFF words of a password that joins such words by one
    /// repeated separator, and the bits for picking them at random.
    private static func passphrase(_ password: String) -> (wordCount: Int, bits: Double)? {
        var words: [Substring] = []
        var separators: Set<Substring> = []
        var index = password.startIndex
        while index < password.endIndex {
            let isWord = PasswordGenerator.isPassphraseLetter(password[index])
            let end = password[index...].firstIndex {
                PasswordGenerator.isPassphraseLetter($0) != isWord
            } ?? password.endIndex
            if isWord {
                words.append(password[index..<end])
            } else {
                separators.insert(password[index..<end])
            }
            index = end
        }
        guard let first = password.first, let last = password.last,
              PasswordGenerator.isPassphraseLetter(first),
              PasswordGenerator.isPassphraseLetter(last),
              separators.count <= 1,
              words.allSatisfy({ passphraseWords.contains(String($0)) }) else {
            return nil
        }
        let wordCount = Set(words).count
        return (wordCount, Double(wordCount) * log2(Double(passphraseWords.count)))
    }

    private static func level(forEntropyBits bits: Double) -> PasswordStrengthEstimate.Level {
        if bits <= 40 {
            .veryWeak
        } else if bits < 75 {
            .weak
        } else if bits < 100 {
            .good
        } else {
            .veryGood
        }
    }
}
