---
title: "A stage's upstream is attached once; identity comparison between replaceable ports is the symptom"
module: SwiftStateTree
date: 2026-12-14
problem_type: bug_class
component: keeper-transport-attach
symptoms:
  - "a port attached after a failure or a drain begin hears the end notice, or takes the failed port's notices"
  - "identity checks (`===`, `ObjectIdentifier`, `type(of:) is AnyClass`) pick which port a teardown tells"
  - "a value-type port has no identity, so it is closed twice or not told"
root_cause: replaceable_upstream_compared_by_identity
resolution_type: design_rule
severity: medium
tags:
  - transport
  - attach
  - identity
  - keeper
  - teardown
  - token
related:
  - "#1522"
  - "#698"
  - "#1425"
  - "#546"
---

**Problem.** A live keeper's transport could be replaced at any time (`setTransport` again), and a keeper never attached bound the first adapter that made a sync request. Each path that had to know "which port is this keeper's" (the drain's notify link, the failure teardown, the re-entry gate close, the sync request's acceptance) answered by comparing port identities: `drainFlowIsAnotherPort`, `failureClosedPort`, the bound requester's `ObjectIdentifier`, the sentinel's `reentryClosedGate`. Every new window between two attaches (#698, #1425) added another identity rule, with value-type special cases.

**Root cause.** The keeper allowed its upstream to change mid-life, so every consumer of "the port" had to re-decide it, and identity was the only handle it had.

**Fix (#1522).** A keeper's transport is attached once, as Combine's `receive(subscription:)` and NIO's `handlerAdded` are: `attachTransport(_:)` refuses a second attach (`.alreadyAttached`) and any attach on an ended land (`.landEnded`), and changes nothing when it refuses. The attach hands the port a token (`KeeperAttachment`, the sync binding's generation) through `keeperAttached(_:)`; a sync request presents it, and the keeper accepts it while it is current (a detach retires it). An unattached keeper refuses sync requests. With no later port possible, the notify link tells the captured port only, the failure teardown reads the attached port, and the re-entry gate close asks the caller which gate it closes (its attachment), with a set-once flag on the attached gate's box instead of an identity.

**Prevention.** When code needs "is this the same upstream as before", first ask whether the upstream may change at all. If it needn't, attach once and refuse the rest; if it must, issue a token at the attach (a generation, `GenerationTable`) and compare tokens, never the ports' identities. A row that attaches twice, attaches after a failure or a drain begin, or presents a retired token pins it (`TransportAttachOnceTests`).
