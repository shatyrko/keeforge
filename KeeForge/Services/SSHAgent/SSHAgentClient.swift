#if os(macOS)
import AppKit
import Darwin

/// The program on the other end of an agent connection, as far as macOS tells:
/// enough to name it in the confirmation, not to trust it. The process that
/// connected can hand its socket to another, and any program can start `ssh`.
struct SSHAgentClient: Sendable, Equatable {
    /// The executable's file name, such as `ssh`.
    let programName: String?
    /// The app it was started from, such as Terminal.
    let appName: String?

    init(programName: String?, appName: String?) {
        self.programName = programName
        self.appName = appName
    }

    init(processID: pid_t) {
        programName = Self.executableName(of: processID)
        var appName: String?
        var ancestor = processID
        // Deep enough for an app's terminal, login, shell and git.
        for _ in 0 ..< 16 {
            if let app = NSRunningApplication(processIdentifier: ancestor), app.activationPolicy != .prohibited {
                appName = app.localizedName
                break
            }
            guard let parent = Self.parent(of: ancestor), parent > 1 else { break }
            ancestor = parent
        }
        self.appName = appName
    }

    private static func executableName(of processID: pid_t) -> String? {
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(processID, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        let path = String(decoding: buffer.prefix(Int(length)), as: UTF8.self)
        return URL(fileURLWithPath: path).lastPathComponent
    }

    private static func parent(of processID: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(processID, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return pid_t(info.pbi_ppid)
    }
}
#endif
