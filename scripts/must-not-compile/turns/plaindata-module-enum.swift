// expect-error: this field's type isn't PlainData: add @PlainData to your struct or enum
import SwiftStateTurns

// A module-level `enum SwiftStateTurns` doesn't turn the checks off or break the expansion: it
// names the core as `SwiftStateTurns::PlainDataCheck`, which reaches the module past the enum
// (#776). With `SwiftStateTurns.PlainDataCheck` the expansion would fail on the enum instead.
enum SwiftStateTurns {}
final class Ref {}
@PlainData
struct Holder {
    var ref: Ref
}
