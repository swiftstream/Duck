# Open Decisions

Unresolved choices that must not be treated as implemented architecture.

## Current priority

The 1.1 architecture/versioning decisions and the local 1.2 Observation invalidation technical campaign are resolved; see [Master Plan](MASTER_PLAN.md) and [Project Memory](PROJECT_MEMORY.md). Only the separately reviewed future decisions below remain open. 1.2 release preparation/publication is a gated operational process, not an open architecture decision.

## DuckDB Integration

The first-v1 adoption decisions are closed: DuckDB v2.0.0 at upstream revision d54cbbe3df17e8e5ce68312f483b4155836112aa, the official Swift package generation flow, the platform-specific Cduckdb packaging split, the stable C API boundary, private Observation bridge adaptation, and the accepted storage compatibility policy. The generated non-macOS C++17 source configuration includes core_functions, parquet, icu, and json with static registration support, while the exact current macOS XCFramework runtime reports those extensions as NOT_INSTALLED and does not link loadable extensions; cross-platform extension parity is not a first-v1 requirement. SQL 3.2.0 at exact revision `9258ec25ab374bde21c8fd49500cb3c7720bbc69` is the accepted current dependency for Duck 1.2 and supplies the same-render semantic trace authority used by Observation precision. See Project Memory and Master Plan for current implementation facts. DuckDB2 adoption is CLOSED / CLEAN at local commit `3464caa32f6483ecb4f1f68f0997733b94aaf845`; the final independent v1 release snapshot is CLOSED / CLEAN at local commit `1925c7164cade025babb6d4b53453f697e9cdbfc`; the later pre-v1 Bridges parity amendment is CLOSED / CLEAN with `PRE_V1_PARITY_BLOCKERS_REMAINING=0`. The 1.0.0 and 1.1.0 publication sequences are historical and closed. The canonical resource architecture and 1.2 Observation precision/scale objectives are technically complete. The maintainer approved the gated 1.2.0 branch/tag/GitHub Release publication sequence; no remote publication fact exists until each required release gate succeeds.

Still open for future work:

- Long-term DuckDB upgrade/version policy beyond the first v2-backed baseline.
- Optional-extension, bundle-size, and cross-platform extension-parity strategy across the generated-source and precompiled-binary package artifacts.
- Android DuckDB2 runtime closure; current runtime status remains UNPROVEN / NOT CLAIMED.
- Windows DuckDB2 support closure; current support status remains UNPROVEN / NOT CLAIMED.

## Future Public Resource APIs

The current `Database` / `Connection` / `DuckTransaction` / `Statement` / `Appender` / `QueryResult` / `ResultRow` / `Value` slice is implemented and is no longer an open design question. The live `Database.Runtime` is internal and is not a consumer ownership model. `Database` is a lightweight value identity (`DatabaseIdentifier` is the deprecated alias): equivalent identifiers lazily resolve one strongly retained process-lifetime canonical runtime through the internal registry. v1 intentionally exposes no unregister/close operation that could create a second runtime while old Connections remain alive. Scoped transaction ownership, ordinary and transaction Appender complete-row/lifetime/concurrency/error semantics, same-Connection restrictions, ordinary non-atomic Appender auto-flush, transaction-Appender rollback-only/finalization behavior, and independent-Connection semantics are reviewed current state.

Still unresolved for future separately reviewed capabilities:

- **Advanced Connection Pooling extensions — after canonical 1.1 architecture is frozen.** Checkout timeout, idle lifetime policy, session reset, statement cache, public pool metrics, and unrelated advanced controls remain separately gated. Do not let these optional extensions expand the mandatory canonical-pool redesign without evidence.
- **Advanced Appender APIs — deferred major post-v1 capability family.** Fixed selected-column Appender scopes are accepted current state. Remaining separately reviewed choices are per-cell `DEFAULT`, QueryAppender, public DataChunk/vector append, manual lifecycle controls, and other justified batching/high-throughput surfaces. No implementation order relative to remaining recursive/composite Value work beyond the closed LIST/STRUCT P0 boundaries is established here; a separate post-v1 roadmap must prioritize these choices from then-current evidence.

## Higher-Level Features

Resolved query-construction rules are not open decisions:

- all Duck-owned SQL is constructed through SQL;
- Duck execution uses `prepare(.duck)`;
- explicit raw SQL is represented through `SQL.raw(...)`, not a parallel ordinary String construction path;
- the public execution/result slice uses lightweight `Database` identity and exact lease-bound `Connection` ownership;
- query-centered conveniences delegate to the same Connection engine;
- typed-table selected-column convenience remains ordinary SQL construction sugar.

Codable / Model Layer architecture is accepted current state. The accepted surface owns arbitrary flat Row/QueryResult decoding, exact flat ModelEncoder semantics, Table/@Column persistence extraction, prepared model bindings, explicit-Connection insert/update, matching explicit-DuckTransaction persistence overloads, and typed `Collection<Table>.batchInsert(on:)` on Connection or DuckTransaction with full preflight, DEFAULT-versus-explicit-NULL preservation, and managed atomicity for the Connection form. Any later expansion beyond that accepted boundary requires a new reviewed decision. Migrations are also accepted current state: the final name-only declarative `Migration`/`Migrator` model, batch history, atomic pending-batch migrate, reverse batch revert, exact `UInt` current-batch APIs, final build/test validation, and independent source/evidence audit are complete. No broader schema-diff/generation/reflection/discovery/cross-process-locking design is implied by that closure.

Observation / Reactive Queries core architecture is no longer an open decision. The accepted current contract is a same-identifier canonical-runtime, UI-neutral, latest-state `QueryObservation` model with native READ ONLY refresh, actual successful-result `IsReadOnly` truth, bounded/coalescing delivery, exact fully-qualified relation routing where proven, bounded exact UUID/integer key-domain routing where proven, reusable Statement per-execution certification, monotonic transaction impact accumulation, and conservative Database-wide fallback for unsupported/ambiguous/stale proof. Appender remains Database-wide/global. An already prepared reusable VIEW handle is not promised to rebind to later catalog changes. Preflight non-read-only rejection uses `observationRequiresReadOnlyQuery`, while an unexpected successful non-read-only native result remains `invalidResult`. Final 1.2 evidence is accepted at technical HEAD `213683086e348e777ff1e848cd2c3c5b0c356a38`: exact million-row and 100-observation deterministic lanes, preserved coalescing/cancellation oracles, Swift 6.3.3 full suite 940/36 PASS, Xcode-27 Swift 6.4 full package 951/36 PASS, and fresh whole-campaign audit with no false-negative gap. Any future expansion beyond this accepted boundary requires a new reviewed decision rather than reopening the closed design implicitly.

### Remaining Recursive / Complex Value & Result Families — DEFERRED NICE-TO-HAVE

- Native one-dimensional `LIST` and immediate keyed native `STRUCT` P0 are CLOSED current state. `Value.Kind.list == 23` and `Value.Kind.structure == 24`; their accepted prepared/Appender/result/Codable/persistence boundaries remain governed by the closed parity authorities.
- Only further recursive/composite expansion remains unresolved and separately gated: nested LIST, LIST-in-STRUCT, STRUCT-in-LIST, fixed ARRAY, MAP, UNION, and other recursive composite combinations.
- This remaining capability is deferred; its priority relative to Advanced Appender remains unresolved. The completed 1.2 Observation campaign no longer participates in that future-priority ordering.
- Foundation.Decimal is no longer an open design/integration question: the accepted DCT128-v1 exact codec and its production/query/Statement/Appender/result integration are current state.

## Platform Packaging / Validation

- Linux x86_64, musl, and other distro/libc/toolchain combinations beyond the accepted Ubuntu 24.04.4 ARM64/aarch64, glibc 2.39, Swift 6.3.3 row.
- Android DuckDB2 runtime remains UNPROVEN / NOT CLAIMED. Runtime/integration closure may be revisited after the maintainer's proper Swift 6.3.3 SwifDroid environment is ready; separate ICU packaging research remains paused, not closed.
- Windows DuckDB2 support remains UNPROVEN / NOT CLAIMED; architecture/toolchain/package closure remains future work.
- iOS actual 15/16 runtime and eventual simulator S5 revalidation when a compatible compiler/Testing environment exists.

None of these open decisions is implementation authorization. Promote a concrete capability through research and reviewed planning before source changes.
