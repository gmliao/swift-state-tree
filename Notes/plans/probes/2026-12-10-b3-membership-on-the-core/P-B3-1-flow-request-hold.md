# P-B3-1: can a flow hold a turn key across its links?

**Question.** B3's chains are flows: join is keeper join → entry read → transport registration → join-sync request. Each operation must keep its session's (or player's) later membership inputs waiting until the chain ends. The B3 outline calls this "the hold passes between links through each completion step". Can a #954 flow do that on main today?

**Method.** Read-only. `P-B3-1-flow-request-hold.sh` greps the core's request forms, the flow engine's one request call, the parking path, and `acquires:`. Output is in `.out`.

**Answer: no, not today.**
- The core has a holding request: `Turn.request(_:for:holding:)`, Turn.swift:151.
- The flow engine files every link's request with the plain form: Flow.swift:2043 passes `deadline:` and no `holding:`. So a flow's request holds no key.
- A normal input parks only behind a key the runtime holds (`held[key]`) or has inputs parked on (Runtime.swift:415–418). Nothing a flow does today puts a membership key in `held`.
- `acquires:` doesn't fill the gap. It is a name the host records in its own model and releases itself (`flowReleaseAcquired`, Flow.swift:883). It parks no input.
- When an input does park, the refusal check is `parkedCount >= queueLimit` (TurnActor.swift:430): one count for the whole land, as P3 in the B2 plan found.

**What B3 needs, one of:**
- (a) an engine change: a link's request takes a `Hold` (per-session or per-player key), and the engine passes the hold to the next link's request in the completion step;
- (b) a host workaround: inputs for a session wait on a key that the host's own request holds. This means a second request beside the flow's, and the flow engine doesn't know about it.

The plan's question Q1 recommends (a).
