# Conversations between machines

A *flow* is one machine's decision process (`handler-principles.md`). A *conversation* is an exchange between machines: each side runs its own flows, and the messages between them are posted inputs with reply credits, or core effects. This guide says how to add one. "Cross-machine calls" names the same thing; this guide doesn't say "workflow".

Status: draft for cut 1 of `Notes/plans/2026-12-21-adapter-keeper-conversations.md` (#546, #1335). The authority rules and the boundary check come from `Notes/plans/2026-12-22-authority-map-cut1.md`, whose authority map shows today's writers and deciders. They are guidance: no lint or registry checks them yet (the maintainer, #546 comment 7904675816; enforcement is #1734). The `TODO(cut 1)` placeholders are filled with the reference implementation's `path:line` when the disconnect's keeper leave lands on the keeper's posted-input intake. The conversation DSL is #1734, out of this guide's scope.

## The rule

Two machines change each other only in one of two ways (the maintainer, 2026-12-21, on #546; `handler-principles.md` rule 7; `cross-actor-turn-principles.md` rule 9):

- **(a) A posted input with a reply credit.** The sender's commit step owes a command that posts a request into the receiver's mailbox, with a credit for the reply. The receiver decides in its own turn, and its reply comes back to the sender as an input.
- **(b) A core effect.** `Turn.request` or `Turn.run`: keyed, cancellable and recorded, with its outcome as an input.

What a conversation never has:
- a host Task that awaits another machine's method;
- a host object or closure that crosses into the other machine (a shared flag, a callback);
- an `interimAct`.

The adapter's lint (cut 1) refuses a `Task { }` in the adapter that awaits a keeper port or `KeeperOwner` method, directly or through one helper. Today's sites are a frozen list that only shrinks. Other machines join the lint in stage 5.

## Who decides: authority

A conversation moves a **fact** from the machine that observes it to the machine that decides, and a **decision** back to the machine that executes it. Before the table, settle who decides. The rules:

1. **One writer per fact.** Every piece of state has one machine that writes it, in its own turns. Other machines may hold a copy, but only as something the writer posted (a notice, a reply), never as a second writer. A lock-shared object that two machines write (a flag, a closure, a mark) has no writer, so it breaks this rule even when its lock makes each write safe.
2. **The decision goes to the machine that holds its information.** If a decision needs facts from two machines, move the facts up to the machine that owns the invariant the decision protects. Don't split the decision.
3. **An invariant lives inside one machine.** Every state that an invariant spans has the same single writer. An invariant that spans two machines can hold only eventually, through a conversation, and the table must say what each side sees meanwhile.
4. **Connection-level stays in the adapter; land-level goes to the keeper.** A fact about one socket or session (its connection generation, its frames, its handshake, its lag) is the adapter's. A fact about the land's membership or lifecycle (who is a member, under which entry generation, whether a join is admitted, voided or taken over, whether the land is ending) is the keeper's. The adapter reports such facts and executes the keeper's decisions: it sends the frames, closes the socket and frees its lanes. It never decides them itself (the maintainer, #546 comment 7904445023: the keeper becomes the sole owner of membership decisions in cut 1).
5. **No client-side lock in place of the receiver's mailbox.** A lane that exists only to order one machine's calls into another (today's adapter `.membership` lane) stands in for the receiver's serial mailbox. Post the facts instead, and the receiver's mailbox orders them.

### The boundary check

Run these five steps for a new piece of state, a new decision, or a review finding about one:

1. **Name the fact, and its level.** Is it about one connection, or about the land? A land-level fact belongs to the keeper (rule 4).
2. **Who observes it first?** That machine reports it as an input to the owner. It doesn't act on it, except for its own connection-level part.
3. **Who holds the information the decision needs?** That machine decides (rule 2). If no single machine holds all of it, the design is missing a fact that has to move, not a second decider.
4. **Which invariant does it take part in?** List the states the invariant spans. If any of them has another writer, or lives in another machine, the invariant is split: fix the ownership before the code (rules 1 and 3).
5. **How does the result travel back?** As a reply through a credit, or a notice, and the other side executes it. Never as a shared object, a closure, a flag, or an awaited return from another machine's method (the rule above).

If step 3 or 4 finds two machines, stop and raise it: it is a design question for the conversation's plan, not something a worker or a lock fixes.

## Roles

- The **issuer** reserves the reply credit; the reply lands in its mailbox.
- The **replier** takes the request, decides in its own flow, and owes the post.

The conversation's message types (the request and the reply) are the **contract**. They live where both sides see them: `SwiftStateTree` or lower. There is one reply enum per directed machine pair, and it has a terminal case for a replier that ends without deciding.

## The conversation table

Every conversation is written down as a table before code. One row per message, and one cell per state the receiver can be in when it arrives:

| Step | From → to | Input | Authority | Receiver's possible states | Handling | Correlation | Cancel / teardown |
|---|---|---|---|---|---|---|---|
| 1 | issuer → replier | the request, with its token: a fact, or a request for a decision | who decides what this message asks, and the boundary check's answer that puts it there | every state the replier can be in when the mail is taken, including "ended before taking it" | what the replier's step does in each | the token, and the ticket in the request | what ends the conversation early, and which reply that gives |
| 2 | replier → issuer | the reply: the decision | none — the issuer executes it; it never decides it again | the issuer's ticket current / superseded / ended | act only while the ticket is current; otherwise drop and count | the ticket | an ended core still steps its mail (Review's probe on the real core, 2026-12-22): a reply that lands after the issuer ended is stepped, finds no current ticket, and is dropped and counted |

The **Authority** cell names the deciding machine and the rule that puts the decision there (the boundary check's steps 1 to 4). A reply's cell says the issuer only executes it. An empty cell is a finding, as in `cross-actor-turn-principles.md`'s ownership table.

Under the table, one **invariant** for the conversation: exactly one reply per request; the issuer acts on a reply only while its ticket is current; neither side awaits the other.

The reference table is the disconnect's keeper leave (the plan's §4.1). `TODO(cut 1)`: link the merged table.

## How to add a conversation

Each step cites the reference implementation, the disconnect's keeper leave (`TODO(cut 1)` marks where its `path:line` goes).

### 1. The contract

Declare the request and the reply in the lowest module both machines import. Give the reply a terminal case (`replierEnded(reason)`). If the pair already has a reply enum, add a case to it rather than a second enum: the issuer's `Mail` wraps one reply type. `TODO(cut 1)`.

### 2. The replier: the request input and its flow

- Add the request as a mail kind of the replier's `Mail`.
- The mail consumer begins the replier's flow with no caller, the way `takeoverLeave` does (`Sources/SwiftStateTree/Runtime/KeeperLeaveFlow.swift`: `caller: nil` in the flow begin). The instance holds only the request's plain token.
- Preconditions (the replier is initializing; a hold for tests) are the flow's gate, not a host wait before the input.
- The instance's last step owes `.reply(token, reply)`. The host runs it after the step's final check (rule 6), looks up the credit by its token, and posts.
- A callerless instance with a token answers it with its own outcome when it ends without its commit's reply (#1746 §6.2, the maintainer: a flow answers a caller, a conversation or nobody): a done exit with its value; an exit body's answer (`onDrain`, `onFailure`, `flowEnd(where:)`'s drain exit) with its refusal or failure and the reason. Only the engine's own exits, which run no exit body (a framework exit), owe `.reply(token, terminal)`.
- Whoever has somebody to answer may wait: a conversation's instance waits at a gate on the one barrier, as a waiter the engine mints at its begin, in the barrier's order with callers. A definition that replies through its host hands the conversation's answer to its host (`FlowHandoff.target`, a `ReplyTarget`), which then owes it.

`TODO(cut 1)`.

### 3. The issuer: the owed command

- **The token** (#1767): the issuer's model counts it in the step that decides the request (one counter, only up), and writes it into its record and into the owed command. The command's host reserves the credit for it (`reserveReply(for:)`, `reserveGuaranteedReply(for:)`), registers, and posts. The mailbox refuses a token still outstanding; that a token is never used again after its reply is the model's promise.
- **A request that can't be refused** (a fact: a session ended): guaranteed mail with a guaranteed reply credit (`reserveGuaranteedReply(for:)`), never nil, so the step above is the whole of it.
- **A request the receiver may refuse**, where the reservation can be nil (the reply-credit limit is reached): no adopter yet. Its first adopter decides how a nil reservation comes back to the model, which then decides again with a new token, and never drops the reply later.
- The commit step owes the command. Its host registers the credit in the replier's credit table (a synchronous port call) **before** it posts the request, so a request the replier takes never lacks its credit. No await between the decision and the post.

`TODO(cut 1)`.

### 4. The issuer: the reply input

The reply arrives as mail, converted through the issuer `Mail`'s `init(reply:for:)`, which also gets the request's token (#1767). Its step checks the ticket against the current model and acts only while it is current. A late reply (the ticket superseded, or the issuer's land ended) is dropped and counted. `TODO(cut 1)`.

### 5. Settle and terminal paths

- **The issuer's settle** sees the conversation by its credit's state:
  - in transit (busy);
  - accepted by the replier's step (exempt: the replier's settle covers it, including a request held for a tick);
  - replied (busy until the issuer takes the reply).
- **Terminal paths**, by tier:
  1. the engine's own exits (a framework exit, which runs no exit body) owe `.reply(token, terminal)`; every other exit owes the flow's own answer (#1746 §6.2);
  2. the replier host's teardown posts the terminal reply for every credit left in its table (a fail-stop, a failed final check, a core that ends with the request unread);
  3. a credit released unspent by `deinit` posts it too, and asserts in DEBUG: a test that reaches it is a bug.

### 6. Tests

- One row per cell of the table's "receiver's possible states", including the replier ending before it takes the request.
- The invariant's rows: one reply per request, including a teardown between the post and the reply, and a late reply that changes nothing.
- The settle's rows: transit busy, accepted exempt (a tick-held request settles until its tick), replied busy until the take.
- A mutant per guard: drop the ticket check, post twice, drop a terminal owe.

## Prior art

### Authority

The rules in "Who decides" follow these sources:
- **Single writer.** Martin Thompson, "Single Writer Principle" ([Mechanical Sympathy, 2011](https://mechanical-sympathy.blogspot.com/2011/09/single-writer-principle.html)): for any item of data or resource, "that item of data should be owned by a single execution context for all mutations", and "It is OK if multiple threads, or other execution contexts, read the same data." Our machines are the execution contexts, and a turn is the only place a mutation happens. A copy is a read.
- **The decision goes to the information.** GRASP's Information Expert. Wikipedia's wording ([GRASP (object-oriented design)](https://en.wikipedia.org/wiki/GRASP_(object-oriented_design))): "Assign responsibility to the class that has the information needed to fulfill it." This is Wikipedia's wording, not a quotation of Larman.
- **Invariants inside one boundary.** Vaughn Vernon, "Effective Aggregate Design" ([Part I](https://www.dddcommunity.org/wp-content/uploads/files/pdf_articles/Vernon_2011_1.pdf), rule "Model True Invariants In Consistency Boundaries"): "The consistency boundary logically asserts that everything inside adheres to a specific set of business invariant rules no matter what operations are performed." [Part II](https://www.dddcommunity.org/wp-content/uploads/files/pdf_articles/Vernon_2011_2.pdf), rule "Use Eventual Consistency Outside the Boundary", quotes Evans (DDD p128): "Any rule that spans AGGREGATES will not be expected to be up-to-date at all times." A land's membership is one such boundary, and the keeper owns it. A rule across the adapter and the keeper holds only eventually, through a conversation.
- **The adapter adapts; it doesn't decide.** Alistair Cockburn, "Hexagonal Architecture" ([alistair.cockburn.us](https://alistair.cockburn.us/hexagonal-architecture/)): "the application communicates over ports to external agencies", and "For each external device there is an adapter that converts the API definition to the signals needed by that device". Our transport adapter is that adapter for the land: it converts the keeper's decisions into frames and closes, and converts socket events into facts.

### Conversations

Our conversation kinds follow established actor-system patterns. The sources below are primary documentation.

**Akka Typed, "Interaction Patterns"** ([doc.akka.io: interaction-patterns](https://doc.akka.io/libraries/akka-core/current/typed/interaction-patterns.html)).
- [Request-Response](https://doc.akka.io/libraries/akka-core/current/typed/interaction-patterns.html#request-response): "the recipient of responses has to be encoded as a field in the message itself" (`replyTo: ActorRef[Response]`). Our reply credit is the `replyTo`: the request carries where the reply goes, typed by the reply.
- [Fire and Forget](https://doc.akka.io/libraries/akka-core/current/typed/interaction-patterns.html#fire-and-forget) (tell): our notices, such as the keeper's entry notices, which expect no reply.
- [Request-Response with ask between two actors](https://doc.akka.io/libraries/akka-core/current/typed/interaction-patterns.html#request-response-with-ask-between-two-actors): the requester always gets an outcome; with no reply, "the ask is failed with a TimeoutException" (the page's example). Our terminal reply plays that role, without a timer.
- [Adapted Response](https://doc.akka.io/libraries/akka-core/current/typed/interaction-patterns.html#adapted-response): the issuer's `Mail` wrapping the contract's reply (`init(reply:for:)`).
- [Per session child Actor](https://doc.akka.io/libraries/akka-core/current/typed/interaction-patterns.html#per-session-child-actor): one flow instance per conversation on the replier.

**Erlang/OTP `gen_server` and monitors.**
- [`gen_server:call/3`](https://www.erlang.org/doc/apps/stdlib/gen_server.html#call/3) ("Call a server: send request and wait for response") and [`cast/2`](https://www.erlang.org/doc/apps/stdlib/gen_server.html#cast/2) ("Cast a request to a server"): our request-reply and our notices. A call ends even when the server doesn't answer: it "may exit the calling process with an exit term", including when "the server process exited during the call". Our rule is the same guarantee: one reply per request, a terminal one if the replier ends.
- [`erlang:monitor/2`](https://www.erlang.org/doc/apps/erts/erlang.html#monitor/2): "Monitors are fired when the monitored process or port terminates, does not exist at the moment of creation", and then "a `'DOWN'` message is sent". The terminal reply posted by the replier's teardown (tier 2) is our `DOWN`: the issuer learns that the replier ended, as an input.

Our difference from both: the issuer never blocks waiting. It commits, and the reply is a later input to a later step.

**The counter-examples: why no Task awaits another machine.**
- **Orleans request scheduling** ([learn.microsoft.com: request scheduling](https://learn.microsoft.com/en-us/dotnet/orleans/grains/request-scheduling)). By default, "while *A* awaits the call to *B*, it can't process any incoming requests", so grains that call each other in a cycle "might *deadlock* while waiting for those calls to complete". With reentrancy, "a reentrant activation might start processing another request while a previous request hasn't finished", and "incorrect use can lead to race conditions, state corruption, or subtle bugs".
- **Swift actor reentrancy** ([SE-0306, Actor reentrancy](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0306-actors.md#actor-reentrancy)): "reentrancy allows other work to execute on the actor before the original actor-isolated function resumes", so "actor-isolated state can change across an `await`".

A host Task that awaits another machine gets one of these two failures. Without interleaving, the awaiting side is blocked, and a cycle deadlocks. With interleaving, the awaiting side's decision is stale when it resumes. A conversation has neither: each side decides in a step that doesn't wait, and the answer is a new input.

| Our kind | Closest pattern |
|---|---|
| Request-reply (a posted input with a reply credit) | Akka request-response with `replyTo`; OTP `call` |
| Fire-and-forget notice (entry notices, the void wake) | Akka tell; OTP `cast` |
| Cancel by identity (a request ended by its token) | A cancel message keyed by the request's identity; the requester still gets its one reply (Akka's ask failure, OTP's exit) |
| Terminal reply on the replier's end | OTP monitor `DOWN` |
