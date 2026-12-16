# Nested entries take no mail by default (#1625)

Status: open · rev 0 · 2026-12-16. This revision records the decision only. It does not establish which callers need fresh state or prove wake liveness.

## Problem and decision

In #1623's H2 case the keeper was kicking a session. While the keeper still held its machine for writing, the kick called the adapter synchronously. The adapter unbound the old session and called `endInboundQueue` before `lagEnd` (`Sources/SwiftStateTreeTransport/TransportAdapter.swift:2906–2910`). Asking for the dropped count also processed a pending `.entryRemoved`. Its retire output reached the adapter's flush, which sent a stream clear back into the borrowed keeper. The keeper refused reentry and the land shut down. The unrelated removal had acquired a way to run effects inside another machine's decision.

The local repair tracks keeper depth in seven adapter wrappers and postpones retires. That protects one output. A new output or a caller that misses the wrappers can recreate the same failure.

The [maintainer chose option b](https://github.com/gmliao/swift-state-tree/issues/1625#issuecomment-7772826544). When A is inside a machine step, a synchronous entry into sibling B in the same turn domain runs the requested operation and returns its answer immediately. By default it leaves B's mail for B's next own entry, including an edge or remainder wake. This applies throughout the nested entry, including its segment loop and epilogue. A skipped receive leaves the check, budget and remainder flag untouched.

Even the requested operation can produce effects. After A commits, flush A first, then deferred batches in encounter order, preserving FIFO within each core and bounding recursive drains. Machine code must make no effectful port calls. The recovery call in `Sources/SwiftStateTreeTransport/AdapterMachine.swift:584` must move to the flush or become a pure read.

The price is that B can answer before a previously accepted notice changes its state. A caller that requires that change must ask explicitly, as with `query(.takeMailbox)`. Taking mail does not grant permission to flush inside A. The in-step `Turn.takeMail` remains unconditional so a keeper failure visible at the final check can still stop the commit.

The decision cites 2,232 nested `lagQuery` calls that found mail pending. That count measures exposure, not how many answers would change. The same investigation observed no nested keeper entries and found no production core recording mail. RP3 nevertheless showed how replay could attach an own wake's mail to a later nested call. The decision gives the wake its own ordinal and requires recorded and replayed entry kinds to agree.

## Probes

Probes: none — this revision transcribes the maintainer's decision and the incident reported in #1625.

## Pull requests

Pull requests: none — this revision is a decision record only.
