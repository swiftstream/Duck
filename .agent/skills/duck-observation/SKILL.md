---
name: duck-observation
description: Use for Duck QueryObservation latest-state reactive queries, same-identifier canonical-runtime invalidation, native READ ONLY refresh safety, relation/key precision with conservative fallback, transaction/Appender publication boundaries, iterator cancellation, and Observation non-goals.
license: LICENSE.txt
---

# Duck Observation / Reactive Queries

Use this skill when application code needs the latest successful result of a read-only SQL query to refresh as mutations flow through the same logical Duck `Database`.

`QueryObservation` is deliberately a latest-state `AsyncSequence<QueryResult>`, not an event stream and not a filesystem watcher.

## 1. Create an observation from a SQL query

Prefer the query-centered form when it reads naturally:

```swift
let database = Database.memory()
let users = DB.Table("users")

let observation = try SQL
    .select(users.column("id"), users.column("name"))
    .from(users)
    .observe(on: database)
```

The identifier-centered form is equivalent:

```swift
let query = SQL
    .select(users.column("id"), users.column("name"))
    .from(users)

let observation = try database.observe(query)
```

Both return the same public `QueryObservation` abstraction. Use the dedicated `duck-query-execution` skill when basic SQL construction, one-shot query/execute, or result reading is the main task.

## 2. Consume the latest QueryResult with for-await

```swift
for try await result in observation {
    for row in result.rows {
        if let name = row.string("name") {
            print(name)
        }
    }
}
```

The element type is `QueryResult`. Observation does not implicitly decode rows into a model or produce UI-framework-specific publisher values.

If a typed model is needed after delivery, use the normal materialized-result/model APIs separately. Do not invent a typed Observation API.

## 3. Treat it as latest-state, not an event log

Observation delivery intentionally has bounded latest-state semantics:

```text
mutation/invalidation burst
-> one or more refreshes
-> equal QueryResult values suppressed
-> stale intermediate states may coalesce/drop
-> consumer receives the latest successful state
```

Do not use `QueryObservation` when every individual database event must be preserved or counted.

A mutation may trigger a refresh whose materialized result is equal to the previous one. In that case the equal result is not emitted again.

## 4. A QueryObservation is reusable

The value itself can create more than one iterator.

Each iterator owns:
- its coordinator registration;
- its refresh worker;
- its bounded latest-state result channel.

Each initial or repeated refresh borrows a scoped `Connection` lease from the canonical Pool, materializes the READ ONLY result, and returns the lease before narrowing dependency coverage. An idle iterator holds no `Connection`.

One iterator failing or being cancelled does not make the reusable `QueryObservation` value unusable.

Do not share assumptions about one iterator's refresh timing with another iterator.

## 5. Observation queries must remain read-only

Duck executes each refresh inside a native READ ONLY transaction.

The prepared query's read-only property is a preflight guard. If DuckDB does not prove the prepared query read-only, iteration fails with:

```swift
DatabaseError.observationRequiresReadOnlyQuery
```

Duck also checks the successful native result's actual read-only truth. That result truth remains authoritative for the execution that actually occurred.

Do not turn side-effecting SELECT-family expressions such as sequence advancement into observations.

The READ ONLY native transaction is the safety boundary; Duck does not rely on SQL text prefixes such as SELECT to decide whether execution is safe.

## 6. Prepared/bound execution remains authoritative

Observation captures the normal Duck prepared query snapshot.

Refresh execution uses the prepared/bound path. Plain SQL derived from the query is used only for dependency analysis and is never executed as the observation query.

Preserve normal SQL binding safety. Do not reconstruct observation queries as handwritten SQL strings.

## 7. Invalidation belongs to one canonical identifier runtime

An observation listens to mutations routed through the canonical runtime resolved by its `Database`. Independently reconstructed equivalent values converge on that same process-local runtime, canonical pool and Observation coordinator.

This includes accepted mutation paths such as:
- ordinary `Connection.query` / `execute`;
- reusable `Statement.query` / `execute`;
- definitive Transaction finalization after transaction-local work;
- ordinary and Transaction Appender visibility/finalization.

Do not promise observation of changes made through:
- a different `Database` identity;
- another process;
- direct external file mutation;
- a filesystem watcher or polling loop.

For an app and a WidgetKit extension in an App Group, do not open the same live primary DuckDB file for simultaneous app read-write and widget read access. Publish committed state as a small Codable projection or a separate finalized DuckDB snapshot; the widget reads that published state. Duck does not provide cross-process Observation or a snapshot publication helper.

## 8. Ordinary mutation publication follows actual execution truth

Successful ordinary execution is classified from the actual successful native result.

Conceptually:

```text
successful read-only result
-> no mutation invalidation

successful non-read-only result
-> use only same-render SQL 3.2 semantic traces + current catalog proof
-> exact fully-qualified relation impact when proven
-> exact supported UUID/integer key domains when proven
-> otherwise conservative Database-wide invalidation

pre-pending failure
-> no mutation invalidation

pending attempted, no definitive result
-> conservative Database-wide invalidation
```

Do not infer mutation behavior from rendered SQL text, statement family, a declared primary target alone, or a cached install-time classification.

Narrow relation precision requires an exact current `catalog.schema.table` identity. Narrow key precision is deliberately bounded to exact equality domains over the accepted UUID and integer families. Incomplete qualification, unsupported semantics, ambiguous effects, stale catalog proof, type mismatch, or precision-cap overflow broadens rather than truncating or guessing.

Ordinary reusable Statement execution follows the same rule, but its dynamic argument values are reconstructed and re-certified on every invocation. Do not assume a precise first execution makes later executions precise automatically.

## 9. Transactions publish at definitive finalization

Transaction work accumulates Observation impact while the transaction is live. Normal transaction operations do not publish ordinary mutation invalidations one by one.

At terminal finalization:
- definitive COMMIT publishes accumulated non-empty impact after native COMMIT;
- definitive ROLLBACK publishes accumulated non-empty impact after native ROLLBACK;
- read-only/no-impact finalization publishes nothing;
- rollback failure or ambiguous post-scheduling COMMIT failure conservatively publishes Database-wide invalidation and fail-closes the Connection.

This rule applies to both the managed closure form and the flat/manual DuckTransaction lifecycle.

For detailed transaction ownership, rollback-only behavior, explicit `commit()` / `rollback()`, and Swift 6.4 `rollbackIfNeeded()`, switch to the `duck-transactions` skill.

## 10. Understand Appender visibility

Ordinary `Connection.appender(to:)` is not an atomic transaction. DuckDB may make an earlier auto-flushed prefix durable before the Swift Appender body returns.

Observation follows that real native visibility: a durable auto-flushed prefix may invalidate matching observations before final Appender scope completion.

A `DuckTransaction.appender(to:)` behaves differently. Its conservative Database-wide impact is accumulated into the surrounding transaction and publication waits for definitive outer transaction finalization.

Use the `duck-appender` skill when row validation, ordinary non-atomic ingestion, Transaction Appender rollback behavior, or Appender failure semantics are central.

## 11. Dependency and mutation routing stay conservative outside proven precision

Duck tracks observation dependencies conservatively and now also publishes precise mutation impact for the independently accepted cases.

Successful dependency analysis with no table dependency is a real empty dependency, not automatically a Database-wide fallback. Exact fully-qualified relation dependencies can match relation-scoped mutation impact, and supported exact UUID/integer equality domains can match key-scoped impact.

This means two useful skips are now real implementation behavior:

```text
write to a different certified relation
-> unrelated relation-scoped observation may skip refresh

write to the same certified relation
and exact supported key domain disjoint from the observation
-> that observation may skip refresh
```

These are correctness proofs, not a general SQL optimizer contract.

A selective `WHERE` by itself is not enough. Duck does not promise arbitrary column expressions, ranges, OR trees, joins, aggregates, volatile expressions, casts, collations, NULL semantics, or changed-row reasoning to receive key precision. Unsupported or incomplete query/mutation shapes fall back conservatively.

Appender still publishes Database-wide for every target. A primary Appender target cannot prove trigger-transitive effects.

Transaction precision is also conservative: it uses the clean catalog epoch captured at transaction admission and cached facts only. If those facts are missing or stale, the transaction broadens. Database-wide transaction impact dominates permanently until finalization.

If dependency extraction, mutation-impact extraction, catalog identity, current value/type certification, or final epoch validation cannot be trusted, Duck falls back to Database-wide invalidation rather than risking a missed refresh.

Do not build application correctness around whether a particular write is optimized away. Precision reduces unnecessary work only when Duck can prove irrelevance; the public correctness contract remains latest committed convergence.

## 12. Cancellation and iterator failure are local

Cancelling a consumer cancels that iterator's worker and terminates that iterator.

A refresh error also terminates only that iterator.

A later iterator created from the same `QueryObservation` gets an independent registration and worker, and borrows scoped leases from the same canonical Pool for its refreshes.

Cancellation remains cooperative around Swift/native boundaries; do not promise instantaneous preemption of every synchronous DuckDB C operation.

## 13. Choose ordinary query execution when reactivity is unnecessary

Use one-shot `query(on:)` / `connection.query(...)` when the caller needs one snapshot and already controls when to refresh.

Use `QueryObservation` when the application wants Duck to refresh the same read-only query in response to same-identifier canonical-runtime mutation invalidation.

Do not introduce an Observation layer merely to avoid explicitly issuing a one-time query.

## 14. Current non-goals

Do not infer or generate:

```text
Connection.observe
DuckTransaction.observe
typed/decoded observation elements
per-row or per-statement event history
guaranteed delivery of every intermediate state
cross-identifier invalidation
cross-process/file mutation watching
filesystem watchers
polling/timer correctness
Combine publishers
SwiftUI/UIKit/UIKitUltra coupling
public observation configuration/options
manual refresh controls
a guarantee that DuckDB rebinds an already-prepared handle after catalog changes
pool-owned Observation iterators or `pool.observe` / `Connection.observe` (use `duck-connection-pooling` for pool work; Observation stays identifier-bound)
```

Keep Observation v1 UI-neutral, latest-state, same-identifier, read-only, and QueryResult-based.
