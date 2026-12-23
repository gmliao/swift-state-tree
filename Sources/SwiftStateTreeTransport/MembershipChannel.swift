// #546 cut 1, 1c-2 (`Notes/plans/2026-12-22-cut1-1c-adapter-mail.md` O1): how a land's adapter and
// keeper exchange a join attempt's messages. Chosen when the land is created and fixed for its life.

/// Calls (today's path: `makeJoin`, a keeper leave per disconnect) or mail (J and E posted with
/// guaranteed reply credits, the replies as the adapter's mail). The default is `.calls`; nothing
/// public selects mail in 1c.
package enum MembershipChannel: Sendable, Equatable {
    case calls
    /// By guaranteed mail: a join, its answer and every end of an attempt or a member go as messages.
    /// For tests only: the shared fixtures and the suites haven't run by mail yet (1c-3), and the
    /// default changes after that (1c-flip).
    case mail

    /// The mode a land created in this task gets when its creator names none: `.calls`, unless a
    /// test runs its body with `$testDefault.withValue(.mail)`. A `LandManager` reads it once, when it
    /// is made, and hands it to every adapter it creates.
    @TaskLocal package static var testDefault: MembershipChannel = .calls
}
