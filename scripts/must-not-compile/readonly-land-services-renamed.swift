// expect-error: 'ReadOnlyLandServices' has been renamed to 'PureLandServices'
// The view's old name gives a fix-it too (#855).
import SwiftStateTree

func readOnlyView(_ services: ReadOnlyLandServices) {}
