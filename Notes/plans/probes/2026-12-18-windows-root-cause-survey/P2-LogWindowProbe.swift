// Survey probe P2 (Notes/plans/2026-12-18-windows-root-cause-survey.md): not for merge.
// Thread-local depths of "a core step is running" and "runOwed is running" on this thread, read
// by the adapter's DEBUG log wrapper, which records a line emitted inside either window.
import Foundation

public enum _LogWindowProbe {
    final class Depths { var stepping: [String] = []; var owed = 0 }
    static let key: pthread_key_t = {
        var key = pthread_key_t()
        pthread_key_create(&key, nil)
        return key
    }()
    static var depths: Depths {
        if let raw = pthread_getspecific(key) { return Unmanaged<Depths>.fromOpaque(raw).takeUnretainedValue() }
        let fresh = Depths()
        pthread_setspecific(key, Unmanaged.passRetained(fresh).toOpaque())
        return fresh
    }
    public static func enterStep(_ machine: String) { depths.stepping.append(machine) }
    public static func leaveStep() { _ = depths.stepping.popLast() }
    public static func enterOwed() { depths.owed += 1 }
    public static func leaveOwed() { depths.owed -= 1 }
    /// The window a line emitted now falls in, or nil.
    public static func window() -> String? {
        let d = depths
        let steps = d.stepping.isEmpty ? "" : "stepping[" + d.stepping.joined(separator: ">") + "]"
        if d.owed > 0 { return steps.isEmpty ? "runOwed" : "runOwed+" + steps }
        return steps.isEmpty ? nil : steps
    }
    static let lock = NSLock()
    static let path = ProcessInfo.processInfo.environment["LOG_WINDOW_PROBE_FILE"]
    public static func record(_ line: String) {
        guard let path else { return }
        lock.lock(); defer { lock.unlock() }
        if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
        guard let handle = FileHandle(forWritingAtPath: path) else { return }
        handle.seekToEndOfFile()
        handle.write(Data((line + "\n").utf8))
        try? handle.close()
    }
}
