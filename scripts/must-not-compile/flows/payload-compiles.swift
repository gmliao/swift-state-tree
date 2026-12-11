// expect: compiles
import SwiftStateTurns
// #1321: a `Sendable` payload that isn't plain (a class, a closure) is carried, and `run` gets it
// as its own argument; a commit link carries one too.
final class Settings: Sendable { let scale: Int; init(scale: Int) { self.scale = scale } }
struct Reads: Sendable { let settings: Settings; let read: @Sendable () -> Int }
func payloadCompiles<M: FlowHost>(_: M.Type) {
    _ = M.flow("w", call: Int.self)
        .prepare("w", resolving: Int.self, yields: Int.self, carrying: Reads.self) { _, _, value in
            let settings = Settings(scale: 2)
            return FlowAsk(value, payload: Reads(settings: settings, read: { settings.scale }))
        } run: { ask, payload, worker in
            _ = worker.seam
            return ask * payload.read()
        } validate: { _, _, _ -> FlowVerdict<Void> in
            .accept(())
        } apply: { _, _, value, _ in value }
        .prepare("commit", resolving: Int.self, yields: Int.self, carrying: Settings.self, commits: .cancelContract) { _, _, value in
            FlowAsk(value, payload: Settings(scale: 3))
        } run: { ask, settings, _ in
            ask * settings.scale
        } validate: { _, _, _ -> FlowVerdict<Void> in
            .accept(())
        } apply: { _, _, value, _ in value }
}
