import Darwin
import Foundation

/// Tells when the file behind an open local database changes, whoever writes
/// it: another KeePass program, or a sync tool renaming a finished copy over it.
///
/// Kernel events on the open file report a change at once. A rename puts
/// another file at the path, so the watcher moves on to that one. Because
/// network volumes send no events, and a sandbox may withhold them, the file's
/// identity, size and date are also compared every few seconds.
///
/// It only says "look again". A file caught half written makes a further
/// report when it grows, and a missing one is waited for.
final class LocalFileWatcher: @unchecked Sendable {
    private struct Signature: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanoseconds: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            seconds = info.st_mtimespec.tv_sec
            nanoseconds = info.st_mtimespec.tv_nsec
        }
    }

    /// How long a file must stay quiet before a change is reported.
    static let settleTime: TimeInterval = 0.3

    private let queue = DispatchQueue(label: "KeeForge.LocalFileWatcher", qos: .utility)
    private let locate: @Sendable () -> URL?
    private let onChange: @Sendable () -> Void
    // Everything below belongs to `queue`.
    private var url: URL?
    private var events: (any DispatchSourceFileSystemObject)?
    private var poll: (any DispatchSourceTimer)?
    private var pendingCheck: DispatchWorkItem?
    private var signature: Signature?
    private var watched: Signature?
    private var isStopped = false

    /// `locate` finds the file, and again once it is gone from where it was.
    init(pollInterval: TimeInterval = 5, locate: @escaping @Sendable () -> URL?, onChange: @escaping @Sendable () -> Void) {
        self.locate = locate
        self.onChange = onChange
        queue.async { [weak self] in self?.start(pollInterval: pollInterval) }
    }

    deinit {
        events?.cancel()
        poll?.cancel()
        pendingCheck?.cancel()
    }

    func stop() {
        queue.async { [self] in
            isStopped = true
            events?.cancel()
            poll?.cancel()
            pendingCheck?.cancel()
            events = nil
            poll = nil
        }
    }

    private func start(pollInterval: TimeInterval) {
        guard !isStopped else { return }
        url = locate()
        // What changed between reading the database and now is reported too:
        // the caller compares contents, so one report too many costs nothing.
        signature = look()
        onChange()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + pollInterval, repeating: pollInterval, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in self?.check() }
        timer.resume()
        poll = timer
    }

    private func scheduleCheck() {
        pendingCheck?.cancel()
        let check = DispatchWorkItem { [weak self] in self?.check() }
        pendingCheck = check
        queue.asyncAfter(deadline: .now() + Self.settleTime, execute: check)
    }

    private func check() {
        guard !isStopped else { return }
        // Gone for a moment while another program replaces it, or moved.
        guard let current = look() ?? relocate(), current != signature else { return }
        signature = current
        onChange()
    }

    private func relocate() -> Signature? {
        url = locate() ?? url
        return look()
    }

    /// The file's present state, with the kernel events moved to that file.
    private func look() -> Signature? {
        guard let url else { return nil }
        let hasSecurityScope = url.startAccessingSecurityScopedResource()
        defer { if hasSecurityScope { url.stopAccessingSecurityScopedResource() } }
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        let current = Signature(info)
        if events == nil || watched?.inode != current.inode || watched?.device != current.device { watch(url) }
        return current
    }

    private func watch(_ url: URL) {
        events?.cancel()
        events = nil
        watched = nil
        let descriptor = open(url.path, O_EVTONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            close(descriptor)
            return
        }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .extend, .delete, .rename, .link, .revoke], queue: queue
        )
        source.setEventHandler { [weak self] in self?.scheduleCheck() }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        events = source
        watched = Signature(info)
    }
}
