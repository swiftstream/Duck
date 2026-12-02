# Changelog

## 1.2.0

- Upgrades Swift Stream SQL to 3.2.0 and uses same-render semantic preparation traces for safe Observation mutation routing.
- Narrows invalidation when complete proof exists: exact fully-qualified relation effects can route relation-locally, and supported exact UUID/integer equality domains can route key-locally.
- Re-certifies reusable Statement precision from each invocation's current bindings instead of reusing first-execution value truth.
- Accumulates transaction impact monotonically from a clean captured catalog epoch; unsupported, ambiguous, stale or missing proof broadens conservatively to Database-wide.
- Keeps Appender invalidation deliberately Database-wide, including inside transactions.
- Preserves the existing latest-state/coalescing Observation API while allowing unrelated relations and provably disjoint exact key domains to skip unnecessary reruns.
- Adds deterministic large-workload correctness coverage, including a real 1,000,000-row lane and a 100-observation high-write lane, without turning those checks into a throughput or latency claim.

## 1.1.0

- Promotes the lightweight identity spelling to `Database`; keeps `DatabaseIdentifier` as a deprecated source-compatible typealias.
- Makes `connect()` a manual canonical lease with explicit `Connection.release()`; scoped access remains the preferred default.
- Requires pool configuration before first use; deprecated explicit pool access returns the same canonical pool, and shutdown is terminal for its runtime. See [migration notes](RELEASE_NOTES_1_1.md#migration-from-10-important-behavior-changes).
- Moves Observation refreshes onto scoped canonical leases, so idle iterators do not pin Connections. Retains latest-state coalescing and conservative Database-wide mutation invalidation, including Appender writes, rather than unsafe target-only filtering.
- Preserves committed-state refresh across COMMIT races, rollback and cancellation; bounds pending invalidation demand. Observation is not a per-mutation event log.
- Keeps retiring native Connections counted until physical disconnect, destroys lease-bound native children before disconnect, and rejects new checkout on unsafe retirement instead of reporting false shutdown success.
- Moves ordinary `Database` query/execute, model persistence, managed transactions, Appender work, migrations, and explicit scoped/manual Connection access onto one canonical bounded reusable pool per logical `Database` runtime.
- Adds developer-controlled `minimumConnections` / `maximumConnections` configuration: the minimum is initialized eagerly, additional Connections grow lazily on demand, and the maximum remains the hard bound.
- Uses a conservative reusable 1/1 default when no explicit configuration is supplied; this follows DuckDB Connection-reuse guidance and is not presented as a universal optimum.
- Keeps `configure(maximumConnections:)` and the deprecated `pool(maximumConnections:)` source-compatible through the default minimum while documenting explicit min/max configuration for applications that need more concurrency.
- Uses deterministic correctness, lifecycle, stress, and resource-accounting evidence for pool/Observation acceptance rather than timing-derived capacity selection.
- Defers complete-effect-safe table-aware and finer mutation precision and comprehensive high-write/million-row benchmarks to 1.2.

## 1.0.0

- Introduces the first stable Duck release, exposing DuckDB 2.0.0 through a Swift concurrency-aware API with SQL-based query construction.
- Adds lightweight `DatabaseIdentifier` identity, actor-isolated `Connection` values, bounded `ConnectionPool` checkout, reusable prepared statements, managed and explicitly finalized transactions, and scoped Appender ingestion.
- Adds focused Codable/model persistence with typed table query terminals, arbitrary matching Decodable projections, key-based instance delete, model UPSERT, WHERE-only typed query delete, atomic batch insertion, ordered migrations, latest-state `QueryObservation`, and mutation row counts.
- Supports exact scalar value/result conversion plus native one-dimensional LIST and immediate keyed STRUCT P0 values across prepared binding, Appender, result materialization, and accepted Codable persistence paths; recursive composites remain deferred.
- Uses a precompiled native `Cduckdb` XCFramework for validated Apple consumer builds while retaining the source `Cduckdb` path for validated native Ubuntu 24.04.5 ARM64 builds.
- Preserves DuckDB storage compatibility rules: existing older-format databases remain usable, while databases created in the DuckDB 2.x storage format require DuckDB 2.x-compatible runtimes.
- Documents the intentionally bounded platform and API scope; generic Linux, Windows, Android, and iOS device runtime support are not claimed by this release.
