# Active Tasks

Only approved executable work belongs here. Current implementation facts are in [Project Memory](PROJECT_MEMORY.md); completed milestones are in [Task Archive](TASKS_ARCHIVE.md). Future priorities belong in [TODO](TODO.md).

## Current state

The Duck 1.1.0 engineering scope is complete and independently accepted. Canonical bounded pooling, refresh-scoped Observation, physical native retirement and final deterministic compatibility are closed. Source and retirement regressions are committed at `e2304c4007b5b0896f4c94b7f4bc6426299185b7` and `53e360d13441617482f7fb6a708adc5d28c40aa4`. The final full suites passed 859/31 on Swift 6.3.3 and 870/31 on Swift 6.4; independent final audit CLEAN. No new implementation task is authorized.

Duck 1.1.0 was published on November 26, 2026, at the exact accepted release commit `226c2fd5e31f7ab1b2c13cd982375839e30f4cb0`. The unprefixed tag policy and CI recovery are complete. Master CI and exact tagged-commit CI passed; both fresh remote consumers (Xcode and SwiftPM) passed independent source/runtime evidence review without local dependency overrides. The maintainer published the stable [GitHub Release](https://github.com/SwiftStream/Duck/releases/tag/1.1.0), verified by readback, and confirmed publication of the Discord and Telegram announcements. Preserve the immutable tag. No new Product work or broad local test rerun is authorized.

No active engineering task remains for 1.1.0. Post-release artifact compaction completed on November 27, 2026; essential Markdown and incident evidence were retained, and obsolete machine output was removed. The root reusable build directory and external caches/worktrees remain outside that completed scope. The Habr follow-up article is drafted; publication is not confirmed. Observation precision and comprehensive large-workload validation are reserved for 1.2, not active implementation. No automatic cleanup, timing runs, new platform work, or further publication is authorized by this state.
