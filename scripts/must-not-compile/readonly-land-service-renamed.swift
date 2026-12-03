// expect-error: 'ReadOnlyLandService' has been renamed to 'PureLandService'
// The marker's old name gives a fix-it (#855).
import SwiftStateTree

struct OldCatalog: ReadOnlyLandService {}
