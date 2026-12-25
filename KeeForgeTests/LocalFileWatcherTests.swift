import XCTest
@testable import KeeForge

final class LocalFileWatcherTests: XCTestCase {
    private var folder: URL!
    private var file: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        file = folder.appendingPathComponent("a.kdbx")
        try Data("one".utf8).write(to: file)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    /// The poll is set far away, so only file events can report in time.
    func testWritesAndReplacementsAreReportedByEvents() async throws {
        let count = Counter()
        let file = try XCTUnwrap(file)
        let watcher = LocalFileWatcher(pollInterval: 600, locate: { file }, onChange: { count.add() })
        defer { watcher.stop() }
        try await reach(1, count)

        try append("two")
        try await reach(2, count)
        for (index, content) in ["three", "four"].enumerated() {
            let temporary = folder.appendingPathComponent(".syncthing.a.kdbx.tmp")
            try Data(content.utf8).write(to: temporary)
            XCTAssertEqual(rename(temporary.path, file.path), 0)
            try await reach(3 + index, count)
        }
        try append("five")
        try await reach(5, count)
    }

    func testThePollFindsAFileThatWasGoneAndOneThatMoved() async throws {
        let count = Counter()
        let file = try XCTUnwrap(file)
        let moved = folder.appendingPathComponent("b.kdbx")
        let watcher = LocalFileWatcher(pollInterval: 0.2, locate: {
            FileManager.default.fileExists(atPath: moved.path) ? moved : file
        }, onChange: { count.add() })
        defer { watcher.stop() }
        try await reach(1, count)
        try FileManager.default.removeItem(at: file)
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(count.value, 1, "A missing file is not a change to load")
        try Data("back".utf8).write(to: file)
        try await reach(2, count)
        try FileManager.default.moveItem(at: file, to: moved)
        try await Task.sleep(for: .seconds(1))
        let handle = try FileHandle(forWritingTo: moved)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("more".utf8))
        try handle.close()
        try await reach(3, count)
    }

    func testAStoppedWatcherIsSilent() async throws {
        let count = Counter()
        let file = try XCTUnwrap(file)
        let watcher = LocalFileWatcher(pollInterval: 0.2, locate: { file }, onChange: { count.add() })
        try await reach(1, count)
        watcher.stop()
        try append("two")
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(count.value, 1)
    }

    private func append(_ text: String) throws {
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
        try handle.close()
    }

    private func reach(_ target: Int, _ count: Counter) async throws {
        for _ in 0..<500 where count.value < target { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(count.value, target)
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = 0
        var value: Int { lock.withLock { stored } }
        func add() { lock.withLock { stored += 1 } }
    }
}
