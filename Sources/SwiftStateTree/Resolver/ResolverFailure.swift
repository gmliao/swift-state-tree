// Sources/SwiftStateTree/Resolver/ResolverFailure.swift

import SwiftStateTurns

/// Why a handler's resolvers failed (#1326), as the handler that runs after them sees it
/// (`OnLeaveFailed`, or OnLeave's `ctx.resolverFailure`) and as a record keeps it for replay.
///
/// Branch on `code`, not on `description`: the description is for logs.
@PlainData
public struct ResolverFailure: Codable, Sendable, Equatable {
    /// `"timeout"` when the resolver deadline passed, `"threw"` when a resolver threw.
    public let code: String
    /// What failed, for logs. For a timeout it is fixed text with no resolver or type names, so
    /// two runs of one land agree; for a throw it is the description of the error the resolver
    /// threw.
    public let description: String

    public init(code: String, description: String) {
        self.code = code
        self.description = description
    }

    /// The code of a resolver deadline that passed.
    public static let timeoutCode = "timeout"
    /// The code of a resolver that threw.
    public static let threwCode = "threw"

    /// The failure for `error`: a deadline's timeout, or a throw.
    package init(_ error: any Error) {
        switch error as? ResolverExecutionError {
        case .timedOut?:
            self.init(code: Self.timeoutCode, description: "the resolver deadline passed")
        case let .resolverFailed(_, underlyingError)?:
            // The land's own error, without the executor's wrapper.
            self.init(code: Self.threwCode, description: String(describing: underlyingError))
        default:
            self.init(code: Self.threwCode, description: String(describing: error))
        }
    }
}
