import CryptoKit
import XCTest
import KDBXXML
@testable import KeeForge

/// Field by field merging of an entry both sides changed. Every merge goes
/// through `KDBXMerger` in both directions: two devices must end up alike.
final class EntryVersionMergeTests: XCTestCase {
    private let sessionKey = SymmetricKey(size: .bits256)
    private let rootID = UUID()
    private let groupID = UUID()
    private let entryID = UUID()

    // MARK: - Fields

    func testChangesToDifferentFieldsAreBothKept() throws {
        let base = try makeEntry()
        let mac = try edited(base, at: 10) { $0.password = try self.seal("new password") }
        let linux = try edited(base, at: 20) { $0.notes = "new notes" }
        let merged = try mergeBothWays(mac, linux)
        XCTAssertEqual(try text(merged.password), "new password")
        XCTAssertEqual(merged.notes, "new notes")
        XCTAssertEqual(merged.lastModificationTime, time(21), "Newer than both, so any program takes it")
        XCTAssertEqual(merged.history.map(\.lastModificationTime), [time(0), time(10), time(20)])
        XCTAssertEqual(try text(merged.history[1].password), "new password")
        XCTAssertEqual(merged.history[1].notes, "")
        XCTAssertEqual(merged.history[2].notes, "new notes")
    }

    func testAFieldBothChangedFollowsTheNewerSideAndTheRestIsMerged() throws {
        let base = try makeEntry()
        let mac = try edited(base, at: 10) { $0.title = "Mac"; $0.url = "https://mac.example" }
        let linux = try edited(base, at: 20) { $0.title = "Linux"; $0.notes = "linux" }
        let merged = try mergeBothWays(mac, linux)
        XCTAssertEqual(merged.title, "Linux")
        XCTAssertEqual(merged.url, "https://mac.example")
        XCTAssertEqual(merged.notes, "linux")
        XCTAssertTrue(merged.history.contains { $0.title == "Mac" })
    }

    func testAUserNameNeverGetsTheOtherSidesPassword() throws {
        let base = try makeEntry()
        let mac = try edited(base, at: 10) { $0.username = "other user" }
        let linux = try edited(base, at: 20) { $0.password = try self.seal("p2") }
        let merged = try mergeBothWays(mac, linux)
        XCTAssertEqual(merged.username, "user")
        XCTAssertEqual(try text(merged.password), "p2")
        XCTAssertEqual(merged.lastModificationTime, time(20), "Nothing combined, so it is the newer version itself")
        XCTAssertTrue(merged.history.contains { $0.username == "other user" })
    }

    func testCustomFieldsAreAddedChangedAndRemovedOneByOne() throws {
        let base = try makeEntry {
            $0.customFields = ["A": "1", "B": "1", "C": "1"]
            $0.customFieldOrder = ["A", "B", "C"]
        }
        let mac = try edited(base, at: 10) {
            $0.customFields = ["A": "2", "C": "1", "Pin": "1234"]
            $0.customFieldOrder = ["A", "C", "Pin"]
            $0.protectedStringKeys.insert("Pin")
        }
        let linux = try edited(base, at: 20) { $0.customFields["C"] = "3" }
        let merged = try mergeBothWays(mac, linux)
        XCTAssertEqual(merged.customFields, ["A": "2", "C": "3", "Pin": "1234"])
        XCTAssertEqual(merged.customFieldOrder, ["A", "C", "Pin"])
        XCTAssertTrue(merged.protectedStringKeys.contains("Pin"))
        XCTAssertFalse(merged.protectedStringKeys.contains("A"))
    }

    func testTagsExpiryIconAndPreservedElementsMerge() throws {
        func icon(_ id: UUID) -> String { "<CustomIconUUID>\(id.kdbxBase64String)</CustomIconUUID>" }
        let custom = UUID()
        let base = try makeEntry { $0.tags = ["old", "keep"]; $0.hasTagsElement = true }
        let mac = try edited(base, at: 10) {
            $0.tags = ["keep", "mac"]
            $0 = EntryExpiryXML.entry($0, expiring: .at(self.time(5000)))
            $0.customIconUUID = custom
            $0.unknownXML.append(xml: icon(custom), insertionIndex: 2)
            $0.unknownXML.append(xml: "<AutoType><Enabled>False</Enabled></AutoType>", insertionIndex: 9)
        }
        let linux = try edited(base, at: 20) {
            $0.tags = ["old", "keep", "linux"]
            $0.unknownXML.append(xml: "<OverrideURL>cmd://x</OverrideURL>", insertionIndex: 2)
        }
        let merged = try mergeBothWays(mac, linux)
        XCTAssertEqual(Set(merged.tags), ["keep", "mac", "linux"])
        XCTAssertEqual(merged.enabledExpiryTime, time(5000))
        XCTAssertEqual(merged.customIconUUID, custom)
        let xml = merged.unknownXML.nodes.map(\.xml)
        XCTAssertTrue(xml.contains("<AutoType><Enabled>False</Enabled></AutoType>"))
        XCTAssertTrue(xml.contains("<OverrideURL>cmd://x</OverrideURL>"))
        XCTAssertTrue(xml.contains(icon(custom)))
    }

    func testCodesAndPasskeysAreTakenWhole() throws {
        let base = try makeEntry()
        let mac = try edited(base, at: 10) {
            $0.customFields = ["KPEX_PASSKEY_USERNAME": "me", "KPEX_PASSKEY_RELYING_PARTY": "example.com"]
            $0.customFieldOrder = ["KPEX_PASSKEY_USERNAME", "KPEX_PASSKEY_RELYING_PARTY", PasskeyCredential.privateKeyPEMKey]
            $0.passkeyPrivateKey = try self.seal("PEM")
        }
        let uri = "otpauth://totp/x?secret=JBSWY3DPEHPK3PXP&period=30&digits=6"
        let linux = try edited(base, at: 20) { $0.otpURL = uri }
        let merged = try mergeBothWays(mac, linux)
        XCTAssertEqual(merged.otpURL, uri)
        XCTAssertNotNil(merged.totpConfig)
        XCTAssertEqual(try text(XCTUnwrap(merged.passkeyPrivateKey)), "PEM")
        XCTAssertEqual(merged.customFields["KPEX_PASSKEY_USERNAME"], "me")
    }

    func testAttachmentsMergeByName() throws {
        // Both pools hold other files at the same indexes.
        let base = try makeEntry { $0.attachments = [KPAttachment(name: "both.txt", ref: 0)] }
        let mac = try edited(base, at: 10) { $0.attachments.append(KPAttachment(name: "mac.txt", ref: 1)) }
        let linux = try edited(base, at: 20) { $0.attachments = [KPAttachment(name: "linux.txt", ref: 1)] }
        let macSide = side(mac, files: ["both", "mac"]), linuxSide = side(linux, files: ["both", "linux"])
        for (local, remote) in [(macSide, linuxSide), (linuxSide, macSide)] {
            let result = try KDBXMerger.merge(local: local, remote: remote, sessionKey: sessionKey)
            let entry = try XCTUnwrap(result.rootGroup.allEntries.first)
            XCTAssertEqual(files(entry, result.binaryPoolFields), ["mac.txt=mac", "linux.txt=linux"])
        }
    }

    // MARK: - Lineage

    func testASideMadeFromTheOtherIsTakenWhole() throws {
        let base = try makeEntry()
        let first = try edited(base, at: 10) { $0.notes = "first" }
        let second = try edited(first, at: 20) { $0.notes = "" }
        let merged = try mergeBothWays(first, second)
        XCTAssertEqual(merged.notes, "")
        XCTAssertEqual(merged.lastModificationTime, time(20))
        XCTAssertEqual(merged.history.count, 2)
    }

    func testAnEditMadeWithASlowClockIsNotUndone() throws {
        let base = try makeEntry()
        let first = try edited(base, at: 100) { $0.notes = "first" }
        let second = try edited(first, at: 50) { $0.notes = "second" }
        let merged = try mergeBothWays(first, second)
        XCTAssertEqual(merged.notes, "second")
        XCTAssertEqual(merged.lastModificationTime, time(101))
    }

    func testWithoutACommonVersionTheNewerSideWinsWhole() throws {
        let mac = try makeEntry { $0.notes = "mac"; $0.lastModificationTime = self.time(10) }
        let linux = try makeEntry { $0.url = "linux"; $0.lastModificationTime = self.time(20) }
        let merged = try mergeBothWays(mac, linux)
        XCTAssertEqual(merged.notes, "")
        XCTAssertEqual(merged.url, "linux")
        XCTAssertEqual(merged.history.map(\.notes), ["mac"])
    }

    func testTwoVersionsOfOneSecondAreBothKept() throws {
        let base = try makeEntry()
        let mac = try edited(base, at: 10) { $0.title = "Mac" }
        let linux = try edited(base, at: 10) { $0.title = "Linux" }
        let merged = try mergeBothWays(mac, linux)
        XCTAssertEqual(merged.lastModificationTime, time(11))
        XCTAssertEqual(Set(merged.history.map(\.title)), ["Entry", "Mac", "Linux"])

        var macLater = mac, linuxLater = linux
        macLater = try edited(macLater, at: 30) { $0.title = "End" }
        linuxLater = try edited(linuxLater, at: 30) { $0.title = "End" }
        let later = try mergeBothWays(macLater, linuxLater)
        XCTAssertEqual(Set(later.history.map(\.title)), ["Entry", "Mac", "Linux"], "Also when both are history already")
    }

    func testANormalisingSaveElsewhereIsNoChange() throws {
        let base = try makeEntry()
        let mac = try edited(base, at: 10) { $0.notes = "mac" }
        // Another program writes default elements into every version it saves.
        func rewritten(_ entry: KPEntry) -> KPEntry {
            var entry = entry
            entry.unknownXML.append(xml: "<ForegroundColor></ForegroundColor>", insertionIndex: 2)
            entry.history = entry.history.map(rewritten)
            return entry
        }
        let linux = rewritten(try edited(base, at: 20) { $0.url = "linux" })
        let merged = try mergeBothWays(mac, linux)
        XCTAssertEqual(merged.notes, "mac")
        XCTAssertEqual(merged.url, "linux")

        let result = try KDBXMerger.merge(local: side(mac), remote: side(rewritten(mac)), sessionKey: sessionKey)
        XCTAssertFalse(result.summary.hasChanges)
    }

    /// The other device's KeePassXC merges whole entries by date.
    func testAWholeEntryMergeElsewhereSettlesOnTheCombinedEntry() throws {
        let base = try makeEntry()
        let mac = try edited(base, at: 10) { $0.notes = "mac" }
        let linux = try edited(base, at: 20) { $0.url = "linux" }
        let combined = try mergeBothWays(mac, linux)
        let whole = wholeEntryMerge(target: linux, source: mac)
        XCTAssertEqual(whole.notes, "")

        let onLinux = wholeEntryMerge(target: whole, source: combined)
        let onMac = try mergeBothWays(combined, whole)
        for entry in [onLinux, onMac] {
            XCTAssertEqual(entry.notes, "mac")
            XCTAssertEqual(entry.url, "linux")
            XCTAssertEqual(entry.lastModificationTime, combined.lastModificationTime)
        }
        // Linux goes on from its own result; the combined fields still survive.
        let next = try edited(whole, at: 40) { $0.title = "Next" }
        let settled = try mergeBothWays(combined, next)
        XCTAssertEqual([settled.title, settled.notes, settled.url], ["Next", "mac", "linux"])
    }

    // MARK: - Random edits

    /// Two devices edit and merge at random, in every third run only one of
    /// them merges. No version, entry or file ever vanishes, and both end up
    /// the same.
    func testRandomEditsNeverLoseAVersionAndAlwaysConverge() throws {
        try runRandomEdits(seeds: 1...150, keepsAllVersions: true)
    }

    /// With a short history some versions go, but no entry, and merges still settle.
    func testRandomEditsConvergeUnderAShortHistoryLimit() throws {
        historyMaxItems = 4
        try runRandomEdits(seeds: 200...350, keepsAllVersions: false)
    }

    private var historyMaxItems = -1

    private func runRandomEdits(seeds: ClosedRange<Int>, keepsAllVersions: Bool) throws {
        for seed in seeds {
            var random = Generator(state: UInt64(seed))
            let onlyOneMerges = seed.isMultiple(of: 3)
            var pools: [[Data]] = [[file("f0")], [file("f0")]]
            var devices = [[KPEntry]](repeating: try (0..<3).map { index in
                try makeEntry(id: UUID()) { $0.title = "Entry \(index)"; $0.attachments = [KPAttachment(name: "f", ref: 0)] }
            }, count: 2)
            var written = Set(try devices[0].map { try self.fingerprint($0, pools[0]) })
            var now = 1.0

            for step in 0..<30 {
                let device = Int.random(in: 0..<2, using: &random)
                // Often the same second on both, sometimes a clock that is behind.
                now += Double(Int.random(in: 0...2, using: &random))
                let clock = now - (device == 1 && seed.isMultiple(of: 5) ? 3 : 0)
                if Int.random(in: 0..<4, using: &random) > 0 {
                    let index = Int.random(in: 0..<devices[device].count, using: &random)
                    let previous = devices[device][index]
                    let previousTime = try XCTUnwrap(previous.lastModificationTime)
                    let token = "s\(seed)-\(step)"
                    let kind = Int.random(in: 0..<8, using: &random)
                    // A program never dates its own next version the same as the one before.
                    let date = max(clock, previousTime.timeIntervalSince(time(0)) + 1)
                    devices[device][index] = try edited(previous, at: date) {
                        switch kind {
                        case 0: $0.notes = token
                        case 1: $0.password = try self.seal(token)
                        case 2: $0.customFields["K\(step % 3)"] = token
                        case 3: $0.customFields["K\(step % 3)"] = nil; $0.url = token
                        case 4: $0.tags = [token] + $0.tags.prefix(1); $0.hasTagsElement = true
                        case 5: $0 = EntryExpiryXML.entry($0, expiring: .at(self.time(9000 + Double(step))))
                        case 6: $0.otpURL = "otpauth://totp/x?secret=JBSWY3DPEHPK3PXP&issuer=\(token)"
                        default:
                            pools[device].append(self.file(token))
                            $0.attachments = [KPAttachment(name: "f\(step % 2)", ref: pools[device].count - 1)]
                                + $0.attachments.filter { $0.name != "f\(step % 2)" }
                        }
                    }
                    written.insert(try fingerprint(devices[device][index], pools[device]))
                } else if Bool.random(using: &random) {
                    let new = try makeEntry(id: UUID()) { $0.title = "New \(step)"; $0.lastModificationTime = self.time(clock) }
                    devices[device].append(new)
                    written.insert(try fingerprint(new, pools[device]))
                } else if device == 0 || !onlyOneMerges {
                    let result = try merge(devices[device], pools[device], devices[1 - device], pools[1 - device])
                    devices[device] = result.entries
                    pools[device] = result.pool
                    for entry in result.entries { written.insert(try fingerprint(entry, result.pool)) }
                }
            }

            let first = try merge(devices[0], pools[0], devices[1], pools[1])
            let second = try merge(devices[1], pools[1], devices[0], pools[0])
            XCTAssertEqual(try currents(first), try currents(second), "seed \(seed): both directions agree")
            for result in [first, second] {
                let all = Set(try result.entries.flatMap { try ([$0] + $0.history).map { try self.fingerprint($0, result.pool) } })
                XCTAssertTrue(!keepsAllVersions || written.isSubset(of: all), "seed \(seed): lost \(written.subtracting(all).count) versions")
                XCTAssertEqual(Set(result.entries.map(\.id)), Set((devices[0] + devices[1]).map(\.id)))
            }
            for (local, remote) in [(first, second), (second, first)] {
                let again = try KDBXMerger.merge(local: side(local), remote: side(remote), sessionKey: sessionKey)
                XCTAssertFalse(again.summary.hasChanges, "seed \(seed): settled \(again.summary)")
            }
            for old in devices.indices {
                let again = try KDBXMerger.merge(
                    local: side(first), remote: side(devices[old], fields: pools[old]), sessionKey: sessionKey
                )
                XCTAssertFalse(again.summary.hasChanges, "seed \(seed): the same copy again \(again.summary)")
            }
        }
    }

    // MARK: - Helpers

    private typealias Device = (entries: [KPEntry], pool: [Data])

    private func merge(_ local: [KPEntry], _ localPool: [Data], _ remote: [KPEntry], _ remotePool: [Data]) throws -> Device {
        let result = try KDBXMerger.merge(
            local: side(local, fields: localPool), remote: side(remote, fields: remotePool), sessionKey: sessionKey
        )
        return (result.rootGroup.allEntries, result.binaryPoolFields)
    }

    private func currents(_ device: Device) throws -> [UUID: String] {
        Dictionary(uniqueKeysWithValues: try device.entries.map { ($0.id, try fingerprint($0, device.pool)) })
    }

    /// Everything a person can see in a version, and its date.
    private func fingerprint(_ entry: KPEntry, _ pool: [Data]) throws -> String {
        [
            entry.id.uuidString, "\(entry.lastModificationTime?.timeIntervalSince1970 ?? 0)", entry.title, entry.username,
            try text(entry.password), entry.url, entry.notes, entry.otpURL ?? "", "\(entry.enabledExpiryTime?.timeIntervalSince1970 ?? 0)",
            entry.tags.sorted().joined(separator: ","),
            entry.customFields.map { "\($0)=\($1)" }.sorted().joined(separator: ","),
            files(entry, pool).sorted().joined(separator: ","),
        ].joined(separator: "|")
    }

    private func files(_ entry: KPEntry, _ pool: [Data]) -> Set<String> {
        Set(entry.attachments.map { attachment in
            let data = pool.indices.contains(attachment.ref) ? pool[attachment.ref].dropFirst() : Data("missing".utf8)
            return "\(attachment.name)=\(String(decoding: data, as: UTF8.self))"
        })
    }

    private func mergeBothWays(_ first: KPEntry, _ second: KPEntry) throws -> KPEntry {
        var results: [KPEntry] = []
        for (local, remote) in [(first, second), (second, first)] {
            let result = try KDBXMerger.merge(local: side(local), remote: side(remote), sessionKey: sessionKey)
            for source in [local, remote] {
                let again = try KDBXMerger.merge(
                    local: .init(rootGroup: result.rootGroup, meta: result.meta), remote: side(source), sessionKey: sessionKey
                )
                XCTAssertFalse(again.summary.hasChanges, "Merging the same copy twice changes nothing")
            }
            results.append(try XCTUnwrap(result.rootGroup.allEntries.first))
        }
        XCTAssertEqual(try fingerprint(results[0], []), try fingerprint(results[1], []))
        XCTAssertEqual(
            Set(try results[0].history.map { try fingerprint($0, []) }), Set(try results[1].history.map { try fingerprint($0, []) })
        )
        return results[0]
    }

    /// KeePassXC's `Merger`: the newer version whole, one history version per second.
    private func wholeEntryMerge(target: KPEntry, source: KPEntry) -> KPEntry {
        let sourceIsNewer = KDBXMerger.isNewer(source.lastModificationTime, than: target.lastModificationTime)
        var winner = sourceIsNewer ? source : target
        let loser = sourceIsNewer ? target : source
        var bySecond: [Date: KPEntry] = [:]
        for version in loser.history + winner.history + (loser.lastModificationTime == winner.lastModificationTime ? [] : [loser]) {
            bySecond[version.lastModificationTime ?? .distantPast] = version.cloneForHistory()
        }
        winner.history = bySecond.sorted { $0.key < $1.key }.map(\.value)
        return winner
    }

    private func edited(_ entry: KPEntry, at offset: TimeInterval, _ change: (inout KPEntry) throws -> Void) throws -> KPEntry {
        var updated = entry
        updated.history = entry.history + [entry.cloneForHistory()]
        updated.lastModificationTime = time(offset)
        try change(&updated)
        return updated
    }

    private func makeEntry(id: UUID? = nil, _ change: (inout KPEntry) throws -> Void = { _ in }) throws -> KPEntry {
        var entry = KPEntry(
            id: id ?? entryID, title: "Entry", username: "user", password: try seal("password"),
            creationTime: time(0), lastModificationTime: time(0)
        )
        try change(&entry)
        return entry
    }

    private func side(_ entry: KPEntry, files: [String] = []) -> KDBXMerger.Side {
        side([entry], fields: files.map(file))
    }

    private func side(_ device: Device) -> KDBXMerger.Side { side(device.entries, fields: device.pool) }

    private func side(_ entries: [KPEntry], fields: [Data]) -> KDBXMerger.Side {
        var meta = KPMeta()
        meta.historyMaxItems = historyMaxItems
        meta.historyMaxSize = -1
        return .init(rootGroup: KPGroup(id: rootID, name: "Root", groups: [
            KPGroup(id: groupID, name: "Work", entries: entries),
        ]), meta: meta, binaryPoolFields: fields)
    }

    private func file(_ content: String) -> Data { Data([1]) + Data(content.utf8) }
    private func seal(_ text: String) throws -> EncryptedValue { try EncryptedValue.encrypt(text, using: sessionKey) }
    private func text(_ value: EncryptedValue) throws -> String { try value.decrypt(using: sessionKey) }
    private func time(_ offset: TimeInterval) -> Date { Date(timeIntervalSince1970: 1_700_000_000 + offset) }

    /// SplitMix64, so a failing seed can be run again.
    private struct Generator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var value = state
            value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
            value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
            return value ^ (value >> 31)
        }
    }
}
