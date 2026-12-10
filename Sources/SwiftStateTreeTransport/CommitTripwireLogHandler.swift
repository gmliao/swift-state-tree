// D27's log check for the adapter (#954 §4.8, #546 B2-3 B2-D9): in debug builds the adapter's
// logger emits through this handler, which traps when a line is emitted while the engine's commit
// flag is set (a sync commit's part 3). A line produced there goes through `logAfterCommit`,
// which emits it after the commit; reading the logger in part 3 is fine, emitting isn't.

#if DEBUG
import Logging
import SwiftStateTurns

struct CommitTripwireLogHandler: LogHandler {
    var base: any LogHandler

    static func wrapping(_ logger: Logger) -> Logger {
        let base = logger.handler
        return Logger(label: logger.label) { _ in CommitTripwireLogHandler(base: base) }
    }

    var metadata: Logger.Metadata {
        get { base.metadata }
        set { base.metadata = newValue }
    }

    var logLevel: Logger.Level {
        get { base.logLevel }
        set { base.logLevel = newValue }
    }

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { base[metadataKey: key] }
        set { base[metadataKey: key] = newValue }
    }

    func log(
        level: Logger.Level, message: Logger.Message, metadata: Logger.Metadata?,
        source: String, file: String, function: String, line: UInt
    ) {
        FlowTripwire.userCode("the transport adapter's log handler (\(level): \(message))")
        base.log(level: level, message: message, metadata: metadata, source: source, file: file, function: function, line: line)
    }
}
#endif
