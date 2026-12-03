// P-exec-borrowed, a probe for the K2-2 4d-5 plan (Notes/plans/2026-12-03-k2-2-4d-5-cutover.md,
// rev 4): the keeper borrows its core's default actor executor, and the core holds the keeper
// weak. Throwaway: not part of any target. Run on Linux (the cloud worker), debug; it may trap,
// so never on the Mac:
//
//   swiftc -Onone 2026-12-03-p-exec-borrowed.swift -o p-exec-borrowed && ./p-exec-borrowed
//
// Expected output, exit 0, no trap:
//   shared executor, keeper -> core assumeIsolated: true
//   shared executor, core -> keeper assumeIsolated: true
//   held task: keeper deinit before the task resumed: true
//   held task: owner after release: nil
//   held task: finished on the core's executor: true
//   held task: core deinit after the task: true
//   no-drain drop: keeper deinit: true, core deinit: true
//   actor path (placeholder executor): keeper deinit: true, placeholder deinit: true
//
// The shape: the core (`Turns`) is a default actor. The keeper (`Keeper`) declares
// `unownedExecutor` as the core's, so both run on one default actor's executor with no custom
// `SerialExecutor`. The core reaches its keeper through a weak box, set at the end of the
// keeper's init. A keeper on the actor path borrows a placeholder default actor's executor
// instead, since an actor that declares `unownedExecutor` can't fall back to its own.
import Foundation

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var names: [String] = []
    func note(_ name: String) { lock.withLock { names.append(name) } }
    func has(_ name: String) -> Bool { lock.withLock { names.contains(name) } }
    func index(_ name: String) -> Int? { lock.withLock { names.firstIndex(of: name) } }
}

let events = Counter()

/// The weak owner box, as `KeeperReference`: filled once the keeper exists.
final class OwnerBox: @unchecked Sendable {
    private let lock = NSLock()
    private weak var stored: Keeper?
    var keeper: Keeper? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

actor Turns {
    let tag: String
    let owner: OwnerBox
    init(tag: String, owner: OwnerBox) { self.tag = tag; self.owner = owner }
    deinit { events.note("core deinit \(tag)") }

    /// Suspends until the gate opens, then reads the owner on this executor.
    func suspendThenReadOwner(_ gate: Gate) async -> Bool {
        await gate.wait()
        events.note("task resumed \(tag)")
        return owner.keeper == nil
    }

    func callKeeperIsolated() -> Bool {
        guard let keeper = owner.keeper else { return false }
        return keeper.assumeIsolated { _ in true }
    }
}

actor Placeholder {
    let tag: String
    init(tag: String) { self.tag = tag }
    deinit { events.note("placeholder deinit \(tag)") }
}

actor Keeper {
    let tag: String
    nonisolated let turns: Turns?
    nonisolated let placeholder: Placeholder?
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        if let turns { return turns.unownedExecutor }
        return placeholder!.unownedExecutor
    }

    /// The live keeper: its core, then the weak box filled at the end of the init.
    init(live tag: String) {
        self.tag = tag
        let box = OwnerBox()
        self.turns = Turns(tag: tag, owner: box)
        self.placeholder = nil
        box.keeper = self
    }

    /// The actor path: no core, a placeholder default actor's executor.
    init(actorPath tag: String) {
        self.tag = tag
        self.turns = nil
        self.placeholder = Placeholder(tag: tag)
    }

    deinit { events.note("keeper deinit \(tag)") }

    func callCoreIsolated() -> Bool { turns!.assumeIsolated { _ in true } }
    func touch() {}
}

actor Gate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var opened = false
    func wait() async {
        if opened { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func open() { opened = true; continuation?.resume(); continuation = nil }
}

func settle() async { for _ in 0..<50 { await Task.yield() } }

func run() async {
    // 1. One executor: each side can assumeIsolated the other.
    do {
        let keeper = Keeper(live: "iso")
        print("shared executor, keeper -> core assumeIsolated: \(await keeper.callCoreIsolated())")
        print("shared executor, core -> keeper assumeIsolated: \(await keeper.turns!.callKeeperIsolated())")
    }
    // 2. A task held on the core outlives the keeper.
    do {
        var keeper: Keeper? = Keeper(live: "held")
        let turns = keeper!.turns!
        let gate = Gate()
        let task = Task { await turns.suspendThenReadOwner(gate) }
        await settle()
        keeper = nil
        await settle()
        let keeperGoneFirst = events.has("keeper deinit held") && !events.has("task resumed held")
        await gate.open()
        let ownerNil = await task.value
        print("held task: keeper deinit before the task resumed: \(keeperGoneFirst)")
        print("held task: owner after release: \(ownerNil ? "nil" : "alive")")
        print("held task: finished on the core's executor: \(events.has("task resumed held"))")
    }
    await settle()
    print("held task: core deinit after the task: \(events.has("core deinit held"))")
    // 3. A keeper dropped with nothing running: no cycle, both go.
    do { _ = Keeper(live: "nodrain") }
    await settle()
    print("no-drain drop: keeper deinit: \(events.has("keeper deinit nodrain")), core deinit: \(events.has("core deinit nodrain"))")
    // 4. The actor path borrows a placeholder's executor.
    do {
        let keeper = Keeper(actorPath: "actor")
        await keeper.touch()
    }
    await settle()
    print("actor path (placeholder executor): keeper deinit: \(events.has("keeper deinit actor")), placeholder deinit: \(events.has("placeholder deinit actor"))")
}

let semaphore = DispatchSemaphore(value: 0)
Task {
    await run()
    semaphore.signal()
}
semaphore.wait()
