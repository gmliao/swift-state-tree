import Foundation
import SwiftStateTree
import SwiftStateTurns

// The probe's worker side (5d-pre item 4), kept out of the machine's file: its act log is a
// lock-guarded box, which a machine's file may not hold (the machine-file lint).

/// `probeRun`'s way to return no input (#1207): the probe's `perform` turns it into nil.
struct ProbeNoResult: Error {}

/// The probe's worker side of a request link (5d-pre item 4): the erased `run` every probe
/// `.prepare` link and requesting gate declares.
let probeRun: FlowRun<FlowProbeMachine> = { ask, worker in
    guard let request = ask as? ProbeRequest else { preconditionFailure("the probe's ask is a ProbeRequest, not \(type(of: ask))") }
    return try await probeWork(request, worker)
}

/// `probeRun` typed, for the builder's `run:`.
@Sendable func probeWork(_ request: ProbeRequest, _ worker: FlowWorker<FlowProbeMachine>) async throws -> Int {
    let kit = worker.behavior
    let fixture = kit.fixture
    let seam = worker.seam
    fixture.open("at " + request.gate)
    _ = await fixture.waitUnlessCancelled(request.gate)
    if request.returnsNil == .always { throw ProbeNoResult() }
    if request.acts {
        // The act's body opens "act body <instance>": a test sees that it ran.
        #if DEBUG
        let current = request.holdsAct
            ? await worker.interimAct(before: {
                fixture.open("act hold")
                await fixture.wait("act release")
            }) { fixture.open("act body \(seam.instance)") }
            : await worker.interimAct { fixture.open("act body \(seam.instance)") }
        #else
        let current = await worker.interimAct { fixture.open("act body \(seam.instance)") }
        #endif
        fixture.open("acted \(kit.acts.append(current))")
        await kit.returnHolds.at(.afterAct)
        if request.actsTwice {
            let again = await worker.interimAct { fixture.open("second act body \(seam.instance)") }
            fixture.open("acted \(kit.acts.append(again))")
        }
        if request.returnsNil == .afterAct { throw ProbeNoResult() }
        if !current, request.returnsNil == .afterARefusedAct { throw ProbeNoResult() }
    }
    if request.rethrowsGenerationEnded { throw FlowError.generationEnded(began: 9, current: 10) }
    if request.fails { throw ProbeFailure(value: request.value) }
    return request.value
}

/// The acts the probe's workers made, in order: accepted (true) or refused.
final class ProbeActLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Bool] = []
    /// Appends and returns the count so far.
    func append(_ current: Bool) -> Int { lock.withLock { values.append(current); return values.count } }
    var all: [Bool] { lock.withLock { values } }
}

/// Where a test holds a probe worker before it returns (#1213): right after its act.
enum ProbeReturnPoint: Hashable, Sendable { case afterAct }

/// The first `FlowWorker` a test's `run` was handed, kept past its request (5d-pre item 4).
final class ProbeKeptWorker: @unchecked Sendable {
    private let lock = NSLock()
    private var kept: FlowWorker<FlowProbeMachine>?
    func keep(_ worker: FlowWorker<FlowProbeMachine>) { lock.withLock { if kept == nil { kept = worker } } }
    var worker: FlowWorker<FlowProbeMachine>? { lock.withLock { kept } }
}

/// The calls the probe's `perform` was handed, in order (a forwarded call's case, Review S1 on #1223).
final class ProbeCallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [(FlowSeam, FlowCall)] = []
    func append(_ seam: FlowSeam, _ call: FlowCall) { lock.withLock { values.append((seam, call)) } }
    var all: [(FlowSeam, FlowCall)] { lock.withLock { values } }
    /// Drops the log, and with it the calls' payloads (#1321): the log is the test host's own
    /// copy, so a payload's lifetime case clears it before it waits for the payload's release.
    func removeAll() { lock.withLock { values = [] } }
}

/// The results the workers returned, with their seams (#1637's replay row).
final class ProbeResultLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [(FlowSeam, Result<any FlowValue, any Error>)] = []
    func append(_ seam: FlowSeam, _ result: Result<any FlowValue, any Error>) { lock.withLock { values.append((seam, result)) } }
    var all: [(FlowSeam, Result<any FlowValue, any Error>)] { lock.withLock { values } }
}
