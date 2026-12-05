// #1087 keeper-floor probe, NOT FOR MERGE. Usage: KeeperProbe1087 <M|A> <plain|resolved> [actions]
//   M: the land declared in SwiftStateTree (the in-module, all-concrete floor).
//   A: the same land declared in this module (today's shape, G).
import Foundation
import SwiftStateTree

let args = CommandLine.arguments
let arm = args.count > 1 ? args[1] : "A"
let resolved = (args.count > 2 ? args[2] : "plain") == "resolved"
let count = args.count > 3 ? Int(args[3]) ?? 50_000 : 50_000
let checksum: Int
switch arm {
case "M": checksum = try await _probe1087RunInModule(resolved: resolved, count: count)
case "A": checksum = try await probe1087RunInApp(resolved: resolved, count: count)
default:
    FileHandle.standardError.write(Data("usage: KeeperProbe1087 <M|A> <plain|resolved> [actions]\n".utf8))
    exit(2)
}
print("arm=\(arm) resolved=\(resolved) actions=\(count) checksum=\(checksum)")
