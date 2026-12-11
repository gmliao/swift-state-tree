// Tests/SwiftStateTurnsTests/FlowRouteTests.swift
//
// #1238: a host routes its engine inputs through `flowRoute` and its late results through
// `flowRouteLate`. `flowEvent(of:)` is the inverse of the host's input builders, and
// `flowLateResult` (which counts an unmatched seam) has one caller.

import Foundation
@testable import SwiftStateTurns
import Testing

@Suite("Flow routing (#1238)")
struct FlowRouteTests {
    private static let id = FlowInstanceID(raw: 7)
    private static let at = TurnInstant(nanoseconds: 1_000)
    private static let seam = FlowSeam(instance: FlowInstanceID(raw: 7), generation: Generation(raw: 1), link: 0, filing: 1)

    /// The event, by kind and identity (a result's value isn't compared).
    private static func name(_ event: FlowEvent?) -> String {
        switch event {
        case let .resume(id)?: "resume \(id)"
        case let .timer(id, at)?: "timer \(id) \(at.nanoseconds)"
        case let .result(seam, result)?: "result \(seam.instance) \(seam.filing) \((try? result.get()) == nil ? "failure" : "success")"
        case nil: "nil"
        }
    }

    private static func roundTrip<M: FlowHost>(_: M.Type) -> [String] {
        [name(M.flowEvent(of: M.flowResumeInput(id))), name(M.flowEvent(of: M.flowTimerInput(id, at: at)))]
    }

    @Test("flowEvent(of:) reads back each host's resume and timer inputs, or nil where the host maps them to its own input")
    func resumeAndTimerRoundTrip() {
        #expect(Self.roundTrip(FlowProbeMachine.self) == ["resume f7", "timer f7 1000"])
        #expect(Self.roundTrip(MailStepFlowMachine.self) == ["resume f7", "timer f7 1000"])
        // Its timer input is a resume.
        #expect(Self.roundTrip(MeteredFlowMachine.self) == ["resume f7", "resume f7"])
        // Its timer input is `.noop`, its own.
        #expect(Self.roundTrip(PlainActMachine.self) == ["resume f7", "nil"])
        #expect(Self.roundTrip(HostWaiterMachine.self) == ["resume f7", "nil"])
        // Both map to `.end`, its own.
        #expect(Self.roundTrip(FramedFlowMachine.self) == ["nil", "nil"])
        #expect(Self.roundTrip(NoBarrierFlowMachine.self) == ["nil", "nil"])
    }

    @Test("A result input maps back to its seam, and a host input to nil")
    func resultRoundTrip() {
        #expect(Self.name(FlowProbeMachine.flowEvent(of: .result(Self.seam, .success(3)))) == "result f7 1 success")
        #expect(Self.name(PlainActMachine.flowEvent(of: .result(Self.seam, .failure(CancellationError())))) == "result f7 1 failure")
        #expect(Self.name(MeteredFlowMachine.flowEvent(of: .result(Self.seam))) == "result f7 1 success")
        #expect(Self.name(NoBarrierFlowMachine.flowEvent(of: .result(Self.seam))) == "result f7 1 success")
        #expect(Self.name(FramedFlowMachine.flowEvent(of: .resultFailed(Self.seam))) == "result f7 1 failure")
        #expect(Self.name(PlainActMachine.flowEvent(of: .noop)) == "nil")
    }

    @Test("flowRouteLate counts an unmatched late result once, retires a matched one without counting, and ignores a host input")
    func lateResultCountsOnce() {
        var machine = PlainActMachine()
        let routedHost = machine.flowRouteLate(.noop)
        #expect(!routedHost)
        #expect(machine.flows.lateUnmatched == 0)

        machine.flows.retiring[RequestID(raw: 1)] = Self.seam
        let matched = machine.flowRouteLate(.result(Self.seam, .success(1)))
        #expect(matched)
        #expect(machine.flows.retiring.isEmpty, "the matched seam wasn't retired")
        #expect(machine.flows.lateUnmatched == 0, "a matched late result was counted")

        let unmatched = machine.flowRouteLate(.result(Self.seam, .success(1)))
        #expect(unmatched)
        #expect(machine.flows.lateUnmatched == 1, "an unmatched late result counted \(machine.flows.lateUnmatched) times")
    }
}
