[English](land-dsl.md) | [中文版](land-dsl.zh-TW.md)

# Land DSL

Land is the smallest runnable unit of server logic, responsible for defining join rules, behavior rules, and lifecycle.
`Land(...)` collects DSL nodes and generates `LandDefinition<State>`, executed by Runtime.

## Design Notes

- Land DSL only describes behavior, doesn't expose Transport details
- Handlers are synchronous; emit outputs via `ctx.emitEvent(...)` / `ctx.requestSync*()` and keep async I/O out-of-band (e.g., via Resolver).
- Event type registration (Client/ServerEvents) used for schema and validation
- Handler closures don't name their types: the state type comes from `Land(_:using:)`, and each input type from the `.self` argument of its handler

## Basic Structure

```swift
Land("demo", using: GameState.self) {
    AccessControl { ... }
    ClientEvents { ... }
    ServerEvents { ... }
    Rules { ... }
    Lifetime { ... }
}
```

## AccessControl

Controls room visibility and player limit:

- `AllowPublic(true|false)`
- `MaxPlayers(Int)`
- `UnverifiedTakeover(true|false)`, off by default

### Who may take over a joined player

A join names a player. When that player is already in the land, the join is a takeover: the old session is removed and the new one takes its place.

A session is verified when the server vouches for the player it names: the connection was authenticated, or server code made the join with `LandKeeper.join(playerID:)`. `PlayerSession.isVerified` holds this.

- A verified session takes over. Example: a signed-in player opens the game on a second device, and the first device is disconnected.
- A session that isn't verified is refused with `JoinError.alreadyJoined` (`JOIN_ALREADY_JOINED` on the wire). The player in the land stays. Without this rule, any client that knows a player's ID could push that player out.
- While a join for a player has passed its `CanJoin` check and is still on its way in, an unverified join for the same player is refused the same way. The join that passed `CanJoin` first keeps its place.

`UnverifiedTakeover(true)` turns both refusals off: a join by name takes over, and the newest join wins. Use it where the clients are trusted, such as behind a gateway that authenticates them, in a demo, or in a test.

Limit: a client with no authentication that reconnects by name can be refused with `JOIN_ALREADY_JOINED` until the server has seen its old connection close. After a connection that dropped without closing, that can take up to about 50 seconds (the keepalive's ping interval plus its pong timeout). The client retries, or the land turns `UnverifiedTakeover` on.

When reconnecting by name, each `JOIN_ALREADY_JOINED` refusal counts against the connection's refused-frame budget (`HANDSHAKE_REFUSED_FRAME_BUDGET`, 8 by default). The count never decreases during the connection's lifetime. A refused join can still succeed on the same connection once the old session leaves. With the default budget, retry on a new connection after eight counted refusals. The server closes the connection if the count exceeds the budget. A refusal because the land is shutting down does not count.

### What a takeover looks like

A takeover runs in a fixed order:

1. The old session is removed, and its connection is closed with the code 4017 (`superseded`). From here on the old session receives no further update and no event. An event that `OnLeave` sends to the leaving player isn't delivered to the old connection; the close code is what its client gets.
2. The old session's `OnLeave` runs: its resolvers first, then its handler's write.
3. The new session's join goes on: its `OnJoin` resolvers start only after step 2's write, so they read what `OnLeave` saved.
4. The new session's `OnJoin` runs.

The new session's `CanJoin` runs after steps 1 and 2. When it refuses, the player is left with no session, and the old session's `OnLeave` has already run. To stop a second device from taking over a running session, refuse it before the join reaches the land (in authentication or in the router), not in `CanJoin`.

On a land with a `Tick`, step 2's write and step 4's write happen in different ticks. A sync that runs between the two shows the other players a leave and then a join. Example: on a scoreboard that lists the players in the land, the player's row disappears in one update and comes back in a later one. Limit: the two updates are not promised to arrive apart. When `Sync(every:)` is slower than the tick, or a slow client's frames are merged, a player sees one update with the net change.

The same order holds without a takeover. A player who leaves and joins again before that leave's `OnLeave` has applied (a reconnect within one tick) waits for it: the `OnLeave` applies in one tick and the new `OnJoin` in the next. The other players see a leave and then a join here too.

While a join waits in step 3 for the tick that applies step 2's write, the land's other joins, leaves and disconnects don't wait behind it. Another player's join commits at the land's next tick, as any join on a land with a `Tick` does, and a joined player's disconnect runs its leave. Only a later join of the same player waits: behind the leave, then for its own tick.

A land that wants to keep a player's data across a takeover has two ways:

- Don't delete it in `OnLeave`. Keep the data under the player's ID and mark the player as away; `OnJoin` finds it there.
- Save it in `OnLeave` or its resolvers and load it in `OnJoin`'s resolver. Step 3 guarantees the load runs after the handler's write to the land's state and after the work `OnLeave`'s resolvers finished. A save that the handler only starts, and that finishes later, isn't ordered by step 3.

Limit: step 1 doesn't wait for the new join to succeed. If the new join fails afterwards (for example its `OnJoin` resolver throws), the old session stays closed and step 2 still happens, so the player is out of the land until a client joins again. If `OnLeave`'s own resolver fails, its handler's write is dropped: the player is out of the land, and what the handler would have changed stays as it was.

## ClientEvents / ServerEvents

Register event types (used by schema/validation/tools):

```swift
ClientEvents {
    Register(ClickCookieEvent.self)
}

ServerEvents {
    Register(PongEvent.self)
}
```

A land registers each client event it handles, and handles each client event it registers. Registration refuses a land whose two lists disagree: an event registered with no `HandleEvent`, or an event handled with no `Register`. The error, `LandRegistrationError.clientEventMismatches`, names each such event and the side it's missing. A keeper built without registration refuses the land when it initializes.

Server events are notifications; the synced state is the source of truth. A session that is still joining gets the targeted events sent to it right after its firstSync, in emission order, and their effects are already in that firstSync (see [Transport](../transport/README.md#join-and-session-flow)).

## Rules

Rules block defines Join/Leave and Action/Event behavior:

- `CanJoin`: Validation before joining, returns `JoinDecision`
- `OnJoin` / `OnLeave`: Processing after joining or leaving
- `HandleAction`: Handle Action (returns the action's declared `Response`)
- `HandleEvent`: Handle Client Event (no response)

Handler bodies don't throw; an input that can be refused uses `validate` and `apply` ([Two-Phase Handlers](#two-phase-handlers)).

```swift
Rules {
    CanJoin { state, session, ctx in
        .allow
    }

    OnJoin { state, ctx in
        // mutate state
    }

    HandleAction(JoinAction.self) { state, action, ctx in
        return JoinResponse(status: "ok")
    }

    HandleEvent(ClickCookieEvent.self) { state, event, ctx in
        // mutate state
    }
}
```

### Two-Phase Handlers

Input handlers can't throw after they write (#586). The single-closure `HandleAction`, `HandleEvent`, `HandleServerInput`, `OnJoin` and `OnLeave` take bodies that don't throw. An input that can be refused is declared in two stages, `validate` and `apply`. The entry's call starts a chain, and the method `.validate` takes both stages as trailing closures:

```swift
HandleAction(BuyAction.self).validate { state, action, ctx -> Verdict<BuyPlan> in
    guard let item = state.shop[action.itemID] else { return .refuse(ShopError.notFound) }
    guard (state.players[ctx.playerID]?.gold ?? 0) >= item.price else { return .refuse(ShopError.noGold) }
    return .accept(BuyPlan(item: item))
} apply: { state, action, plan, ctx in
    state.players[ctx.playerID]?.gold -= plan.item.price
    state.players[ctx.playerID]?.items.append(plan.item)
    return BuyResponse(ok: true)
}
```

`validate` returns a `Verdict`, its decision. `.accept(plan)` lets the input happen: `apply` runs with the plan. `.refuse(error)` refuses the input, and nothing is written.

| Stage | When | Does | Can't |
|---|---|---|---|
| `prepare` | sync, in the turn that admits the input | reads the state (a constant), the input and the context; returns the resolvers to run | write the state, throw |
| resolve | async, outside the turn, after `prepare` | runs the resolvers: loads data (a database, a remote call, a clock); their outputs are recorded | touch the state |
| `validate` | sync, in the turn | reads the state (a constant), the input, the outputs and the context; returns `.accept(plan)` or `.refuse(error)` | write the state, emit, request a sync, throw |
| `apply` | sync, in the same turn, right after `validate` | writes the state, emits events, returns the response | throw |

- The method is named after the first stage present: `.validate { } apply: { }`, `.prepare { } apply: { }` or `.prepare { } validate: { } apply: { }`. A stage left out takes the default: with no `prepare`, nothing is resolved; with no `validate`, the input is accepted with no plan.
- With nothing to pass, `validate` returns `Verdict<Void>` and accepts with `.accept`; `apply` then takes `(inout State, Action, LandContext)`.
- Swift infers a closure's result type from its statements in order. A `validate` whose first return is `.refuse` must name its type, as above: `{ state, action, ctx -> Verdict<BuyPlan> in … }`.
- A `validate` that calls throwing code wraps it in `Verdict { … }`. A throw inside becomes `.refuse(error)`, and the value it returns becomes `.accept(value)`.
- `HandleEvent(E.self).validate { } apply: { }` and `HandleServerInput(I.self).validate { } apply: { }` take the same forms; their `apply` returns `Void`. An event has no `prepare` stage: events are notifications, and work that needs a resolver uses an action.
- With `.prepare`, the later stages get the outputs after the action: `validate: { state, action, outputs, ctx in … }`, `apply: { state, action, outputs, plan, ctx in … }` ([Resolver](#resolver)).
- The framework never awaits between `validate` and `apply`: they run back to back in one turn. `validate` borrows the state: no copy is made. So what it checked still holds when `apply` writes.
- A refusal fails that input alone, with nothing written and nothing emitted. The action's caller gets the error (`ACTION_HANDLER_ERROR`; on a tick land the caller already got its ACK at intake), an event's error goes to the client as an error payload (only on a tickless land, where the event waits for its input turn; on a tick land the event is applied in the next tick, so there the refusal is only logged), and a server input's is logged ([Runtime: Inputs and Turns](runtime.md#inputs-and-turns)).
- An action body and `apply` return the action's declared `Response` (#561). Returning another type doesn't compile.

#### ValidateContext

`validate` gets a `ValidateContext`, not a `LandContext`:

- **Available:** `landID`, `playerID`, `clientID`, `sessionID`, `deviceID`, `isGuest`, `metadata`, `tickId`, `logger`, and `services`, restricted to `PureLandService` types.
- **Not available:** `emitEvent`, `requestSyncNow()` / `requestSyncBroadcastOnly()`, server inputs, random numbers, scheduling.

`PureLandService` is a marker protocol and a contract the compiler can't check: the service only reads, and answers the same for the same inputs, because replay runs `validate` again. Data that isn't deterministic (a clock, a remote call, a random source) belongs in a resolver, whose output is recorded. A service registered under an existential type (`register(x, as: (any P).self)`) can't be fetched through the marker; register it under its concrete type.

The markers are a typed guard, not a sandbox: a handler can't name another service, but `Mirror(reflecting: ctx.services)` still shows the bag the context holds. A `ResolverContext` built in a handler takes the services you pass it (`init(landContext:currentState:services:)`), so it reaches only a bag the handler built itself. On a replaying keeper, the resolvers that still run (an observer's `CanJoin` resolvers) lose the sink-only services too; a service with both markers stays.

#### One Handler per Type

A land declares one `HandleAction` per action type, one `HandleEvent` per client-event type and one `HandleServerInput` per server-input type. A second declaration is refused at registration with `LandRegistrationError.duplicateHandlers`, which names the type and the `fileID:line` of both declarations. A keeper built without registration refuses it at initialization too. Inputs are dispatched by name, so two distinct types that share a name are refused the same way (#599): two action types whose names, last components or schema names meet (`Ping` and `PingAction`, or `A.Move` and `B.Move`), two server-input types with one name, and two registered client- or server-event types with one event name (`Hit` and `HitEvent`).

#### What the Compiler Can't Stop

- A `validate` that isn't deterministic: one that reads global mutable state or a clock, or calls a service that conforms to `PureLandService` but doesn't keep its contract. Replay runs `validate` again and can decide differently.
- A write through a class reference held in the state. State can't hold classes: a state field's value is `PlainData`, checked at compile time (#464, [Sync](sync.md#synced-state-is-made-of-value-types)).
- Side effects in `validate`, such as logging: replay repeats them.

A test can catch the first kind, and a handler that isn't deterministic: [Testing Handlers for Determinism](reevaluation.md#testing-handlers-for-determinism).

### Join Checks

`OnJoin` can't fail: whether a player may join is `CanJoin`'s decision. `CanJoin` runs in the turn that applies the join, after the join's resolvers, and `OnJoin` runs in that same turn. So a `CanJoin` check reads the state the join applies to. For example, two players race for the last seat, which `CanJoin` checks and `OnJoin` takes: one joins, and the other is refused. `MaxPlayers` is checked when the player is inserted, counting the joiners still pending. `OnLeave` can't fail either: a leave always happens.

`CanJoin`'s events and sync requests are dropped: an event it emits and a sync request it makes have no effect. It only decides the join, and replay doesn't run it again, so nothing it sent could be checked. Emit from `OnJoin` instead.

### Actions that must apply at most once

The transport delivers an action at most once and doesn't deduplicate resends (see the SDK's [delivery semantics](../sdk/README.md#delivery-semantics-at-most-once)):
- **The outcome after a close is unknown.** A pending action rejected with `ConnectionClosedError` may or may not have been applied.
- **The SDK doesn't resend.** A resend is the app's choice, and the server applies it as a new request.
- **After a rejoin, use the firstSync state** to see whether an action took effect.
- **On a tick land, the response is an ACK: "queued", not "applied".** The handler runs in a later tick, and its return value doesn't reach the client. Read the result from state.

For an action that must not apply twice, a purchase for example, deduplicate in land state:
- the client puts an ID in the payload, chosen once per operation and sent again unchanged if it resends;
- the handler records the IDs it has applied in the state and ignores one it has seen.

In state, the check is part of the land's deterministic turn, so recordings, replay and reevaluation reproduce it. A table kept outside the state wouldn't be visible to them. The app bounds the history: a resend older than the bound applies again.

```swift
@StateNodeBuilder
struct ShopState: StateNodeProtocol {
    @Sync(.perPlayerSlice())
    var coins: [PlayerID: Int] = [:]

    /// Purchase IDs this land has applied, per player, newest last. Server-only: clients
    /// don't need it. Bounded by the app (see `maxAppliedPurchases`).
    @Sync(.serverOnly)
    var appliedPurchases: [PlayerID: [String]] = [:]

    init() {}
}

@Payload
struct BuyItemAction: ActionPayload {
    typealias Response = BuyItemResponse

    /// Chosen by the client once per purchase, and sent again unchanged if it resends.
    let purchaseID: String
    let itemID: String
    let price: Int
}

@Payload
struct BuyItemResponse: ResponsePayload {
    let applied: Bool
    let coins: Int
}

/// How many purchase IDs a player's history keeps; a resend older than that applies again.
let maxAppliedPurchases = 64

// In the land's Rules:
HandleAction(BuyItemAction.self) { state, action, ctx in
    let player = ctx.playerID
    let coins = state.coins[player] ?? 0
    var applied = state.appliedPurchases[player] ?? []
    // Already applied: change nothing.
    guard !applied.contains(action.purchaseID) else {
        return BuyItemResponse(applied: false, coins: coins)
    }
    guard coins >= action.price else {
        return BuyItemResponse(applied: false, coins: coins)
    }
    state.coins[player] = coins - action.price
    applied.append(action.purchaseID)
    if applied.count > maxAppliedPurchases {
        applied.removeFirst(applied.count - maxAppliedPurchases)
    }
    state.appliedPurchases[player] = applied
    return BuyItemResponse(applied: true, coins: coins - action.price)
}
```

- `appliedPurchases` is `.serverOnly`: clients don't need it, and it costs nothing on the wire.
- The history is per player. Keep the bound well above how many such actions a player can send while a resend is still possible.
- On a tick land the client sees `BuyItemResponse` only as the ACK. It reads `coins` from state instead.
- The checks here don't refuse the action, they answer it (`applied: false`), so one body that can't throw is enough. An action that should fail with an error is refused by `validate` instead, which writes nothing ([Two-Phase Handlers](#two-phase-handlers)).

## Helpers and `@Land`

A land's rules are the game's rules: who can join, how inputs change the state, how time advances, which events exist. A helper is a function that returns part of them, such as `chatRules()`, the chat rules. Put the land's builder on it, with the land's state type, and return `LandRules` with the same types. Its closures infer their types as they do inside `Land(_:using:)`:

```swift
@LandDSL<GameState, NoServices>
func joinRules() -> LandRules<GameState, NoServices> {
    OnJoin { state, ctx in state.players[ctx.playerID] = 0 }
}

let land = Land("game", using: GameState.self) {
    joinRules()
    Rules { joinRules() }
}
```

`NoServices` is the services type of a land without services. Typealiases give a shorter spelling of the same helper: `typealias GameDSL = LandDSL<GameState, NoServices>` and `typealias GameRules = LandRules<GameState, NoServices>`, then `@GameDSL func joinRules() -> GameRules`.

A helper is spliced only into a land with its state type and services type. One built for another state, or for other services, doesn't compile where it's spliced. A helper for several lands is generic: over a protocol their states share, and over the services type, so lands with any services can use it:

```swift
protocol HasPlayers: StateNodeProtocol {
    var players: [PlayerID: Int] { get set }
}

@LandDSL<S, Svc>
func leaveRules<S: HasPlayers, Svc: Sendable>() -> LandRules<S, Svc> {
    OnLeave { state, ctx in state.players[ctx.playerID] = nil }
}

let game = Land("game", using: GameState.self) { leaveRules() }
let lobby = Land("lobby", using: LobbyState.self, services: LobbyServices.self) { leaveRules() }
```

A land declares some nodes once: `AccessControl`, `CanJoin`, `OnJoin`, `OnLeave`, and each setting in `Lifetime` (`Tick`, `StateSync`, `DestroyWhenEmpty`, `PersistSnapshot`, `OnInitialize`, `OnFinalize`, `AfterFinalize`). Two helpers in one land can declare the same one. The land is then refused at registration, and the error names both places. Two `Lifetime` blocks that set different things combine, and so do `AllowedClientEvents` lists and `ServerEvents` registrations.

`@Land` declares a land as a type. Its `body` is under the builder and returns `LandRules`, like a helper:

```swift
@Land(GameState.self)
struct GameLand {
    static var body: LandRules<GameState, NoServices> {
        Rules {
            OnJoin { state, ctx in state.players[ctx.playerID] = 0 }
        }
    }
}

let definition = GameLand.definition
```

`@Land(GameState.self)` makes a land without services. `@Land(GameState.self, services: AppServices.self)` makes one with services: its `definition` is a `TypedLand<GameState, AppServices>`, its `body` returns `LandRules<GameState, AppServices>`, and it is registered with `register(landType:land:services:…)` ([Resolver: Services](resolver.md#services)).

## LandContext

Handlers receive `LandContext`, containing:

- `landID`, `playerID`, `clientID`, `sessionID`, `deviceID`
- `metadata` (from join/JWT/guest)
- `services` (injected external services, restricted to marked types; below)
- `emitEvent(...)`, `requestSyncNow()`, `requestSyncBroadcastOnly()`

LandContext is request-scoped, avoid saving references.

### Which Services a Handler Can Fetch

A handler runs again on replay, so a service it calls must be safe to call again, or must not be called again. `ctx.services` fetches only services marked with one of two protocols:

- **`PureLandService`**: a service that only reads, and gives the same answer for the same inputs. Game configuration is one. Replay calls it again and gets the same answer.
- **`LandSinkService`**: a service a handler only writes to, such as a metrics counter or a stats recorder. Inside a handler's step its methods are synchronous and don't block: they enqueue, and the I/O runs elsewhere. Nothing they return reaches the state, and they never call back into the land. A replaying keeper drops sinks, so `ctx.services.get(Stats.self)` returns nil there, and `?.note()` does nothing: a sink's call is never repeated.

Never branch on whether a sink is present. `guard let stats = ctx.services.get(Stats.self) else { return }` returns early on replay only, so every write after it happens live and not on replay, and the two diverge. Call a sink through optional chaining (`?.note(…)`), and keep an `if let` body to the sink's own calls.

```swift
struct PriceCatalog: PureLandService { let price: Int }
final class Stats: LandSinkService, @unchecked Sendable { func note(_ value: Int) { ... } }

HandleAction(Buy.self) { state, action, ctx in
    let price = ctx.services.get(PriceCatalog.self)?.price ?? 1
    state.gold -= price
    ctx.services.get(Stats.self)?.note(price)
    return BuyResult(paid: price)
}
```

Fetching any other service doesn't compile: "'get' is unavailable: a handler can fetch only a PureLandService or a LandSinkService; read other services in a resolver". A clock, a database or a remote call belongs in a resolver, whose output is recorded ([Resolver](resolver.md)). The same holds in `AfterFinalize`: a save at shutdown is a sink.

A service is pure or a sink, never both. A handler's fetch of a type with both markers is ambiguous ("ambiguous use of 'get'"): split it into two services. `validate` reads a both-markers type as pure, and so does a generic constrained to one marker; replay keeps such a type, so its sink side would run again on replay.

A service registered under an existential type (`register(x, as: (any P).self)`) can't be fetched, because an existential doesn't conform to the marker it names. Register it under its concrete type.

## Resolver

`HandleAction`, `CanJoin`, `OnJoin`, `OnLeave`, `OnInitialize` and `OnFinalize` can declare resolvers. They run in parallel before the handler, and the handler gets their outputs as parameters:

```swift
HandleAction(AddToCartAction.self).prepare { _, action, _ in
    ProductInfo(productID: action.productID)
} apply: { state, action, product, ctx in
    ...
}
```

The `prepare` closure builds the resolver values from the State and the input, in the turn that admits the input. `HandleEvent` has no `prepare` stage: events are notifications, and work that needs a resolver uses an action. `CanJoin`, `OnJoin` and `OnLeave` name their resolver types with `resolvers:`. See [Resolver](resolver.md).

## Lifetime

- `Tick(every:)`: Game gameplay logic updates (can modify state)
- `StateSync(every:)`: State synchronization (read-only callback, will be called)
- `DestroyWhenEmpty(after:)`: Auto-close empty rooms. The timer starts when initialization completes. Each departure or refused join that leaves the land empty restarts the full delay. This delay also gives the first player time to join. Omit `DestroyWhenEmpty` for a land that should stay open. If the creating join stalls before it reaches the room, the server still collects the empty room when the delay expires.
  Wait for that request to receive `JOIN_DENIED` with the message "Land is shutting down, retry the join". You can then send a fresh join on the open connection. Reconnect first if it closed. The code `JOIN_DENIED` alone does not establish that a retry is safe.
- `PersistSnapshot(every:)`: Snapshot period
- `OnInitialize` / `OnFinalize` / `AfterFinalize`. Like the input handlers, none of them throws after it writes (#593):
  - `OnFinalize` and the `DestroyWhenEmpty(after:_:)` handler take bodies that don't throw. `OnFinalize().prepare { } apply: { }` adds resolvers; `OnFinalize` has no `validate` stage. The land is ending, so nothing would act on a refusal: a body that calls throwing code handles its errors itself.
  - `OnInitialize` takes a body that doesn't throw, or a chain, as an input does: `OnInitialize().validate { } apply: { }`, `.prepare { } apply: { }` or `.prepare { } validate: { } apply: { }` ([Two-Phase Handlers](#two-phase-handlers)). A `validate` that refuses fails the land's initialization, as a failing resolver does, with nothing written (see the example below).
  - A re-evaluation (replay) keeper runs none of the destroy handlers: the record holds no finalize event, so replay has nothing to check them against.
  - The `StateSync` callback's events and sync requests are dropped too: an event it emits and a sync request it makes have no effect. Replay doesn't run it again, so nothing it sent could be checked. `ctx.random` works.
  - The destroy handlers (`OnFinalize`, `AfterFinalize` and the `DestroyWhenEmpty(after:_:)` handler) have no outputs: an event they emit and a sync request they make are dropped. The land is ending, and no tick or sync runs again to send them. A server input they submit (`ctx.serverInputs.submit`) is refused as draining (`.refused(.draining)`). `ctx.random` works.
- `OnInitialize(onResolverFailure:)`, at the start of the chain: a throwing resolver fails the land's initialization by default (`.failLand`); `.continue` runs OnInitialize without the resolvers' outputs. See [Resolver deadline](resolver.md#deadline)

```swift
Lifetime {
    // Game logic updates (20Hz)
    Tick(every: .milliseconds(50)) { state, ctx in
        // Use ctx.tickId (Int64) for deterministic, replay-compatible logic
        if let tickId = ctx.tickId {
            let tickIntervalSeconds = 0.05  // 50ms = 0.05s
            let gameTime = Double(tickId) * tickIntervalSeconds
            state.position += state.velocity * tickIntervalSeconds
        }
    }
    
    // Network synchronization (10Hz)
    // Callback is read-only and will be called during sync - do NOT modify state
    StateSync(every: .milliseconds(100)) { state, ctx in
        // Read-only callback - will be called during sync
        // Use for logging, metrics, or other read-only operations
        // Network sync mechanism triggers network synchronization after callback
    }
    // If StateSync is not set, it auto-configures to match tick interval
}
```

**Note**: `Tick` is the only source of state mutations for replay functionality. `StateSync` only triggers state synchronization and does not modify state. The optional callback is read-only and will be called during sync operations for logging, metrics, or other read-only operations.

### An Initialization That Can Be Refused

A land may need data it can't start without: a room's configuration, loaded by a resolver. `validate` checks that the data is there and returns it as the plan. `apply` writes it.

```swift
Lifetime {
    OnInitialize(onResolverFailure: .continue).prepare { _, ctx in
        RoomConfig(roomID: ctx.landID)
    } validate: { _, roomConfig, _ -> Verdict<RoomConfigOutput> in
        guard let roomConfig else { return .refuse(RoomSetupError.noConfig) }
        return .accept(roomConfig)
    } apply: { state, _, config, _ in
        state.maxPlayers = config.maxPlayers
    }
}
```

With `.continue`, a resolver that throws leaves `roomConfig` `nil`, and `validate` refuses. A refusal fails the initialization, as `.failLand` does for the resolver: the land is torn down without its destroy handlers, and a join that was waiting gets the retryable `JOIN_DENIED`. A retried join creates a new land.
