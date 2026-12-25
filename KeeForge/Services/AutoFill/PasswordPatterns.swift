import Foundation

/// The bits an attacker needs who tries common words, names and passwords, l33t spellings, keyboard
/// runs, sequences, repeats and dates before anything else: the zxcvbn method, with the figures of
/// zxcvbn-c, which KeePassXC uses, so both apps rate a password alike. Both are under the MIT
/// License, shown in Acknowledgments.
struct PasswordPatterns {
    /// Longer passwords are rated by their first characters: matching grows faster than the length.
    static let maximumLength = 128

    static func bits(of password: String) -> Double {
        let scalars = password.unicodeScalars.map(\.value)
        guard scalars.isEmpty == false else { return 0 }
        var patterns = PasswordPatterns(Array(scalars.prefix(maximumLength)))
        let bits = patterns.cheapestPath()
        return bits * Double(scalars.count) / Double(min(scalars.count, maximumLength))
    }

    private let characters: [UInt32]
    /// The fewest bits known for the characters from `start` up to `end`, at `start * (count + 1) + end`.
    private var costs: [Double]

    private init(_ characters: [UInt32]) {
        self.characters = characters
        costs = Array(repeating: .infinity, count: (characters.count + 1) * (characters.count + 1))
    }

    /// The cheapest way to put the password together from patterns and guessed characters.
    private mutating func cheapestPath() -> Double {
        let count = characters.count
        matchWords(in: characters) { start, length in start..<(start + length) }
        matchWords(in: characters.reversed()) { start, length in (count - start - length)..<(count - start) }
        for start in 0..<count {
            matchDate(at: start)
            for keyboard in Keyboard.all { matchKeyboardRun(at: start, on: keyboard) }
            matchSequence(at: start)
            matchRepeats(at: start)
        }

        let guessedCharacter = log2(Self.poolSize(characters[...]))
        var distances = Array(repeating: Double.infinity, count: count + 1)
        distances[0] = 0
        for end in 1...count {
            for start in 0..<end {
                let cost = min(costs[start * (count + 1) + end], guessedCharacter * Double(end - start))
                // Knowing where a pattern starts costs something too.
                let position = start == 0 ? 0 : (end == count ? 1 : 1.75)
                distances[end] = min(distances[end], distances[start] + cost + position)
            }
        }
        return distances[count]
    }

    /// Records a pattern, and the same characters repeated right after it.
    private mutating func add(_ range: Range<Int>, bits: Double, repeats: Bool = true) {
        let width = characters.count + 1
        var end = range.upperBound
        var times = 1
        while true {
            let index = range.lowerBound * width + end
            costs[index] = min(costs[index], bits + log2(Double(times)))
            guard repeats, end + range.count <= characters.count,
                  characters[end..<(end + range.count)] == characters[range] else { return }
            end += range.count
            times += 1
        }
    }

    // MARK: - Words

    private mutating func matchWords(in text: [UInt32], range: (Int, Int) -> Range<Int>) {
        for start in text.indices {
            CommonWords.shared.forEachMatch(in: text[start...]) { match in
                let word = text[start..<(start + match.length)]
                add(range(start, match.length), bits: log2(Double(match.rank))
                    + Self.capitalizationBits(word) + match.substitutionBits)
            }
        }
    }

    private static func capitalizationBits(_ word: ArraySlice<UInt32>) -> Double {
        let upper = word.count(where: isUpper)
        guard upper > 0 else { return 0 }
        // Password, passworD and PASSWORD are what everybody does.
        if upper == word.count { return 1 }
        if upper == 1, let first = word.first, let last = word.last, isUpper(first) || isUpper(last) { return 1 }
        return log2(choices(upper, among: upper + word.count(where: isLower)))
    }

    /// The ways to pick up to `picked` of `total`, or up to the rest when that is fewer.
    fileprivate static func choices(_ picked: Int, among total: Int) -> Double {
        (0...min(picked, total - picked)).reduce(0) { $0 + binomial(total, $1) }
    }

    fileprivate static func binomial(_ total: Int, _ picked: Int) -> Double {
        guard picked <= total else { return 0 }
        return (0..<picked).reduce(1) { $0 * Double(total - $1) / Double($1 + 1) }
    }

    // MARK: - Keyboard runs

    /// Keys next to each other, as on the keyboard's slanted rows or the number pad's straight ones.
    private struct Keyboard {
        /// The key without Shift and whether it was held.
        private(set) var keys: [UInt32: (key: UInt32, isShifted: Bool)] = [:]
        /// The direction from one key to a neighbor.
        private(set) var directions: [UInt64: Int] = [:]
        private(set) var averageNeighbors = 0.0
        private(set) var startingKeys = 0.0

        static let all = [
            Keyboard(["`1234567890-=", " qwertyuiop[]\\", " asdfghjkl;'", " zxcvbnm,./"],
                     shifted: ["~!@#$%^&*()_+", " QWERTYUIOP{}|", " ASDFGHJKL:\"", " ZXCVBNM<>?"]),
            Keyboard([" 1234567890", " qwertzuiop", " asdfghjkl", " yxcvbnm"],
                     shifted: ["", " QWERTZUIOP", " ASDFGHJKL", " YXCVBNM"]),
            Keyboard([" 1234567890", " azertyuiop", " qsdfghjklm", " wxcvbn"],
                     shifted: ["", " AZERTYUIOP", " QSDFGHJKLM", " WXCVBN"]),
            Keyboard(["`1234567890[]", " ',.pyfgcrl/=\\", " aoeuidhtns-", " ;qjkxbmwvz"],
                     shifted: ["~!@#$%^&*(){}", " \"<>PYFGCRL?+|", " AOEUIDHTNS_", " :QJKXBMWVZ"]),
            Keyboard([" /*-", "789+", "456", "123", " 0."], shifted: [], isSlanted: false),
        ]

        private init(_ rows: [String], shifted: [String], isSlanted: Bool = true) {
            let grid = rows.map { $0.unicodeScalars.map(\.value) }
            for (row, shiftedRow) in zip(grid, shifted) {
                for (key, shiftedKey) in zip(row, shiftedRow.unicodeScalars.map(\.value)) where key != 0x20 {
                    keys[shiftedKey] = (key, true)
                }
            }
            let offsets = isSlanted
                ? [(0, -1), (-1, 0), (-1, 1), (0, 1), (1, 0), (1, -1)]
                : [(0, -1), (-1, -1), (-1, 0), (-1, 1), (0, 1), (1, 1), (1, 0), (1, -1)]
            var keyCount = 0
            for (rowIndex, row) in grid.enumerated() {
                for (column, key) in row.enumerated() where key != 0x20 {
                    keys[key] = (key, false)
                    keyCount += 1
                    for (direction, offset) in offsets.enumerated() {
                        let (nextRow, nextColumn) = (rowIndex + offset.0, column + offset.1)
                        guard grid.indices.contains(nextRow), grid[nextRow].indices.contains(nextColumn),
                              grid[nextRow][nextColumn] != 0x20 else { continue }
                        directions[Self.pair(key, grid[nextRow][nextColumn])] = direction
                    }
                }
            }
            averageNeighbors = Double(directions.count) / Double(keyCount)
            startingKeys = Double(shifted.isEmpty ? keyCount : keyCount * 2)
        }

        func direction(from key: UInt32, to next: UInt32) -> Int? {
            directions[Self.pair(key, next)]
        }

        private static func pair(_ key: UInt32, _ next: UInt32) -> UInt64 {
            UInt64(key) << 32 | UInt64(next)
        }
    }

    /// Also bounds the work: the figures for a run grow with the square of its length.
    private static let maximumKeyboardRun = 24

    private mutating func matchKeyboardRun(at start: Int, on keyboard: Keyboard) {
        guard var previous = keyboard.keys[characters[start]] else { return }
        var turns = 0
        var direction: Int?
        var shifted = 0
        for end in (start + 1)..<max(start + 1, min(characters.count, start + Self.maximumKeyboardRun)) {
            guard let next = keyboard.keys[characters[end]],
                  let nextDirection = keyboard.direction(from: previous.key, to: next.key) else { return }
            if nextDirection != direction { turns += 1 }
            if next.isShifted { shifted += 1 }
            direction = nextDirection
            previous = next
            let length = end - start + 1
            guard length >= 3 else { continue }

            // Every run up to this length with up to as many turns.
            var runs = 0.0
            for runLength in 2...length {
                for runTurns in 1...min(turns, runLength - 1) {
                    runs += Self.binomial(runLength - 1, runTurns - 1) * pow(keyboard.averageNeighbors, Double(runTurns))
                }
            }
            var bits = log2(runs * keyboard.startingKeys)
            if shifted > 0 { bits += log2(Self.choices(shifted, among: length)) }
            add(start..<(end + 1), bits: bits)
        }
    }

    // MARK: - Sequences and repeats

    /// `abcd`, `9876`, `2468`: characters a fixed step of up to five apart, `0` also following `9`.
    private mutating func matchSequence(at start: Int) {
        guard start + 1 < characters.count else { return }
        let first = characters[start]
        let isDigit = Self.isDigit(first)
        guard isDigit || Self.isLower(first) || Self.isUpper(first) || first > 0x7F else { return }
        let poolSize = Self.poolSize(characters[start...start])
        func value(_ character: UInt32) -> Int { Int(character) }
        func isStep(_ step: Int, from character: UInt32, to next: UInt32) -> Bool {
            guard Self.poolSize([next]) == Self.poolSize([character]) else { return false }
            if value(next) - value(character) == step { return true }
            guard isDigit else { return false }
            return (step > 0 && next == Self.zero && value(character) + step == value(Self.zero) + 10)
                || (step < 0 && character == Self.zero && value(next) == value(Self.zero) + 10 + step)
        }
        var step = value(characters[start + 1]) - value(first)
        if first == Self.zero, step > 5 { step -= 10 }
        guard step != 0, abs(step) <= 5 else { return }

        var bits = isDigit || Self.isLower(first) ? log2(poolSize) : log2(poolSize * 2)
        // `a`, `z`, `0`, `1` and `9` are where people start.
        if [0x61, 0x41, 0x7A, 0x5A, 0x30, 0x31, 0x39].contains(first) { bits = 1 }
        if step < 0 { bits += 1 }
        var end = start + 1
        while end < characters.count, isStep(step, from: characters[end - 1], to: characters[end]) {
            end += 1
            let length = end - start
            if length >= 3 { add(start..<end, bits: bits + log2(Double(length))) }
        }
    }

    private mutating func matchRepeats(at start: Int) {
        let poolSize = Self.poolSize(characters[start...start])
        var end = start + 1
        while end < characters.count, characters[end] == characters[start] {
            end += 1
            add(start..<end, bits: log2(poolSize * Double(end - start)), repeats: false)
        }
        let remaining = characters.count - start
        guard remaining >= 4 else { return }
        for length in 2...(remaining / 2) where characters[start] == characters[start + length] {
            let block = characters[start..<(start + length)]
            guard block == characters[(start + length)..<(start + 2 * length)] else { continue }
            add(start..<(start + length), bits: log2(Self.poolSize(block)) * Double(length))
        }
    }

    // MARK: - Dates

    private static let years = 1901...2050
    private static let dateSeparators = Set("/\\-_. ".unicodeScalars.map(\.value))
    /// Day, month and year lengths in the order they are written.
    private static let dateFormats: [[(part: Character, length: Int)]] = {
        var formats: [[(part: Character, length: Int)]] = []
        for day in 1...2 {
            for month in 1...2 {
                formats.append([("d", day), ("m", month), ("y", 2)])
                formats.append([("d", day), ("m", month), ("y", 4)])
                formats.append([("y", 4), ("m", month), ("d", day)])
            }
        }
        return formats
    }()

    private mutating func matchDate(at start: Int) {
        guard Self.isDigit(characters[start]) else { return }
        let yearCount = Double(Self.years.count)
        if let year = number(at: start, length: 4), Self.years.contains(year) {
            add(start..<(start + 4), bits: log2(yearCount))
        }
        for format in Self.dateFormats {
            for isSeparated in [false, true] {
                var index = start
                var separator: UInt32?
                var parts: [Character: Int] = [:]
                for (position, field) in format.enumerated() {
                    if isSeparated, position > 0 {
                        guard index < characters.count, Self.dateSeparators.contains(characters[index]),
                              separator == nil || separator == characters[index] else { break }
                        separator = characters[index]
                        index += 1
                    }
                    guard let value = number(at: index, length: field.length) else { break }
                    parts[field.part] = value
                    index += field.length
                }
                guard let day = parts["d"], let month = parts["m"], let year = parts["y"] else { continue }
                let hasLongYear = format.contains { $0.part == "y" && $0.length == 4 }
                // Six digits at least without separators, or almost any number would be a date.
                guard isSeparated || index - start >= 6, hasLongYear == false || Self.years.contains(year),
                      (1...31).contains(max(day, month)), (1...12).contains(min(day, month)) else { continue }
                let bits = log2(31 * 12 * (hasLongYear ? yearCount : 100)) + (isSeparated ? 2 : 0)
                add(start..<index, bits: bits)
            }
        }
    }

    private func number(at start: Int, length: Int) -> Int? {
        guard start + length <= characters.count else { return nil }
        var value = 0
        for character in characters[start..<(start + length)] {
            guard Self.isDigit(character) else { return nil }
            value = value * 10 + Int(character - Self.zero)
        }
        return value
    }

    // MARK: - Characters

    private static let zero: UInt32 = 0x30

    fileprivate static func isLower(_ character: UInt32) -> Bool { (0x61...0x7A).contains(character) }
    fileprivate static func isUpper(_ character: UInt32) -> Bool { (0x41...0x5A).contains(character) }
    private static func isDigit(_ character: UInt32) -> Bool { (0x30...0x39).contains(character) }

    /// How many characters there are of the kinds in `characters`.
    private static func poolSize(_ characters: ArraySlice<UInt32>) -> Double {
        var (lower, upper, digits, symbols, others) = (0.0, 0.0, 0.0, 0.0, 0.0)
        for character in characters {
            if isLower(character) {
                lower = 26
            } else if isUpper(character) {
                upper = 26
            } else if isDigit(character) {
                digits = 10
            } else if character <= 0x7F {
                symbols = 33
            } else {
                others = 100
            }
        }
        return lower + upper + digits + symbols + others
    }
}

/// The bundled list of common passwords, words and names, each with its place among the most used.
/// The lines are sorted by byte, so the words that share a prefix are neighbors and need no tree.
private struct CommonWords: Sendable {
    struct Match {
        let length: Int
        let rank: Int
        let substitutionBits: Double
    }

    static let shared: CommonWords = {
        guard let url = Bundle.main.url(forResource: "common_words", withExtension: "txt"),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            preconditionFailure("Missing bundled word list")
        }
        return CommonWords(data)
    }()

    private let data: Data
    private let lineStarts: [UInt32]

    private init(_ data: Data) {
        self.data = data
        var starts: [UInt32] = []
        starts.reserveCapacity(130_000)
        data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var start = 0
            while start < bytes.count {
                starts.append(UInt32(start))
                guard let newline = memchr(base + start, 0x0A, bytes.count - start) else { break }
                start = UnsafeRawPointer(newline) - base + 1
            }
        }
        lineStarts = starts
    }

    /// What a character may stand for: `p@$$w0rd`.
    private static let substitutions: [UInt8: [UInt8]] = {
        let table = ["!": "i", "$": "s", "%": "x", "(": "c", "+": "t", "0": "o", "1": "il", "2": "z", "3": "e", "4": "a",
                     "5": "s", "6": "g", "7": "lt", "8": "b", "9": "g", "<": "c", "@": "a", "[": "c", "{": "c", "|": "il"]
        return Dictionary(uniqueKeysWithValues: table.map { (Array($0.key.utf8)[0], Array($0.value.utf8)) })
    }()

    /// Every listed word `text` begins with, letter case and substitutions aside.
    func forEachMatch(in text: ArraySlice<UInt32>, _ body: (Match) -> Void) {
        data.withUnsafeBytes { bytes in
            var search = Search(bytes: bytes, lineStarts: lineStarts, text: Array(text.prefix(64)))
            search.run(lines: 0..<lineStarts.count, depth: 0, body)
        }
    }

    private struct Search {
        let bytes: UnsafeRawBufferPointer
        let lineStarts: [UInt32]
        let text: [UInt32]
        /// The word so far, and the letter each substituted character stands for in it.
        var word: [UInt8] = []
        var replaced: [UInt8: UInt8] = [:]

        mutating func run(lines: Range<Int>, depth: Int, _ body: (Match) -> Void) {
            if depth > 0, byte(lines.lowerBound, depth) == 0x20 {
                body(Match(length: depth, rank: rank(lines.lowerBound, depth), substitutionBits: substitutionBits))
            }
            guard depth < text.count, text[depth] > 0x20, text[depth] < 0x7F else { return }
            let typed = UInt8(text[depth])
            let character = PasswordPatterns.isUpper(text[depth]) ? typed | 0x20 : typed
            descend(character, lines, depth, body)
            guard let letters = CommonWords.substitutions[character] else { return }
            // One character stands for the same letter throughout a word.
            let known = replaced[character]
            for letter in known.map({ [$0] }) ?? letters {
                replaced[character] = letter
                descend(letter, lines, depth, body)
            }
            replaced[character] = known
        }

        private mutating func descend(_ letter: UInt8, _ lines: Range<Int>, _ depth: Int, _ body: (Match) -> Void) {
            let first = firstLine(in: lines, depth, notBelow: letter)
            let last = firstLine(in: first..<lines.upperBound, depth, notBelow: letter + 1)
            guard first < last else { return }
            word.append(letter)
            run(lines: first..<last, depth: depth + 1, body)
            word.removeLast()
        }

        private func firstLine(in lines: Range<Int>, _ depth: Int, notBelow letter: UInt8) -> Int {
            var (low, high) = (lines.lowerBound, lines.upperBound)
            while low < high {
                let middle = (low + high) / 2
                if byte(middle, depth) < letter { low = middle + 1 } else { high = middle }
            }
            return low
        }

        private func byte(_ line: Int, _ depth: Int) -> UInt8 {
            bytes[Int(lineStarts[line]) + depth]
        }

        private func rank(_ line: Int, _ depth: Int) -> Int {
            var index = Int(lineStarts[line]) + depth + 1
            var rank = 0
            while index < bytes.count, bytes[index] != 0x0A {
                rank = rank * 10 + Int(bytes[index] - 0x30)
                index += 1
            }
            return max(rank, 1)
        }

        /// The ways to replace as many of each replaced letter, at least one bit.
        private var substitutionBits: Double {
            var swapped: [UInt8: Int] = [:]
            for (index, letter) in word.enumerated() where text[index] != UInt32(letter)
                && PasswordPatterns.isUpper(text[index]) == false {
                swapped[letter, default: 0] += 1
            }
            guard swapped.isEmpty == false else { return 0 }
            let ways = swapped.reduce(0) { ways, letter in
                ways + PasswordPatterns.choices(letter.value, among: word.count { $0 == letter.key })
            }
            return max(1, log2(ways))
        }
    }
}
