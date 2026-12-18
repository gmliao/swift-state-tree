P1 (B3-1c PR 1 plan rev 0): the write and iteration census of the adapter state that moves into its model, at main `7f465b162`.

Method, read-only, no build and no LSP (the build slot was held by another session):
- for each moved field (`joinAttempts`, `memberJoinAttempts`, `joiningSessions`, `pendingJoinStarts`/`nextJoinStartKey`, `routerAnswerOwed`, `endedSessions`, `connectionGenerations`, `sessionTickets`, `inboundClosedSessions`) and each `MembershipCoordinator` mutator, `git grep -n <name> 7f465b162 -- Sources/` lists every site;
- each site's enclosing function is found by a brace-depth walk of the file at that commit, and its callers by `git grep` of the function's name, up to one of five contexts: an interim act body (`TransportAdapter+Flows.swift`'s six `AdapterAccess` acts), an in-step port call (`assumeIsolated` from the keeper's step), `flush`, a `perform` worker, or host code;
- iteration sites are the field followed by `for … in`, `.keys`, `.values`, `.filter`, `.map`, `.sorted`, `first(where:)`, `reduce`, `union`, `count`;
- stored properties of the moved types are checked against `@PlainData` markers and `PlainData` conformances in `Sources/`.

The caller chains are grep-based (name matches), so an overload or a same-named function can hide or add a caller; anything not settled is marked UNKNOWN in the output. Spot-checked by hand at `TransportAdapter.swift:2252–2275` and `:5744–5758` (both as reported).
