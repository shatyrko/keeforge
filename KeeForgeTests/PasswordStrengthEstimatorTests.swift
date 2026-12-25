import XCTest
@testable import KeeForge

final class PasswordStrengthEstimatorTests: XCTestCase {
    func testEstimateReturnsNilForEmptyPassword() {
        XCTAssertNil(PasswordStrengthEstimator.estimate(""))
    }

    func testEstimateClassifiesShortPasswordAsVeryWeak() throws {
        let estimate = try XCTUnwrap(PasswordStrengthEstimator.estimate("abc"))

        XCTAssertEqual(estimate.level, .veryWeak)
        XCTAssertEqual(estimate.roundedEntropyBits, 3)
    }

    /// What `keepassxc-cli estimate` 2.8.0 answers: words, names, l33t, keyboard
    /// runs, sequences, repeats, dates and their mixtures, then random passwords.
    func testEstimatesMatchKeePassXC() throws {
        let expected: [(String, Double)] = [
            ("Password123!", 9.335), ("password", 1), ("P@ssw0rd", 3), ("p@$$w0rd123", 6.17), ("passw0rd2024", 10.23),
            ("drowssap", 1), ("elizabeth", 2.32), ("JenniferLopez", 10.54), ("Tr0ub4dour&3", 30.87),
            ("CorrectHorseBatteryStaple42!", 68.80), ("correct horse battery staple", 70.88),
            ("qwerty123", 5.58), ("!QAZ2wsx", 18.42), ("zxcvbnm,./", 11.93), ("gfhjkm", 6.46), ("789456123", 8.58),
            ("abcdefgh", 4), ("987654321", 2.32), ("ABCD1234", 6.81), ("aaaaaaaa", 5), ("abcabcabc", 4.17), ("xoxoxoxo", 11.40),
            ("12/05/1987", 17.77), ("05121987", 15.77), ("1987-05-12", 17.77), ("john.smith1980", 18.84), ("Summer2024!", 19.09),
            ("x", 4.70), ("u8jzPd", 35.73), ("_2h=pCh+", 52.56), ("s*p+N_xn+y", 62.40), ("5KXSc7Tvo@hBKqFY", 103.58),
        ]
        for (password, bits) in expected {
            let estimate = try XCTUnwrap(PasswordStrengthEstimator.estimate(password))
            XCTAssertEqual(estimate.entropyBits, bits, accuracy: 0.01, password)
        }
    }

    func testEstimateHandlesOtherScriptsAndLongPasswordsQuickly() throws {
        XCTAssertGreaterThan(try XCTUnwrap(PasswordStrengthEstimator.estimate("пароль")).entropyBits, 30)
        let start = ContinuousClock.now
        for password in [String(repeating: "aA4@", count: 25_000), String(repeating: "qw", count: 50_000)] {
            XCTAssertNotNil(PasswordStrengthEstimator.estimate(password))
        }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
        let random = String((0..<1_000).map { _ in "abcdefghijklmnopqrstuvwxyz0123456789".randomElement()! })
        XCTAssertGreaterThan(try XCTUnwrap(PasswordStrengthEstimator.estimate(random)).entropyBits, 3_000,
                             "characters past the rated ones still count")
    }

    func testEstimateRatesEFFPassphrasesByWordCount() throws {
        for separator in ["-", " ", "::", "4"] {
            let estimate = try XCTUnwrap(PasswordStrengthEstimator.estimate("abacus\(separator)zoom"))
            XCTAssertEqual(estimate.entropyBits, 2 * log2(7_772), accuracy: 0.0001)
        }

        let generated = PasswordGenerator.generate(
            options: .init(mode: .passphrase, wordCount: 4, separator: "-")
        )
        let estimate = try XCTUnwrap(PasswordStrengthEstimator.estimate(generated))
        XCTAssertEqual(estimate.entropyBits, 4 * log2(7_772), accuracy: 0.0001)
        XCTAssertEqual(estimate.level, .weak)
    }

    func testTwoCommonWordsAreRatedAsCommonNotAsAPassphrase() throws {
        XCTAssertLessThan(try XCTUnwrap(PasswordStrengthEstimator.estimate("shadow-football")).entropyBits, 2 * log2(7_772))
        XCTAssertEqual(try XCTUnwrap(PasswordStrengthEstimator.estimate("abacus-abacus-abacus-abacus")).level, .veryWeak)
    }

    func testEstimateKeepsCharacterEntropyForMixedSeparatorsAndNonWords() throws {
        for password in ["abacus-zoom.abacus", "-abacus-zoom", "abacus-zoomx", "Abacus-Zoom"] {
            let estimate = try XCTUnwrap(PasswordStrengthEstimator.estimate(password))
            XCTAssertGreaterThan(estimate.entropyBits, 2 * log2(7_772), password)
        }
    }

    func testAGeneratedPasswordIsRatedByHowItWasMade() throws {
        let phrase = PasswordGenerator.generate(
            options: .init(mode: .passphrase, wordCount: 4, separator: "")
        )
        let cap = PasswordGenerator.minimumEntropyBits(
            options: .init(mode: .passphrase, wordCount: 4, separator: "")
        )
        let estimate = try XCTUnwrap(PasswordStrengthEstimator.estimate(phrase, generatedEntropyBits: cap))
        XCTAssertEqual(estimate.entropyBits, cap, accuracy: 0.0001)
        XCTAssertEqual(estimate.level, .weak)
    }
}
