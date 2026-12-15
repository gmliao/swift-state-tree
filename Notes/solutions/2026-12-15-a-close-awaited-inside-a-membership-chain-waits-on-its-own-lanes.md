---
title: "A transport close awaited inside a membership chain waits on the chain's own lanes when the adapter is the delegate: issue it after the chain"
module: SwiftStateTreeTransport
date: 2026-12-15
problem_type: bug_class
component: adapter-membership-chains
symptoms:
  - "registerSession never returns after a refusal that closes the session"
  - "a test with the adapter as the transport's delegate hangs to its bound; the same test without a delegate passes"
  - "a held membership chain blocks every close's disconnect, even of another session"
root_cause: a_chain_link_awaited_transport_close_whose_disconnect_queues_on_the_lanes_the_chain_holds
resolution_type: design_rule
severity: high
tags:
  - reentrancy
  - membership
  - lanes
  - transport-close
  - deadlock
related:
  - "#1563"
  - "#1569"
---

**Problem.** #1563's first fix refused a registration whose bind came after the land failed. In the register chain's bind link, after the act, it then awaited `transport.closeSession(…, .landFailed)`. Codex found a deadlock on #1569 and Review's probe confirmed it: with the adapter as the transport's delegate, `registerSession` never returned (`registrationReturned=false` at the 63 s hang bound). With the close deleted, the probe returned in 0.012 s.

**Root cause.** A membership chain holds its lanes (`.acquires(MembershipHolds.session, MembershipHolds.land)`) until it ends. `WebSocketTransport.closeSession` runs `handleDisconnection` before it closes the connection, and that calls the delegate's `onDisconnect`. When the delegate is the adapter, the disconnect is a membership chain of its own, and it queues on the same session's lane. So the link waits for the close, the close waits for the disconnect, and the disconnect waits for the link's lanes. A test without a delegate never sees this: `onDisconnect` goes nowhere.

**Fix.** The bind only marks the close: `PendingRegistration.closesForLandFailure` with the generation. Its caller, `_registerSessionQueued`, issues the close with `closeSessionDetached` once `sendAndWait(.register)` has returned and the lanes are released, the same way the reserved-ID refusal already closes. Nothing on the register path awaits the close (#1569, 01c79929a).

**Prevention.**
- Never await, inside a membership chain link, a call whose completion waits on a delegate callback that takes this chain's lanes (a transport close with the adapter as the delegate is one). Carry it out of the chain: mark it in the chain's data and issue it from the caller after the chain, or post it as an owed effect.
- Pin it with a row that sets the adapter as the transport's delegate (f13d in `LandFailureCloseContractTests`). The same row without a delegate is green on the broken code.
- When a test holds a chain at a hold point with the adapter as the delegate, every close's disconnect, even another session's, waits for that chain. Such a row can't observe a close while the chain is held. Release the hold on a state that doesn't need a close, such as `outputGate.isClosed`.
