// probe: swiftc -O -parse-as-library, output varies
// Output varies: case 2 blocks one cooperative-pool thread on purpose, so on a one-core host
// the detached worker has no thread to run on until the bound passes.
// Should 1 (Review on rev 0.1): what can observe host state between a non-nested entry's
// `runSegment` (whose `drainProducts` resumes callers and launches effects) and its hand-off.
// Two cases, each in one entry of an actor that, standing in for the hook, waits up to 5 s on a
// semaphore that only the other side signals after reading a lock-protected marker:
// 1. a caller waiting in an actor-isolated `withCheckedContinuation` (the shape of
//    `TurnActor.sendAndWait`), resumed by the entry: its continuation resumes on the actor;
// 2. a worker the entry launched onto the global executor (the shape of an effect's
//    `@concurrent` work): it runs while the entry is still on the actor;
// 3. a caller isolated to ANOTHER actor (outside the domain: a router, NIO, a test task) that
//    awaits the host's isolated method: does its code after the await run before the entry ends,
//    or does the resumption pass through the host's executor first?
import Foundation

final class Marker: @unchecked Sendable {
    private let lock = NSLock()
    private var value = "before hook"
    func read() -> String { lock.withLock { value } }
    func write(_ v: String) { lock.withLock { value = v } }
}

actor Host {
    var waiter: CheckedContinuation<Void, Never>?
    let marker = Marker()
    var isolatedState = "before hook"
    func wait() async { await withCheckedContinuation { waiter = $0 } }
    func isolatedRead() -> String { isolatedState }

    /// Case 1: resume the caller (drainProducts), then the hand-off.
    func entryResumingCaller(_ seen: DispatchSemaphore) {
        waiter?.resume(); waiter = nil
        let first = seen.wait(timeout: .now() + 5) == .success
        print("1. resumed caller observed the marker before the hook: \(first)")
        marker.write("after hook"); isolatedState = "after hook"
    }

    /// Case 3: resume a caller waiting from another actor, then the hand-off.
    func entryResumingOutsideCaller(_ seen: DispatchSemaphore) {
        marker.write("before hook"); isolatedState = "before hook"
        waiter?.resume(); waiter = nil
        let first = seen.wait(timeout: .now() + 5) == .success
        print("3. out-of-domain caller observed the marker before the hook: \(first)")
        marker.write("after hook"); isolatedState = "after hook"
    }

    /// Case 2: launch a worker (drainProducts' effect launch), then the hand-off.
    func entryLaunchingWorker(_ seen: DispatchSemaphore, _ observed: Marker) {
        marker.write("before hook"); isolatedState = "before hook"
        let marker = self.marker
        Task.detached { observed.write(marker.read()); seen.signal() }
        let first = seen.wait(timeout: .now() + 5) == .success
        print("2. launched worker observed the marker before the hook: \(first) (it read: \(observed.read()))")
        marker.write("after hook"); isolatedState = "after hook"
    }
}

/// An actor outside the host's domain: its caller code runs on its own executor.
actor Outside {
    func callAndRead(_ host: Host, _ seen: DispatchSemaphore) async -> String {
        await host.wait()
        let read = host.marker.read()
        seen.signal()
        return read
    }
}

@main struct Probe {
    static func main() async {
        let host = Host()
        let seen1 = DispatchSemaphore(value: 0)
        let caller = Task.detached { () -> String in
            await host.wait()
            let read = host.marker.read()
            seen1.signal()
            return read
        }
        while await host.waiter == nil { await Task.yield() }
        await host.entryResumingCaller(seen1)
        print("1. the caller's read, after it resumed: \(await caller.value); its isolated read: \(await host.isolatedRead())")
        await host.entryLaunchingWorker(DispatchSemaphore(value: 0), Marker())
        let outside = Outside(), seen3 = DispatchSemaphore(value: 0)
        let outsideCall = Task.detached { await outside.callAndRead(host, seen3) }
        while await host.waiter == nil { await Task.yield() }
        await host.entryResumingOutsideCaller(seen3)
        print("3. the out-of-domain caller's read, after it resumed: \(await outsideCall.value)")
    }
}
