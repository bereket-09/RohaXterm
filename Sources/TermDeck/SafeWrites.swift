import Foundation

extension FileHandle {
    /// Writes to a helper process's stdin without taking the app down if it has
    /// already exited. The legacy `write(_:)` raises an Objective-C exception on
    /// EPIPE, and without `SIG_IGN` the write itself kills the process (exit 141).
    /// Returns false when the write failed.
    @discardableResult
    func writeQuietly(_ data: Data) -> Bool {
        do { try write(contentsOf: data); return true } catch { return false }
    }
}

enum SafeWrites {
    /// Called first thing at launch: a write to a closed pipe or socket returns
    /// EPIPE instead of killing TermDeck.
    static func install() { signal(SIGPIPE, SIG_IGN) }

    /// `TermDeck --pipe-selftest`: writes to the stdin of a child that has already exited,
    /// the way the Docker, Stats, SFTP, SSM and agent helpers do. Exit 0 means the app survives.
    static func selfTest() -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        let inp = Pipe()
        p.standardInput = inp
        p.standardOutput = FileHandle.nullDevice
        do { try p.run() } catch { print("FAIL could not start /usr/bin/true"); return 1 }
        p.waitUntilExit()
        let ok = inp.fileHandleForWriting.writeQuietly(Data(repeating: 0x41, count: 256 * 1024))
        try? inp.fileHandleForWriting.close()
        print(ok ? "FAIL write to a dead child reported success" : "OK write to a dead child failed quietly; app still running")
        return ok ? 1 : 0
    }
}
