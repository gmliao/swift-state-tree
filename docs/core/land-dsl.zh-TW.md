[English](land-dsl.md) | [中文版](land-dsl.zh-TW.md)

# Land DSL

Land 是伺服器邏輯的最小可運行單位，負責定義加入規則、行為規則與生命周期。
`Land(...)` 會收集 DSL 節點並產生 `LandDefinition<State>`，交由 Runtime 執行。

## 設計說明

- Land DSL 只描述行為，不暴露 Transport 細節
- handlers 以同步方式定義；輸出請用 `ctx.emitEvent(...)` / `ctx.requestSync*()`，非同步 I/O 請在 handler 之外處理（例如 Resolver）。
- 事件型別註冊（Client/ServerEvents）用於 schema 與驗證
- Handler closure 不必寫出型別：state 型別來自 `Land(_:using:)`，每個 input 型別來自它的 handler 的 `.self` 參數

## 基本結構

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

控制房間可見性與人數上限：

- `AllowPublic(true|false)`
- `MaxPlayers(Int)`
- `UnverifiedTakeover(true|false)`，預設關閉

### 誰可以接管已加入的玩家

一個 join 會指名一位玩家。這位玩家已經在 land 裡時，這個 join 就是接管：舊的 session 被移除，新的 session 取代它。

伺服器替 session 所指名的玩家作保時，這個 session 是已驗證的：連線通過了認證，或是伺服器程式碼用 `LandKeeper.join(playerID:)` 發起 join。`PlayerSession.isVerified` 記錄這件事。

- 已驗證的 session 可以接管。例：已登入的玩家在第二台裝置開啟遊戲，第一台裝置會被斷線。
- 未驗證的 session 會被以 `JoinError.alreadyJoined` 拒絕（線上的錯誤碼是 `JOIN_ALREADY_JOINED`）。land 裡的玩家保持不變。沒有這條規則時，任何知道玩家 ID 的 client 都能把那位玩家擠出去。
- 某位玩家已有一個 join 通過了 `CanJoin` 檢查、正在加入途中時，同一位玩家的未驗證 join 也會被同樣地拒絕。先通過 `CanJoin` 的那一個保有位置。

`UnverifiedTakeover(true)` 會關閉這兩項拒絕：指名的 join 可以接管，而且最新的 join 勝出。適用於 client 可信任的場合，例如前面有負責認證的 gateway、demo，或測試。

限制：沒有認證的 client 用同一個名字重連時，在伺服器看到舊連線關閉之前，可能被以 `JOIN_ALREADY_JOINED` 拒絕。連線沒有正常關閉就中斷時，這段時間最長約 50 秒（keepalive 的 ping 間隔加上 pong 逾時）。client 可以重試，或由 land 開啟 `UnverifiedTakeover`。

重新連線時，若舊連線仍占用玩家名稱，每次因 `JOIN_ALREADY_JOINED` 遭拒都會計入該連線的拒絕額度（`HANDSHAKE_REFUSED_FRAME_BUDGET`，預設 8 次）。連線存續期間，計數不會減少。即使加入曾遭拒，舊的 session 離開後，仍可在同一條連線上加入。使用預設額度時，計數達 8 次後，請改用新連線重試。超過額度時，伺服器會關閉連線。若伺服器因房間正在關閉而拒絕加入，則不計入額度。

### 接管的過程

接管依固定的順序進行：

1. 舊的 session 被移除，它的連線以代碼 4017（`superseded`）關閉。從這裡開始，舊的 session 不會再收到任何更新，也不會收到任何 event。`OnLeave` 送給離開玩家的 event 不會送到舊的連線；它的 client 收到的是關閉代碼。
2. 舊 session 的 `OnLeave` 執行：先是它的 resolver，再是 handler 的寫入。
3. 新 session 的 join 繼續：它的 `OnJoin` resolver 在第 2 步的寫入之後才開始，所以讀得到 `OnLeave` 存下的內容。
4. 新 session 的 `OnJoin` 執行。

新 session 的 `CanJoin` 在第 1、2 步之後執行。它拒絕時，這位玩家就沒有任何 session，而舊 session 的 `OnLeave` 已經執行過了。要阻止第二台裝置接管正在進行的 session，請在 join 抵達 land 之前拒絕它（在認證或 router），不要在 `CanJoin` 拒絕。

在有 `Tick` 的 land 上，第 2 步的寫入與第 4 步的寫入發生在不同的 tick。在兩者之間執行的 sync 會讓其他玩家看到先離開、再加入。例：列出 land 內玩家的計分板上，這位玩家的那一列會在一次更新中消失，在之後的一次更新中回來。限制：這兩次更新不保證分開送達。當 `Sync(every:)` 比 tick 慢，或較慢的 client 的 frame 被合併時，玩家看到的是一次更新，內容是兩者相抵後的變化。

沒有接管時，順序也相同。玩家離開後，在那次離開的 `OnLeave` 套用之前再次加入（在一個 tick 之內重新連線），新的 join 會等它：`OnLeave` 在一個 tick 套用，新的 `OnJoin` 在下一個 tick 套用。其他玩家在這裡看到的同樣是先離開、再加入。

join 在第 3 步等待套用第 2 步寫入的那個 tick 時，這個 land 其他的 join、leave 與斷線不會排在它後面等。其他玩家的 join 在 land 的下一個 tick 提交，和有 `Tick` 的 land 上任何 join 一樣；已加入玩家的斷線會執行它的 leave。只有同一位玩家之後的 join 要等：先等那次 leave，再等它自己的 tick。

想在接管前後保留玩家資料的 land 有兩種做法：

- 不在 `OnLeave` 裡刪除。把資料留在玩家 ID 之下，並把玩家標記為離開；`OnJoin` 會在那裡找到它。
- 在 `OnLeave` 或它的 resolver 裡儲存，在 `OnJoin` 的 resolver 裡載入。第 3 步保證載入在 handler 對 land 狀態的寫入之後、也在 `OnLeave` 的 resolver 做完的工作之後執行。handler 只是啟動、之後才完成的儲存，不在第 3 步保證的順序之內。

限制：第 1 步不會等新的 join 成功。如果新的 join 之後失敗（例如它的 `OnJoin` resolver 丟出錯誤），舊的 session 仍然是關閉的，第 2 步也照樣發生，所以這位玩家不在 land 裡，直到有 client 再次加入。如果 `OnLeave` 自己的 resolver 失敗，它的 handler 的寫入會被丟棄：這位玩家不在 land 裡，而 handler 原本會改動的內容維持原樣。

## ClientEvents / ServerEvents

註冊事件型別（schema/驗證/工具會用到）：

```swift
ClientEvents {
    Register(ClickCookieEvent.self)
}

ServerEvents {
    Register(PongEvent.self)
}
```

land 處理的每個 client event 都要註冊，註冊的每個 client event 都要處理。兩份清單不一致的 land 會在註冊時被拒絕：註冊了卻沒有 `HandleEvent` 的 event，或處理了卻沒有 `Register` 的 event。錯誤 `LandRegistrationError.clientEventMismatches` 會列出每個這樣的 event 與它缺少的那一邊。沒經過註冊就建立的 keeper，會在初始化時拒絕這個 land。

server event 是通知，同步的狀態才是真實來源。仍在加入中的 session，會在它的 firstSync 之後依送出順序收到送給它的 targeted event，而這些 event 的效果已經包含在該 firstSync 裡（見 [Transport](../transport/README.zh-TW.md#join-與-session-流程)）。

## Rules

規則區塊定義 Join/Leave 與 Action/Event 行為：

- `CanJoin`：加入前驗證，回傳 `JoinDecision`
- `OnJoin` / `OnLeave`：加入或離開後處理
- `HandleAction`：處理 Action（回傳 action 宣告的 `Response`）
- `HandleEvent`：處理 Client Event（無回應）

Handler body 不會拋出錯誤；可被拒絕的 input 使用 `validate` 與 `apply`（[兩段式 Handler](#兩段式-handler)）。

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

### 兩段式 Handler

Input handler 寫入後不能再拋出錯誤（#586）。單一 closure 的 `HandleAction`、`HandleEvent`、`HandleServerInput`、`OnJoin` 與 `OnLeave` 接受的 body 都不會拋出錯誤。可被拒絕的 input 分兩段宣告，`validate` 與 `apply`。Entry 的呼叫開始一條鏈（chain），`.validate` 方法以 trailing closure 接收這兩段：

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

`validate` 回傳 `Verdict`，也就是它的判定。`.accept(plan)` 讓 input 成立：`apply` 帶著 plan 執行。`.refuse(error)` 拒絕 input，什麼都不寫入。

| 階段 | 何時 | 做什麼 | 不能做 |
|---|---|---|---|
| `prepare` | 同步，在接納 input 的 turn 內 | 讀取狀態（常數）、input 與 context；回傳要執行的 resolver | 寫入狀態、拋出錯誤 |
| resolve | 非同步，在 turn 之外、`prepare` 之後 | 執行 resolver：載入資料（資料庫、遠端呼叫、時鐘）；其輸出會被錄製 | 碰狀態 |
| `validate` | 同步，在 turn 內 | 讀取狀態（常數）、input、輸出與 context；回傳 `.accept(plan)` 或 `.refuse(error)` | 寫入狀態、發出 event、要求同步、拋出錯誤 |
| `apply` | 同步，在同一個 turn 內、緊接在 `validate` 之後 | 寫入狀態、發出 event、回傳 response | 拋出錯誤 |

- 方法以第一個出現的階段命名：`.validate { } apply: { }`、`.prepare { } apply: { }` 或 `.prepare { } validate: { } apply: { }`。省略的階段採用預設：沒有 `prepare` 時不解析任何東西；沒有 `validate` 時 input 直接接受，沒有 plan。
- 沒有東西要傳時，`validate` 回傳 `Verdict<Void>`，以 `.accept` 接受；`apply` 這時接受 `(inout State, Action, LandContext)`。
- Swift 依 closure 內敘述的順序推斷其結果型別。第一個 return 是 `.refuse` 的 `validate` 必須寫明型別，如上例：`{ state, action, ctx -> Verdict<BuyPlan> in … }`。
- 呼叫會拋出錯誤之程式碼的 `validate`，把它包在 `Verdict { … }` 中。裡面拋出的錯誤變成 `.refuse(error)`，回傳的值變成 `.accept(value)`。
- `HandleEvent(E.self).validate { } apply: { }` 與 `HandleServerInput(I.self).validate { } apply: { }` 有相同的形式；它們的 `apply` 回傳 `Void`。Event 沒有 `prepare` 階段：event 是通知，需要 resolver 的工作改用 action。
- 使用 `.prepare` 時，後續階段在 action 之後收到輸出：`validate: { state, action, outputs, ctx in … }`、`apply: { state, action, outputs, plan, ctx in … }`（[Resolver](#resolver)）。
- 框架在 `validate` 與 `apply` 之間從不 await：兩者在同一個 turn 內接連執行。`validate` 借用狀態：不會複製。因此它檢查過的條件在 `apply` 寫入時仍然成立。
- 拒絕時只有該 input 失敗，什麼都不寫入、什麼都不發出。Action 的呼叫者收到錯誤（`ACTION_HANDLER_ERROR`；在 tick land 上呼叫者在收件時已收到 ACK），event 的錯誤以 error payload 送給 client（限於 tickless land，event 會在那裡等待自己的 input turn；在 tick land 上 event 於下一個 tick 套用，因此在那裡拒絕只記錄在 log），server input 的錯誤記錄在 log（[Runtime：Input 與 Turn](runtime.zh-TW.md#input-與-turn)）。
- Action body 與 `apply` 回傳 action 宣告的 `Response`（#561）。回傳其他型別無法編譯。

#### ValidateContext

`validate` 收到的是 `ValidateContext`，不是 `LandContext`：

- **可用：** `landID`、`playerID`、`clientID`、`sessionID`、`deviceID`、`isGuest`、`metadata`、`tickId`、`logger`，以及只限 `PureLandService` 型別的 `services`。
- **不可用：** `emitEvent`、`requestSyncNow()` / `requestSyncBroadcastOnly()`、server input、亂數、排程。

`PureLandService` 是 marker protocol，也是編譯器無法檢查的約定：該 service 只讀取，且相同輸入給出相同答案，因為 replay 會再執行一次 `validate`。不具決定性的資料（時鐘、遠端呼叫、亂數來源）應放在 resolver，其輸出會被錄製。以 existential 型別註冊的 service（`register(x, as: (any P).self)`）無法透過 marker 取得；請以其具體型別註冊。

#### 每種型別一個 Handler

一個 land 對每種 action 型別只宣告一個 `HandleAction`，對每種 client event 型別只宣告一個 `HandleEvent`，對每種 server input 型別只宣告一個 `HandleServerInput`。第二個宣告會在註冊時以 `LandRegistrationError.duplicateHandlers` 拒絕，錯誤中標明型別與兩處宣告的 `fileID:line`。未經註冊直接建立的 keeper 也會在初始化時拒絕。輸入依名稱派送，所以共用同一個名稱的兩種不同型別也會以同樣方式拒絕（#599）：名稱、最後一段或 schema 名稱重疊的兩種 action 型別（`Ping` 與 `PingAction`，或 `A.Move` 與 `B.Move`）、同名的兩種 server input 型別，以及 event 名稱相同的兩種已註冊 client／server event 型別（`Hit` 與 `HitEvent`）。

#### 編譯器擋不住的事

- 不具決定性的 `validate`：讀取全域可變狀態或時鐘，或呼叫遵循 `PureLandService` 卻不守約定的 service。Replay 再執行 `validate` 時可能做出不同決定。
- 透過狀態中持有的 class 參照寫入。state 不能放 class：state 欄位的值是 `PlainData`，在編譯期檢查（#464，[Sync](sync.zh-TW.md#同步狀態只能由-value-type-組成)）。
- `validate` 中的副作用，例如寫 log：replay 會重複它們。

測試可以抓到第一種，以及不具決定性的 handler：[測試 handler 的決定性](reevaluation.zh-TW.md#測試-handler-的決定性)。

### Join 檢查

`OnJoin` 不會失敗：玩家能否加入由 `CanJoin` 決定。`CanJoin` 在套用這次 join 的 turn 裡執行，排在 join 的 resolver 之後，`OnJoin` 也在同一個 turn 執行。因此 `CanJoin` 的檢查讀到的，就是這次 join 要套用上去的狀態。例如兩名玩家搶最後一個座位，座位由 `CanJoin` 檢查、由 `OnJoin` 佔用：一人加入，另一人被拒絕。`MaxPlayers` 在插入玩家時檢查，並計入仍在等待中的 joiner。`OnLeave` 也不會失敗：離開一定會發生。

`CanJoin` 的事件與同步請求會被丟棄：它送出的事件與發出的同步請求都不會有作用。它只決定能否加入，replay 也不會再執行它，因此它送出的任何東西都無從核對。請改在 `OnJoin` 送出事件。

### 必須至多套用一次的 action

transport 至多傳遞一次 action，且不會對重送去重（見 SDK 的[傳遞語意](../sdk/README.zh-TW.md#傳遞語意至多一次at-most-once)）：
- **連線關閉後，結果未知。** 因 `ConnectionClosedError` 而被 reject 的等待中 action，可能已套用，也可能沒有。
- **SDK 不會重送。** 是否重送由 app 決定，伺服器會把重送當成一個新的請求來套用。
- **重新加入後，以 firstSync 的狀態為準**，判斷 action 是否生效。
- **在有 tick 的 land 上，回應只是 ACK，代表「已排入佇列」，不代表「已套用」。** handler 在之後的 tick 執行，它的回傳值不會送到 client。請從狀態讀取結果。

不能套用兩次的 action（例如購買），請在 land 的狀態裡去重：
- client 在 payload 裡放一個 ID，每次操作選一次，重送時原封不動再送；
- handler 把已套用過的 ID 記在狀態裡，遇到看過的 ID 就忽略。

放在狀態裡，這個檢查就是 land 決定性 turn 的一部分，錄製、replay 與 reevaluation 都會重現它；放在狀態以外的表則看不到。歷史的長度由 app 決定上限：比上限更舊的重送會再套用一次。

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

- `appliedPurchases` 是 `.serverOnly`：client 不需要它，也不佔傳輸量。
- 歷史以玩家為單位。上限要遠大於「重送仍可能發生的期間內，一個玩家能送出的這類 action 數量」。
- 在有 tick 的 land 上，client 收到的 `BuyItemResponse` 只是 ACK，`coins` 要從狀態讀。
- 這裡的檢查不拒絕 action，而是回答它（`applied: false`），所以一個不會拋出錯誤的 body 就夠了。應以錯誤失敗的 action 改由 `validate` 拒絕，它什麼都不寫入（[兩段式 Handler](#兩段式-handler)）。

## Helper 與 `@Land`

land 的 rules 就是遊戲規則：誰可以加入、input 怎麼改變狀態、時間怎麼推進、有哪些事件。helper 是一個函式，回傳其中一部分，例如 `chatRules()` 就是聊天的規則。在它上面加上 land 的 builder 並寫出 land 的 state 型別，回傳同樣型別的 `LandRules`。它的 closure 會像在 `Land(_:using:)` 裡一樣推斷型別：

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

`NoServices` 是沒有 services 的 land 的 services 型別。typealias 可以讓同一個 helper 寫得短一些：`typealias GameDSL = LandDSL<GameState, NoServices>` 與 `typealias GameRules = LandRules<GameState, NoServices>`，然後寫 `@GameDSL func joinRules() -> GameRules`。

helper 只能放進 state 型別與 services 型別都相同的 land。為別的 state 或別的 services 寫的 helper，在放進 land 的地方就無法編譯。給多個 land 用的 helper 寫成泛型：對這些 state 共有的 protocol 泛型，也對 services 型別泛型，任何 services 的 land 都能用它：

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

有些 node 一個 land 只宣告一次：`AccessControl`、`CanJoin`、`OnJoin`、`OnLeave`，以及 `Lifetime` 裡的每一項設定（`Tick`、`StateSync`、`DestroyWhenEmpty`、`PersistSnapshot`、`OnInitialize`、`OnFinalize`、`AfterFinalize`）。同一個 land 裡的兩個 helper 可能宣告同一個 node。這時 land 會在註冊時被拒絕，錯誤訊息會指出兩處宣告的位置。設定不同項目的兩個 `Lifetime` 區塊可以組合，`AllowedClientEvents` 清單與 `ServerEvents` 的註冊也可以。

`@Land` 把 land 宣告成一個型別。它的 `body` 在 builder 之下，並和 helper 一樣回傳 `LandRules`：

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

`@Land(GameState.self)` 建立沒有 services 的 land。`@Land(GameState.self, services: AppServices.self)` 建立有 services 的 land：它的 `definition` 是 `TypedLand<GameState, AppServices>`，`body` 回傳 `LandRules<GameState, AppServices>`，並以 `register(landType:land:services:…)` 註冊（[Resolver：服務](resolver.zh-TW.md#服務)）。

## LandContext

Handler 會取得 `LandContext`，包含：

- `landID`, `playerID`, `clientID`, `sessionID`, `deviceID`
- `metadata`（來自 join/JWT/guest）
- `services`（注入外部服務，只限有標記的型別；見下文）
- `emitEvent(...)`, `requestSyncNow()`, `requestSyncBroadcastOnly()`

LandContext 是 request-scoped，請避免保存引用。

### Handler 能取得哪些 service

handler 在 replay 時會再執行一次，所以它呼叫的 service 必須能安全地再被呼叫，或者不能再被呼叫。`ctx.services` 只能取得以下兩個 protocol 之一標記的 service：

- **`PureLandService`**：只讀取、相同輸入給出相同答案的 service，例如遊戲設定。replay 再呼叫一次，會得到相同答案。
- **`LandSinkService`**：handler 只寫入的 service，例如 metrics 計數器或統計記錄器。在 handler 的 step 中，它的方法是同步的、不會阻塞：只把資料排入佇列，I/O 在別處執行。它回傳的東西不會進入 state，也從不回頭呼叫 land。replay 的 keeper 會丟掉 sink，所以在那裡 `ctx.services.get(Stats.self)` 回傳 nil，`?.note()` 什麼都不做：sink 的呼叫永遠不會重複。

不要依 sink 是否存在而分支。`guard let stats = ctx.services.get(Stats.self) else { return }` 只在 replay 時提早返回，所以它之後的每個寫入在 live 時發生、在 replay 時不發生，兩者便會分歧。請用 optional chaining（`?.note(…)`）呼叫 sink，`if let` 的 body 也只放 sink 自己的呼叫。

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

取得其他任何 service 都無法編譯：「'get' is unavailable: a handler can fetch only a PureLandService or a LandSinkService; read other services in a resolver」。時鐘、資料庫或遠端呼叫應放在 resolver，其輸出會被錄製（[Resolver](resolver.zh-TW.md)）。`AfterFinalize` 也一樣：關閉時的存檔是 sink。

一個 service 只能是 pure 或 sink，不能兩者皆是。handler 取得同時有兩個標記的型別是模稜兩可的（「ambiguous use of 'get'」）：請拆成兩個 service。`validate` 會把同時有兩個標記的型別當成 pure 讀取，只限定一個標記的泛型也一樣；replay 會保留這種型別，所以它的 sink 那一面會在 replay 時再執行一次。

以 existential 型別註冊的 service（`register(x, as: (any P).self)`）無法取得，因為 existential 不遵循它所寫的 marker。請以其具體型別註冊。

這兩個 marker 是型別上的防護，不是沙箱：handler 無法寫出其他 service 的型別，但 `Mirror(reflecting: ctx.services)` 仍看得到 context 持有的整包 service。在 handler 裡建立的 `ResolverContext` 使用你傳入的 services（`init(landContext:currentState:services:)`），因此只碰得到 handler 自己建立的那一包。在 replaying keeper 上，仍會執行的 resolver（observer 的 `CanJoin` resolver）同樣拿不到只屬 sink 的 service；同時帶兩個 marker 的 service 會保留。

## Resolver

`HandleAction`、`CanJoin`、`OnJoin`、`OnLeave`、`OnInitialize` 與 `OnFinalize` 可宣告 resolver。Resolver 在 handler 之前並行執行，handler 以參數收到其輸出：

```swift
HandleAction(AddToCartAction.self).prepare { _, action, _ in
    ProductInfo(productID: action.productID)
} apply: { state, action, product, ctx in
    ...
}
```

`prepare` closure 在接納 input 的那個 turn 中，依 State 與 input 建出 resolver 值。`HandleEvent` 沒有 `prepare` 階段：event 是通知，需要 resolver 的工作改用 action。`CanJoin`、`OnJoin` 與 `OnLeave` 以 `resolvers:` 指定 resolver 型別。見 [Resolver](resolver.zh-TW.md)。

## Lifetime

- `Tick(every:)`：遊戲邏輯更新（可修改 state）
- `StateSync(every:)`：狀態同步（只讀 callback，會被調用）
- `DestroyWhenEmpty(after:)`：空房間自動關閉。初始化完成時，計時器開始倒數。每次玩家離開或加入遭拒後，若房間仍是空的，計時器就會從頭倒數。這段時間也是等待第一位玩家加入的寬限期。若要讓房間常駐，請省略 `DestroyWhenEmpty`。建立房間的加入請求若在抵達房間前停滯，房間仍會在倒數結束時因無人加入而被銷毀。
  等該次請求收到 `JOIN_DENIED` 且訊息為「Land is shutting down, retry the join」後，就可以在仍開啟的連線上送出新的加入請求。若連線已關閉，請先重新連線。單憑 `JOIN_DENIED` 無法判斷是否可以重試。
- `PersistSnapshot(every:)`：快照週期
- `OnInitialize` / `OnFinalize` / `AfterFinalize`。與 input handler 相同，它們寫入後都不會再拋出錯誤（#593）：
  - `OnFinalize` 與 `DestroyWhenEmpty(after:_:)` 的 handler 接受不會拋出錯誤的 body。`OnFinalize().prepare { } apply: { }` 加上 resolver；`OnFinalize` 沒有 `validate` 階段。Land 正在結束，沒有人會處理拒絕：body 若呼叫會拋出錯誤的程式碼，要自己處理錯誤。
  - `OnInitialize` 接受不會拋出錯誤的 body，或像 input 一樣接受一條鏈：`OnInitialize().validate { } apply: { }`、`.prepare { } apply: { }` 或 `.prepare { } validate: { } apply: { }`（[兩段式 Handler](#兩段式-handler)）。`validate` 拒絕時，land 的初始化失敗，和 resolver 失敗時相同，什麼都不寫入（見下方範例）。
  - 重新評估（replay）keeper 不會執行任何銷毀 handler：記錄中沒有 finalize 事件，replay 無法對其進行核對。
  - `StateSync` 的 callback 的事件與同步請求同樣會被丟棄：它送出的事件與發出的同步請求都不會有作用。Replay 不會再執行它，因此它送出的任何東西都無從核對。`ctx.random` 照常可用。
  - 銷毀 handler（`OnFinalize`、`AfterFinalize` 與 `DestroyWhenEmpty(after:_:)` 的 handler）沒有輸出：它們送出的事件與同步請求都會被丟棄。Land 正在結束，之後不會再有 tick 或同步把它們送出去。它們送出的 server input（`ctx.serverInputs.submit`）會以 drain 中為由被拒絕（`.refused(.draining)`）。`ctx.random` 照常可用。
- `OnInitialize(onResolverFailure:)`，寫在鏈的開頭：resolver 丟錯時預設會讓 land 初始化失敗（`.failLand`）；`.continue` 則在沒有 resolver 輸出的情況下執行 OnInitialize。見 [Resolver 期限](resolver.zh-TW.md#期限)

```swift
Lifetime {
    // 遊戲邏輯更新（20Hz）
    Tick(every: .milliseconds(50)) { state, ctx in
        // 使用 ctx.tickId (Int64) 進行確定性、重播相容的邏輯
        if let tickId = ctx.tickId {
            let tickIntervalSeconds = 0.05  // 50ms = 0.05s
            let gameTime = Double(tickId) * tickIntervalSeconds
            state.position += state.velocity * tickIntervalSeconds
        }
    }
    
    // 網路同步（10Hz）
    // Callback 是唯讀的，會在 sync 時被調用 - 請勿修改 state
    StateSync(every: .milliseconds(100)) { state, ctx in
        // 唯讀 callback - 會在 sync 時被調用
        // 用於日誌記錄、指標收集或其他唯讀操作
        // Network sync 機制會在 callback 之後觸發網路同步
    }
    // 如果未設定 StateSync，會自動配置為與 tick interval 相同
}
```

**注意**：`Tick` 是重播功能中唯一可修改 state 的來源。`StateSync` 僅觸發狀態同步，不會修改 state。可選的 callback 是唯讀的，會在 sync 操作時被調用，用於日誌記錄、指標收集或其他唯讀操作。

### 可被拒絕的初始化

Land 可能需要某些資料才能開始：例如由 resolver 載入的房間設定。`validate` 檢查資料是否存在，並把它當作 plan 回傳。`apply` 把它寫入。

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

使用 `.continue` 時，resolver 拋出錯誤會讓 `roomConfig` 為 `nil`，`validate` 便會拒絕。拒絕會讓初始化失敗，和 resolver 使用 `.failLand` 時相同：land 被拆除且不執行 destroy handler，正在等待的 join 收到可重試的 `JOIN_DENIED`。重試的 join 會建立新的 land。
