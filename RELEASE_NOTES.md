# Duck 1.2.0 Release Notes

Duck 1.2 makes reactive queries much more selective without changing the public `QueryObservation` API.

The main improvement is internal invalidation routing. Duck can now avoid refreshing observations when it can prove that a committed mutation cannot affect their result. When that proof is incomplete or unsafe, Duck falls back to conservative Database-wide invalidation.

Most applications do not need code changes for this release.

[Duck 1.1.0 release notes](RELEASE_NOTES_1_1.md) and [Duck 1.0.0 release notes](RELEASE_NOTES_1_0.md) remain available for historical reference.

## Highlights

- Relation-aware Observation invalidation for exact fully-qualified relations.
- Exact-key invalidation for supported UUID and integer equality domains.
- Reusable Statement precision is rebuilt from the current bindings on every execution.
- Transactions accumulate precise-or-conservative mutation impact and publish it only at finalization.
- Catalog and schema changes invalidate stale precision instead of allowing an unsafe narrow route.
- Appender remains deliberately Database-wide because its declared target cannot prove trigger-transitive effects.
- Swift Stream SQL moves to 3.2 and supplies the same-render semantic preparation traces used by the new invalidation logic.
- The public Observation API and latest-state/coalescing semantics remain unchanged.

## Smarter reactive invalidation

Consider an observation for one Todo:

```swift
import Foundation

let observedId = UUID()

let observation = Todo
    .where(\Todo.$id == observedId)
    .observe(on: .app)
```

If a mutation changes a different certified relation, Duck can now prove that this observation does not need to rerun.

Duck can also narrow some mutations inside the same relation. For supported exact equality domains, an observation of one exact UUID or integer key does not need to rerun for a mutation that Duck can prove affects a disjoint exact key.

Conceptually:

```text
Observation watches Todo.id = A
Mutation changes Todo.id = B

A and B are disjoint

=> skip this refresh
```

This precision is automatic. There is no new public configuration switch or invalidation policy to adopt.

## Conservative fallback remains the correctness boundary

Duck only narrows invalidation when it has complete proof.

Incomplete qualification, unsupported semantics, ambiguous effects, stale catalog metadata, type mismatch, trigger-sensitive paths, or proof-cap overflow all broaden conservatively.

The rule is simple:

```text
proven irrelevant
=> skip

not proven irrelevant
=> invalidate conservatively
```

False positives are allowed. False negatives are not.

Duck 1.2 is not a general arbitrary-predicate or changed-row dependency solver. Ranges, complex expression trees, joins, aggregates, casts, collations, volatile expressions and other unsupported shapes may still fall back to broader invalidation.

## Same-render semantic authority from SQL 3.2

Duck 1.2 depends on Swift Stream SQL 3.2.

The new invalidation logic does not parse rendered SQL text and try to reverse-engineer semantics. SQL 3.2 carries semantic preparation information from the same render that produces the actual prepared SQL and binding layout.

That gives Duck one authoritative path for:

```text
Swift query
    ↓
real SQL render and preparation
    ↓
prepared SQL + bindings + semantic trace
    ↓
DuckDB execution + safe invalidation routing
```

If the semantic trace cannot safely describe a supported mutation shape, Duck broadens rather than guessing.

## Reusable Statements use current execution values

Prepared Statements can be invoked repeatedly with different values.

Duck 1.2 does not cache precision from the first execution and apply it forever. Every invocation reconstructs its current concrete bindings and certifies invalidation from those values.

For example, one reusable Statement can execute with:

```text
execution 1 -> id = 42
execution 2 -> id = 100
execution 3 -> id = 500
```

Each execution gets its own proof.

If one invocation cannot be certified precisely, that invocation broadens. A later exact invocation may become precise again when it can be proved safely.

## Transaction invalidation is monotonic

Transactions can accumulate relation/key impact while they are live.

For example, two exact mutations may accumulate an impact equivalent to:

```text
Todo.id = {42, 100}
```

That impact is published only after definitive finalization.

Transaction precision only moves in the safe direction:

```text
precise
  ↓
broader
  ↓
Database-wide
```

Once a transaction becomes Database-wide, it does not narrow again before finalization.

Rollback and cancellation still do not expose transaction-local rows as committed Observation state.

## Catalog changes invalidate stale proof

Precise routing depends on current catalog facts.

If schema or trigger state changes, stale relation/key proof is rejected. Duck tracks catalog uncertainty and epochs so an old proof cannot silently remain precise after the database structure changes.

Precise relation identity is based on fully-qualified `catalog.schema.table` identity plus validated DuckDB metadata. Relations with the same short table name in different schemas are therefore not treated as identical merely because their names match.

## Appender remains Database-wide

Appender is intentionally outside the narrow relation/key proof model in 1.2.

Knowing the declared Appender target is not enough to prove the complete effect set because triggers can write additional relations.

For example:

```text
append Todo
    ↓
trigger
    ↓
write AuditLog
```

Appender invalidation therefore remains Database-wide, including inside a transaction.

This is an intentional safety boundary.

## Latest-state Observation semantics are unchanged

`QueryObservation` is still a latest-state abstraction, not a per-mutation event log.

Multiple commits may coalesce while an observation is already refreshing. Duck guarantees convergence to current committed state rather than one delivered result for every individual commit.

Equal results remain suppressed.

The process-local runtime boundary is unchanged as well. A separate process, including a WidgetKit extension, does not share the app process's pool or Observation invalidation coordinator just because it opens the same file path.

## Large deterministic coverage

The 1.2 implementation was exercised with deterministic real-engine scenarios designed to prove that narrow routing is non-vacuous.

One scenario uses a real 1,000,000-row relation with ten exact-key observations. Disjoint writes produce no observation reruns, while relevant writes refresh the expected observations.

Another scenario keeps 100 observations active while performing hundreds of irrelevant and relevant mutations. Irrelevant writes produce no unnecessary reruns, while relevant writes still converge exactly.

These are correctness and work-routing checks. Duck 1.2 does not claim a universal throughput, latency, CPU, RSS, or percentage-speedup improvement from them.

## Compatibility

Duck 1.2 keeps the public Observation shape unchanged.

Existing code such as:

```swift
for try await result in Todo
    .where(\Todo.$deletedAt == nil)
    .observe(on: .app)
{
    let todos = try result.all(decoding: Todo.self)
}
```

continues to use the same API. The difference is that Duck can now avoid more refresh work internally when irrelevance is provable.

The 1.1 canonical Connection/Pool ownership model remains current. If you are upgrading directly from 1.0, read the [Duck 1.1 migration notes](RELEASE_NOTES_1_1.md#migration-from-10-important-behavior-changes) for explicit Connection and Pool lifetime changes.

## Requirements

- Swift tools 6.3.
- iOS 15 or newer.
- macOS 12 or newer.
- Swift Stream SQL 3.2.0 or newer within the 3.x dependency range.
- DuckDB 2.0.0 engine baseline.

Duck 1.2 keeps the existing public safety contract: when exact invalidation cannot be proved, it refreshes conservatively rather than risking stale reactive state.
