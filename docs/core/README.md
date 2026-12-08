[English](README.md) | [中文版](README.zh-TW.md)

# Core

This section organizes SwiftStateTree's core concepts and APIs: StateNode, Sync, Land DSL, Runtime, Resolver, SchemaGen.

## Core Design Goals

- Single authoritative state (StateNode) as server's single source of truth
- Separation of sync logic and business logic (SyncPolicy + Land DSL)
- Compile-time metadata generation (macro) reduces runtime reflection costs
- Land DSL doesn't depend on Transport, maintains portability

## Main Components

- StateNode + `@StateNodeBuilder`
- SyncPolicy + `@Sync` / `@Internal`
- Land DSL (AccessControl / Rules / Lifetime)
- Runtime: `LandKeeper`
- Resolver: pre-handler data fetching
- SchemaGen: Output JSON Schema

## Recommended Reading Order

1. **[Land DSL](land-dsl.md)** - Learn how to define domain logic
2. **[Sync Rules](sync.md)** - Understand state synchronization mechanisms
3. **[Runtime Operation](runtime.md)** - Deep dive into LandKeeper's operation
4. **[Resolver Usage Guide](resolver.md)** - Learn how to use Resolver to load data
5. **[Deterministic Re-evaluation](reevaluation.md)** - Recording and replay mechanism
6. **[Failure Handling](failure-handling.md)** - What a failure ends, and where the code stands

## Runtime (LandKeeper)

`LandKeeper` is SwiftStateTree's core runtime executor, responsible for managing state and executing handlers.

### Core Features

- **Actor Serialization**: All state changes go through actor serialization, ensuring thread safety
- **Sync in Turns**: Every sync phase runs inside a keeper turn, so state changes and syncs never interleave
- **Request-Scoped Context**: New `LandContext` created for each request, released after processing

### Main Functions

- **Player Lifecycle Management**: Handle join/leave, execute `CanJoin`/`OnJoin`/`OnLeave` handlers
- **Action/Event Processing**: Execute corresponding handlers, manage state changes
- **Tick Mechanism**: Manage scheduled tasks, execute `OnTick` handler
- **State Synchronization**: Coordinate SyncEngine for state synchronization
- **Auto-Destruction**: Automatically destroy empty rooms based on conditions

### Detailed Description

For detailed operation mechanisms, please refer to [Runtime Operation](runtime.md).

## Resolver

Resolver mechanism allows parallel loading of external data before an action, join, leave or lifecycle handler runs, keeping handlers synchronous. Client event handlers take no resolvers: an event is a notification, and work that needs a resolver uses an action.

### Core Features

- **Parallel Execution**: Multiple resolvers execute in parallel, improving performance
- **Error Handling**: Any resolver failure aborts the entire processing flow
- **Typed outputs**: The handler gets each resolver's output as a typed parameter
- **Data Loading**: Load data from external sources like databases, Redis, APIs, etc.

### Usage

Declare a resolver in the Land DSL. The handler's `prepare` stage builds the resolver value, and its `apply` stage gets the output:

```swift
Rules {
    HandleAction(UpdateCartAction.self).prepare { _, action, _ in
        ProductInfo(productID: action.productID)
    } apply: { state, action, productInfo, ctx in
        // The resolver has already run; productInfo is its output (ProductInfoOutput?)
        // ...
    }
}
```

### Detailed Description

For detailed usage guide, please refer to [Resolver Usage Guide](resolver.md).

## SchemaGen

SchemaGen is used to generate JSON Schema from LandDefinition and StateNode for client SDK generation.

### Core Functions

- **Metadata Generation**: `@StateNodeBuilder` and `@Payload` generate field metadata
- **Schema Extraction**: `SchemaExtractor` generates complete JSON schema from `LandDefinition`
- **Schema Endpoint**: `NIOLandHost` serves the schema at `/schema` when `NIOLandHostConfiguration.schemaProvider` is set

### Use Cases

- Client SDK generation (TypeScript, Kotlin, etc.)
- Version alignment and tool validation
- API documentation generation

For detailed information, please refer to [Schema Generation](../schema/README.md).
