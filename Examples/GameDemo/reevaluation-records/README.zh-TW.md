[English](README.md) | [中文版](README.zh-TW.md)

# Hero Defense replay fixtures

錄製格式 3.7（#521、#700）：每份錄製都帶有該 land 的 schema fingerprint，replay 會拒絕 fingerprint 缺少或與
目前定義不同的錄製。從 3.7 起，每個 input 的 payload 以 server 解碼的 bytes 錄製，replay 會拒絕 3.7 以前的錄製。因此每當 replay 不再接受它們的版本（`minimumReplayable`），或 hero-defense land 的型別改動使其 fingerprint 改變
（由 `RecordSchemaFingerprintTests` 固定），都要用目前版本的 server 重新產生這些檔案。

這些檔案是 3.7 的錄製。格式 3.8（#1326）只多了一個選填欄位，即 leave 的 resolver 失敗原因，
而 replay 仍接受 3.7，所以它們維持 3.7：用來證明比目前格式舊的錄製仍能 replay。

| 檔案 | 使用者 | 產生方式 |
|------|--------|----------|
| `1-hero-defense.sstr` | replay land 清單、手動 replay | headless（見下方） |
| `2-hero-defense.sstr` | replay land 清單、手動 replay（`Tools/CLI/scripts/playwright-replay-e2e.sh`） | headless（見下方） |
| `3-hero-defense.sstr` | `HeroDefenseReplayStateParityTests`、`Tools/CLI/src/verify-replay-record.ts` | 由 client 驅動的 session，在 live GameServer 上錄製（見下方） |

目前的檔案以 macOS 上的 Swift 6.4.2 (Apple Swift 6.4.2, swiftlang-6.4.2.1.9) 錄製。

## 1 與 2：headless

在 `Examples/GameDemo` 以 release 執行：

```bash
swift run -c release ReevaluationRunner --record --seed-id 1 --players 1 --move-every 30 --ticks 600 \
  --output reevaluation-records/1-hero-defense.sstr
swift run -c release ReevaluationRunner --record --seed-id 2 --players 1 --move-every 30 --ticks 520 \
  --output reevaluation-records/2-hero-defense.sstr
```

以 `swift run -c release ReevaluationRunner --input reevaluation-records/<file> --verify` 檢查每個檔案。

## 3：live 錄製

由 client 驅動的錄製，包含 lifecycle 的 join 與 leave、一個 `PlaceTurret` client event，以及
`PlayerShoot` / `TurretFire` server event。在 repository 根目錄執行：

```bash
cd Examples/GameDemo && ENABLE_REEVALUATION=true swift run -c release GameServer   # localhost:8080
# 在另一個 shell
cd Tools/CLI && npx tsx src/cli.ts script -u ws://localhost:8080/game/hero-defense -l hero-defense \
  -s scenarios/game/test-replay-near-base-shoot.json --state-update-encoding messagepack
```

`--state-update-encoding` 必須與 server 的編碼一致（GameServer 預設為 messagepack）；CLI 自己的預設是
`jsonObject`。

情境結束時 client 離開，land 被銷毀，server 會寫出
`reevaluation-records/hero-defense-<timestamp>-<id>.sstr`。把該檔改名為 `3-hero-defense.sstr`，再以
`swift run -c release ReevaluationRunner --input reevaluation-records/3-hero-defense.sstr --verify` 檢查。

錄製的長度取決於情境各步驟落在 server 哪個 tick，所以每次重新錄製的長度都不同：目前的檔案有 350 個 tick，
它取代的那份是 390 個。

被取代的 JSON 錄製（格式 2.5）沒有 fingerprint，已無法 replay；canonical MessagePack 測試所編碼的那一份
保留為 `Tests/SwiftStateTreeTests/Fixtures/hero-defense-record-2.5.json`。此目錄中其他的 `*.json` 與
`*.sstr` 是本機錄製，不納入版本控制。
