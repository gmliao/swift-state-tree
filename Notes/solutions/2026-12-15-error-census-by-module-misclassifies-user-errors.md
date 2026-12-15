---
title: "An error census keyed on the type's defining module counts a user's standard-library error as the framework's"
module: SwiftStateTreeTransport
date: 2026-12-15
problem_type: bug_class
component: join-answer-failure-census
symptoms:
  - "a CanJoin that throws DecodingError: the join's caller gets JoinEndUnexpectedError, or a debug assertion fires"
  - "classifiedAsFramework=true for Swift.DecodingError / Swift.EncodingError"
root_cause: module_census_included_a_module_user_code_throws_from
resolution_type: design_rule
severity: medium
tags:
  - errors
  - census
  - provenance
  - plain-data
related:
  - "#1588"
  - "#546"
---

**Problem.** #546 B3-3d 1c-2c holds a keeper join's failure as plain data (`JoinEndFailure`). Errors it knows rebuild as equal values, and any other error is the user's, kept as an object and thrown to the caller unchanged. To catch a new framework producer, an unknown error whose type's module was a framework module hit a tripwire (a debug assertion; `.unexpected` in release). The list included `"Swift"`, so a `DecodingError` that user code threw from CanJoin was counted as the framework's: the caller got `JoinEndUnexpectedError` instead of its own error (Review M-1 on #1588).

**Root cause.** A type's defining module says who *declared* the type, not who *threw* the error. User code throws standard-library and Foundation types all the time.

**Fix.** The census lists only modules user code can't declare types in (`SwiftStateTree`, `SwiftStateTurns`, `SwiftStateTreeTransport`); every other unknown error is the user's (`.thrown`), and the caller gets the object. Row `canJoinThrowsAStandardLibraryError` (`JoinEndFailureTests`): red before (the census recorded `Swift.DecodingError`), green after.

**Prevention.** A census keyed on an error's defining module must leave out every module user code throws from: the standard library and Foundation included. Where the boundary allows it, classify by provenance instead: mark the error where user code's call returns (the catch around CanJoin or a resolver), as Go's `errors.Is` chains and Rust's `source()` chains carry the origin, and census only unmarked errors. Route the tripwire through a replaceable handler, so a test records a miss instead of trapping.
