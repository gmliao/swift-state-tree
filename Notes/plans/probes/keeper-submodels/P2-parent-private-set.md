# P2: `private(set)` on the parent field, written from an extension in another file

Two files, so not a one-file `swiftc` probe. Run: `swiftc -typecheck Model.swift Other.swift`.

`Model.swift`:

```swift
struct Sub {
    private(set) var count = 0
    mutating func bump() { count += 1 }
}
struct Model {
    private(set) var sub = Sub()
    mutating func bumpHere() { sub.bump() }
}
```

`Other.swift`:

```swift
extension Model {
    func read() -> Int { sub.count }
    mutating func bumpElsewhere() { sub.bump() }
}
```

Answer: the read in `Other.swift` compiles; the mutating call is refused ("setter is inaccessible"). The same mutating call in the declaring file compiles.
