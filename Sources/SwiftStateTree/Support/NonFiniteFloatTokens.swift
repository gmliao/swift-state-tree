import Foundation

extension JSONEncoder.NonConformingFloatEncodingStrategy {
    /// NaN and the infinities written as the readable tokens `"nan"`, `"+inf"` and `"-inf"`, so a
    /// value holding one encodes instead of throwing. One spelling for the reevaluation JSONL
    /// export, the offline verifier's snapshot diff (`ReevaluationEngine.diffComputedState`) and
    /// `DeterminismCheck`'s canonical encoder (#1511, #1105). A string spelled "nan" and a NaN look
    /// alike in this form. The verifier's server-event comparison uses NUL-prefixed tokens instead
    /// (`ReevaluationEngine.comparisonEncoder`, #714), which keep the two apart; it stays separate.
    package static var readableNonFiniteTokens: Self {
        .convertToString(positiveInfinity: "+inf", negativeInfinity: "-inf", nan: "nan")
    }
}
