// Tests/SwiftStateTreeTestSupport/ReplayTestTempFiles.swift
//
// The tests' record files (`.sstr`, `.json`) (#1491). Each test run made its own file in the
// temporary directory and never removed it: 44 files per full run. They now go into one
// directory per test process, removed when the process exits, so a run leaves nothing behind
// and a test needs no cleanup of its own.

import Foundation

/// The directory's path for `atexit`, which takes a closure that captures nothing.
nonisolated(unsafe) private var replayTestTempDirectoryPath: String?

package enum ReplayTestTempFiles {
    /// Created on first use, removed at process exit.
    private static let directory: String = {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("sst-replay-tests-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        replayTestTempDirectoryPath = url.path
        atexit {
            if let path = replayTestTempDirectoryPath { try? FileManager.default.removeItem(atPath: path) }
        }
        return url.path
    }()

    /// A new, unused path named `<prefix>-<uuid>.<ext>` in the process's directory.
    package static func path(_ prefix: String, _ ext: String) -> String {
        (directory as NSString).appendingPathComponent("\(prefix)-\(UUID().uuidString).\(ext)")
    }
}
