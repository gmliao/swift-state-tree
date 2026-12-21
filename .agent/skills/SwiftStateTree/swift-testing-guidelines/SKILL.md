---
name: swift-testing-guidelines
description: Use when writing tests for Swift StateTree - ensures proper Swift Testing framework usage
---

# Swift Testing Guidelines

## Overview

Guidelines for writing tests using Swift Testing framework (Swift 6's new testing framework, not XCTest).

**Announce at start:** "I'm using the swift-testing-guidelines skill to write proper tests."

## When to Use

- Writing unit tests
- Adding tests for new features
- Reviewing test code
- Ensuring test quality

## Framework: Swift Testing

**Important:** Swift StateTree uses **Swift Testing** (Swift 6's new testing framework), **NOT XCTest**.

### Key Differences from XCTest

- Use `@Test` attribute instead of `func test...()`
- Use `#expect()` instead of `XCTAssert*`
- Use `Issue.record()` for test failures
- Test functions can have descriptive names

## Test Module Organization

Tests are organized by module:

- **SwiftStateTreeTests**: Core library tests
- **SwiftStateTreeTransportTests**: Transport layer tests
- **SwiftStateTreeNIOTests**: NIO hosting (WebSocket, LandHost)
- **SwiftStateTreeMacrosTests**: Macro tests
- **SwiftStateTreeDeterministicMathTests**: Deterministic math tests

## Test File Structure

### File Naming

- Test files should be suffixed with `*Tests.swift`
- Match the type under test (e.g., `StateTreeTests.swift`)

### Test Function Structure

**Basic test:**
```swift
import Testing

@Test("Description of what is being tested")
func testBasicFunctionality() {
    let result = functionUnderTest()
    #expect(result == expectedValue)
}
```

**Test with setup/teardown:**
```swift
@Test("Test with setup and assertions")
func testWithSetup() {
    // Arrange
    let input = createTestInput()
    
    // Act
    let result = functionUnderTest(input)
    
    // Assert
    #expect(result.isValid)
    #expect(result.value == expectedValue)
}
```

## Test Attributes

### @Test Attribute

**Basic usage:**
```swift
@Test
func testSomething() {
    // ...
}
```

**With description:**
```swift
@Test("Verifies that state sync works correctly")
func testStateSync() {
    // ...
}
```

**With arguments:**
```swift
@Test(arguments: [1, 2, 3, 4, 5])
func testWithNumber(_ number: Int) {
    #expect(number > 0)
}
```

### Expectations

**Basic expectation:**
```swift
#expect(condition)
```

**Equality:**
```swift
#expect(actual == expected)
```

**Inequality:**
```swift
#expect(actual != expected)
```

**Comparison:**
```swift
#expect(value > threshold)
#expect(value < limit)
```

**Optional unwrapping:**
```swift
#expect(optional != nil)
let value = #require(optional)  // Unwraps or fails test
```

### Issue Recording

**Record test failure:**
```swift
if condition {
    Issue.record("Condition not met: \(reason)")
}
```

## Arrange-Act-Assert Pattern

**Structure tests with clear sections:**
```swift
@Test("Test state update propagation")
func testStateUpdate() {
    // Arrange
    let initialState = createInitialState()
    let syncEngine = SyncEngine()
    
    // Act
    let update = try syncEngine.generateDiff(
        for: playerID,
        from: initialState
    )
    
    // Assert
    #expect(update.patches.count > 0)
    #expect(update.type == .diff)
}
```

## Test Organization

### Group Related Tests

```swift
struct StateTreeTests {
    @Test("Initial state is empty")
    func testInitialState() {
        // ...
    }
    
    @Test("State update creates patches")
    func testStateUpdate() {
        // ...
    }
    
    @Test("State sync includes all fields")
    func testStateSync() {
        // ...
    }
}
```

### Use Descriptive Names

**Good:**
```swift
@Test("State sync includes broadcast fields for all players")
func testBroadcastFieldsIncluded() {
    // ...
}
```

**Bad:**
```swift
@Test
func test1() {
    // ...
}
```

## Test Coverage Requirements

### When Adding Tests

- **Public APIs**: Always add tests
- **Core game logic**: Always add tests
- **Concurrency paths**: Aim to cover
- **Edge cases**: Include when relevant

### Before Submitting PRs

- ✅ All `swift test` must pass
- ✅ All E2E tests must pass
- ✅ No linter errors
- ✅ Code comments in English

## Running Tests

### Run All Tests
```bash
swift test
```

### Run Specific Test
```bash
swift test --filter StateTreeTests.testGetSyncFields
```

### List All Tests
```bash
swift test list
```

### Run Tests in Release Mode
```bash
swift test -c release
```

## Test Best Practices

### 1. Keep Tests Independent

- Don't share mutable state between tests
- Each test should be able to run in isolation
- Use setup/teardown if needed

### 2. Test One Thing

- Each test should verify one behavior
- If testing multiple things, use multiple tests
- Keep tests focused and clear

### 3. Use Descriptive Assertions

**Good:**
```swift
#expect(result.count == expectedCount, "Expected \(expectedCount) items, got \(result.count)")
```

**Bad:**
```swift
#expect(result.count == expectedCount)
```

### 4. Test Edge Cases

- Empty inputs
- Nil values
- Boundary conditions
- Error conditions

### 5. Avoid Test Implementation Details

- Test public APIs, not internal methods
- Focus on behavior, not implementation
- Don't test private methods directly

### 6. Read Effects After the Work That Makes Them, Not After the Reply

In this codebase a reply often comes before its effects: a join's caller is answered at the decision, and the leave and sync request can run afterwards as owed calls. When a change removes serialization (an await, a lane item, a chain step, an earlier answer), rows that leaned on it break in three ways:

- **Effects:** read an effect only after the owed work is idle (`waitForJoinAnswerOwedIdleForTesting()` and the like) or at a hold point placed on that work, never right after the caller resumes.
- **Order:** To test the order between two actors, hold the join before its decision (`.joinAnswerStep`) or after a successful bind, before the follow-up runs (`.joinFollowUpStarted`). Run the other actor to completion while the join is held. Cover each legitimate order with a separate argument. Avoid counting arrivals at a shared hold because another item can arrive there first.
- **Counts:** an exact count of a load-sensitive mechanism (back-pressure deferrals, retries) asserts the machine's load. Assert the part the row injects and bound the rest; where the count is a design invariant, fix the harness so the invariant's precondition holds.

Before such a change is ready: the touched targets once with `--no-parallel`, an owed-delay probe (a legal ~100 ms delay on the moved work) over the touched rows, and a loaded run of the touched suites. Fix every failure by intent, never with a longer timeout. See `Notes/solutions/2026-12-15-order-rows-must-hold-the-decision-point.md`.

## Common Patterns

### Testing Async Code

```swift
@Test("Async operation completes")
func testAsyncOperation() async throws {
    let result = try await asyncFunction()
    #expect(result != nil)
}
```

### Testing Throwing Functions

```swift
@Test("Function throws on invalid input")
func testThrowsOnInvalidInput() {
    #expect(throws: SomeError.self) {
        try functionThatThrows(invalidInput)
    }
}
```

### Testing Collections

```swift
@Test("Collection contains expected items")
func testCollection() {
    let items = createItems()
    #expect(items.count == 3)
    #expect(items.contains(expectedItem))
}
```

## Integration with Other Testing

### WebClient Tests

**Location:** `Examples/Demo/WebClient`

**Command:**
```bash
cd Examples/Demo/WebClient && npm test
```

**Framework:** Vitest (for Vue component and business logic tests)

### E2E Tests

**Location:** `Tools/CLI`

**Basic E2E (DemoServer):**
```bash
cd Tools/CLI && ./test-e2e-ci.sh   # Recommended: auto server + all encodings
cd Tools/CLI && npm test           # Requires DemoServer running
```

**Matchmaking E2E (Control Plane + GameServer):**
```bash
cd Tools/CLI && npm run test:e2e:game:matchmaking:full   # Direct, no LB
cd Tools/CLI && npm run test:e2e:game:matchmaking:nginx # With nginx LB (requires Docker)
```

**See:** `SwiftStateTree/run-e2e-tests` skill for details

## Test Anti-Patterns to Avoid

### ❌ Don't Use XCTest

```swift
// ❌ DON'T DO THIS
import XCTest

class StateTreeTests: XCTestCase {
    func testSomething() {
        XCTAssertEqual(actual, expected)
    }
}
```

### ❌ Don't Share Mutable State

```swift
// ❌ DON'T DO THIS
var sharedState = State()

@Test
func test1() {
    sharedState.value = 1  // Affects other tests!
}

@Test
func test2() {
    #expect(sharedState.value == 0)  // May fail due to test1
}
```

### ❌ Don't Test Implementation Details

```swift
// ❌ DON'T DO THIS
@Test
func testInternalMethod() {
    let result = object.internalMethod()  // Testing private API
    #expect(result == expected)
}
```

## Code Review Checklist

When reviewing test code:

- [ ] Uses `@Test` attribute (not XCTest)
- [ ] Uses `#expect()` for assertions
- [ ] Test file named `*Tests.swift`
- [ ] Tests organized by type under test
- [ ] Descriptive test names
- [ ] Arrange-Act-Assert structure
- [ ] No shared mutable state
- [ ] Tests are independent
- [ ] Edge cases covered
- [ ] Public APIs tested
