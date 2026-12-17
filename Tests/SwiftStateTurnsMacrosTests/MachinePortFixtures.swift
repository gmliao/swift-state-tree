// These declarations are compiled by the test target and scanned as source by MachinePortLintTests.
private struct KeeperEntryNoticeSink {
    var phase: Bool { true }
    func recoverAfterMailboxTake() {}
}

private struct AdapterMachine {
    func typed(_ x: KeeperEntryNoticeSink) {
        [x].forEach { (s: KeeperEntryNoticeSink) in s.recoverAfterMailboxTake() }
    }

    func inferred(_ x: KeeperEntryNoticeSink) {
        [x].forEach { s in s.recoverAfterMailboxTake() }
    }

    func anonymous(_ x: KeeperEntryNoticeSink) {
        [x].forEach { $0.recoverAfterMailboxTake() }
    }

    func namedArray(_ values: [KeeperEntryNoticeSink]) {
        values.forEach { $0.recoverAfterMailboxTake() }
    }

    func localArray(_ x: KeeperEntryNoticeSink) {
        let values = [x]
        values.forEach { s in s.recoverAfterMailboxTake() }
    }

    func second(_ x: KeeperEntryNoticeSink) {
        _ = [x].reduce(0) { $1.recoverAfterMailboxTake(); return $0 }
    }

    func ifLet(_ x: KeeperEntryNoticeSink?) {
        if let s = x { s.recoverAfterMailboxTake() }
    }

    func guardLet(_ x: KeeperEntryNoticeSink?) {
        guard let s = x else { return }
        s.recoverAfterMailboxTake()
    }

    func whileLet(_ x: KeeperEntryNoticeSink?) {
        while let s = x { s.recoverAfterMailboxTake(); break }
    }

    func shorthand(_ x: KeeperEntryNoticeSink?) {
        if let x { x.recoverAfterMailboxTake() }
    }

    func reads(_ x: KeeperEntryNoticeSink, _ y: KeeperEntryNoticeSink?) {
        [x].forEach { (s: KeeperEntryNoticeSink) in _ = s.phase }
        [x].forEach { s in _ = s.phase }
        [x].forEach { _ = $0.phase }
        _ = [x].reduce(0) { _ = $1.phase; return $0 }
        if let s = y { _ = s.phase }
        if let y { _ = y.phase }
        while let s = y { _ = s.phase; break }
        guard let s = y else { return }
        _ = s.phase
    }

    func scopes(_ x: KeeperEntryNoticeSink?, s: Other) {
        if let s = x { _ = s.phase } else { s.recoverAfterMailboxTake() }
        if let x { [x].forEach { s in _ = s.phase } }
        s.recoverAfterMailboxTake()
        [s].forEach { $0.recoverAfterMailboxTake() }
    }
}

private struct Other {
    func recoverAfterMailboxTake() {}
}
