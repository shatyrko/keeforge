import Foundation

/// A JSON object of an export file. Reading a value takes it out, so what is
/// left at the end is what the importer had no place for.
struct ImportJSON {
    private(set) var values: [String: Any]

    init(_ values: [String: Any] = [:]) {
        self.values = values
    }

    init(data: Data) throws {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PasswordImportError.damagedFile
        }
        values = object
    }

    /// A string or number, "" when absent. Any other kind of value stays.
    mutating func string(_ key: String) -> String {
        guard let value = values[key], let text = Self.text(value) else { return "" }
        values[key] = nil
        return text
    }

    mutating func integer(_ key: String) -> Int? {
        guard let number = values[key] as? NSNumber else { return nil }
        values[key] = nil
        return number.intValue
    }

    mutating func flag(_ key: String) -> Bool {
        guard let number = values[key] as? NSNumber else { return false }
        values[key] = nil
        return number.boolValue
    }

    mutating func object(_ key: String) -> ImportJSON {
        guard let object = values[key] as? [String: Any] else { return ImportJSON() }
        values[key] = nil
        return ImportJSON(object)
    }

    mutating func objects(_ key: String) -> [ImportJSON] {
        guard let array = values[key] as? [[String: Any]] else { return [] }
        values[key] = nil
        return array.map { ImportJSON($0) }
    }

    mutating func strings(_ key: String) -> [String] {
        guard let array = values[key] as? [String] else { return [] }
        values[key] = nil
        return array
    }

    /// Seconds since 1970, or ISO 8601 text. nil for zero, which stands for
    /// "not known"; text that is no date stays.
    mutating func date(_ key: String) -> Date? {
        guard let text = values[key].flatMap(Self.text) else { return nil }
        let date = ImportDate.date(from: text)
        if date != nil || text == "0" {
            values[key] = nil
        }
        return date
    }

    /// Takes bookkeeping values that say nothing about the item.
    mutating func discard(_ keys: String...) {
        keys.forEach { values[$0] = nil }
    }

    /// The values nobody took that hold anything, nested ones as JSON.
    var remaining: [(key: String, value: String)] {
        values.sorted { $0.key < $1.key }.compactMap { key, value in
            guard let text = Self.remainingText(value), text.isEmpty == false else { return nil }
            return (key, text)
        }
    }

    private static func text(_ value: Any) -> String? {
        if let string = value as? String { return string }
        guard let number = value as? NSNumber, isBoolean(number) == false else { return nil }
        return number.stringValue
    }

    private static func isBoolean(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    private static func remainingText(_ value: Any) -> String? {
        if let text = text(value) { return text }
        if let number = value as? NSNumber { return number.boolValue ? "true" : nil }
        guard holdsValue(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func holdsValue(_ value: Any) -> Bool {
        switch value {
        case let array as [Any]: array.contains(where: holdsValue)
        case let object as [String: Any]: object.values.contains(where: holdsValue)
        case let string as String: string.isEmpty == false
        default: value is NSNumber
        }
    }
}

enum ImportDate {
    /// Seconds or milliseconds since 1970, or a date in ISO 8601.
    static func date(from text: String) -> Date? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let seconds = Double(text) {
            guard seconds.isFinite, seconds > 0 else { return nil }
            // Milliseconds from 1973 on are above any second this side of the year 5000.
            return Date(timeIntervalSince1970: seconds > 100_000_000_000 ? seconds / 1000 : seconds)
        }
        for options: ISO8601DateFormatter.Options in [
            [.withInternetDateTime], [.withInternetDateTime, .withFractionalSeconds],
            [.withFullDate, .withFullTime, .withSpaceBetweenDateAndTime],
        ] {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = options
            if let date = formatter.date(from: text) { return date }
        }
        // Without a zone the time is the exporting computer's, most likely this one.
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return date }
        }
        return nil
    }

    /// A day as `yyyy-MM-dd` in UTC, which is how exports store birthdays and the like.
    static func day(secondsSince1970 seconds: Double) -> String {
        Date(timeIntervalSince1970: seconds).formatted(.iso8601.year().month().day())
    }
}
