# Completed Task Archive

Compact durable milestone history only.

Do not store execution diaries, file inventories, connector IDs, validation logs, or commit hashes here. Detailed historical evidence belongs in Git and transient `.artifacts/**` while retained.

Active work belongs only in `TASKS.md`. Future ideas belong in `TODO.md`. Verified current debt belongs in `TECH_DEBT.md`.

## Completed Milestones

### Repository governance baseline

Established stable project governance, coding conventions, Git safety, context routing, and durable planning/state ownership.

### Swift 6.3 package baseline

Established Swift tools/language baseline with iOS 15+ and macOS 12+ package constraints.

### DuckDB native foundation

Vendored the official generated DuckDB v1.5.5 Swift-package source as internal `Cduckdb`, added direct C lifecycle/chunk-vector contracts, and introduced minimal internal native database/connection ownership primitives.

### SwifQL query-construction baseline

Integrated published SwifQL 2.0.0-beta.5.0.0 and migrated repository-owned SQL construction in the existing native-foundation tests to first-class `.duck` preparation, with raw SQL reserved for explicit `SwifQL.raw(...)` escape cases.

### First public query API

Introduced public `Database` and actor-isolated `Connection` ownership, SwifQL-only async query/execute, Swift-owned primitive query results and typed errors, native prepared/pending/result execution resources, typed query conveniences, deterministic structured-concurrency/runtime coverage, bounded cooperative cancellation semantics, and the root public README.

### Scoped transaction API

Introduced caller-isolated `Connection.transaction` with an explicit Sendable `Transaction` capability for same-Connection scoped work, one pending/active transaction reservation per Connection, FIFO transaction-operation execution, rollback-only first-failure semantics, cancellation/finalization and escaped-capability handling, independent Connections, conservative fail-close behavior after cleanup or ambiguous post-scheduling COMMIT failures, and durable deterministic runtime/state-machine coverage without timing or test-only production hooks.

### Reusable prepared statements API

Introduced public Connection-owned reusable `Statement` preparation with fixed and builder-created dynamic parameters, same-render SwifQL provenance validation, full clear/rebind native reuse, ordinary and explicit owning-Transaction query/execute, rollback-only transaction integration, strong async operation lifetime, fail-close precedence, deterministic same-Statement/multi-Statement/cross-Connection coverage, and normal-import public consumer validation.

### Scoped Appender API

Introduced public scoped complete-row `Appender` ingestion for table/schema/catalog targets with Connection-owned native lifetime and one complete-scope ordinary admission, complete-row actor serialization, caller-local row validation, terminal native failure retention, explicit success/abort cleanup, cooperative cancellation, same-Connection scope guards, different-Connection independence, conservative fail-close on ambiguous cleanup, normal-import consumer validation, and an explicit non-atomic DuckDB auto-flush boundary. At this historical checkpoint, Appender-in-Transaction remained separate future work; later closure is recorded below.

### Explicit Transaction Appender participation

Added explicit `Transaction.appender` participation for all three target forms using the same public `Appender` and Connection native owner, with one transaction operation across body plus close/discard, rollback-safe auto-flush under an explicit outer transaction, rollback-only first-reason semantics, fail-closed mandatory teardown, same-scope guards, and cross-Connection independence. The accepted vertical is covered by 23 durable tests, 293/293 full validation, and an R2 final root audit CLEAN.

### Public capability guidance backfill

Completed historical guidance coverage for query execution, Transactions, reusable Statements, and Appender. Each capability now has README coverage, durable publication source, and a source-owned public Agent Skill. Central skill onboarding remains separate.

### Observation / Reactive Queries

Completed the UI-neutral latest-state `QueryObservation` capability with native READ ONLY refreshes, same-`Database` invalidation, bounded/coalescing `QueryResult` delivery, ordinary Connection/Statement mutation publication, managed + flat Transaction finalization/publication, and ordinary/Transaction Appender visibility integration. Final closure includes README coverage, durable publication source, source-owned `swiftduckdb-observation` guidance, Swift 6.3.3 full-package 557/557 validation, focused Swift 6.4 public/manual-finalization validation, a CLEAN independent technical-root audit, and PRIMARY public-closure acceptance. Cross-process/file watching, event-log semantics, typed observation, reusable VIEW-rebind guarantees, and connection pooling remain outside the accepted v1 boundary.

### Stable 1.0 release

Closed the Swift 6.3 / SQL 3.1 / DuckDB 2.0 baseline, Codable persistence, migrations, exact scalar and temporal values, native LIST and STRUCT P0, reactive queries, public pool and Appender integration. Published 1.0.0 remains the historical baseline.

### Canonical bounded database resource architecture (1.1)

Completed public Database identity and compatibility alias, thin exact-generation Connection handles, canonical pooling, ordinary and advanced execution routing, refresh-scoped Observation, conservative mutation publication, deterministic transaction/observation convergence, physical native retirement and terminal failure fencing. Final implementation and evidence independently accepted, full package/compatibility and example validation passed. Maintainer accepted the intentional explicit pool/connect behavioral changes for the minor version. At this 1.1 engineering milestone, full precision and comprehensive large-workload validation were deferred to 1.2; their later technical closure is recorded below. Actual remote publication remained a separate event, not implied by engineering closure.

### Stable 1.1 release

Published Duck 1.1.0 on November 26, 2026. Completed unprefixed release-tag policy and exact-tag CI recovery, verified fresh Xcode and SwiftPM remote consumers and their runtime provenance, and verified the maintainer-published stable GitHub Release. The maintainer confirmed Discord and Telegram announcements published. Follow-up article publication remains unconfirmed. Post-release artifact compaction completed, preserving essential historical Markdown and incident evidence while retiring obsolete machine output.

### Observation invalidation precision and deterministic scale closure (1.2 technical)

Completed the local Duck 1.2 D0-D8 Observation invalidation campaign without changing the public `.observe(on:)` shape. Added released SQL 3.2 same-render semantic authority, catalog/epoch proof lifetimes, exact fully-qualified relation routing, bounded exact UUID/integer key-domain routing, monotonic transaction impact accumulation, reusable Statement per-execution precision, conservative Database-wide fallback and unchanged Database-wide/global Appender behavior. Deterministic closure includes an exact million-row lane, exact 100-observation/high-write coverage, preserved 191-commit coalescing and cancellation/rollback correctness, full Swift 6.3.3 and Swift 6.4 package validation, and a fresh whole-campaign audit with no false-negative gap. The historical observation-scalability debt is closed. This milestone is technical/local only; 1.1.0 remains the latest published stable release until separately authorized 1.2 release preparation and publication.
