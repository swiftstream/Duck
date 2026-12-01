import Foundation
import SQL
import Testing
@testable import Duck

private struct DeterministicObservationFixture {
    let database: Database
    let runtime: Database.Runtime
    let pool: ConnectionPool
}

private func makeDeterministicObservationFixture(
    maximumConnections: Int
) async throws -> DeterministicObservationFixture {
    let database = Database(memory: "deterministic_observation_\(UUID().uuidString)")
    try await database.configure(maximumConnections: maximumConnections)
    let runtime = try await database.resolveRuntime()
    let pool = try await database.pool()
    return DeterministicObservationFixture(database: database, runtime: runtime, pool: pool)
}

private func deterministicObservationTable(_ prefix: String) -> DB.Table {
    DB.Table("\(prefix)_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))")
}

private func deterministicObservationSelect(_ table: DB.Table) -> any SQLable {
    SQL.select(table.column("id"), table.column("value")).from(table).orderBy(table.column("id"))
}

private func deterministicObservationKeySelect(
    _ table: DB.Schema.Table,
    id: Int32
) -> any SQLable {
    SQL.select(table.column("id"), table.column("value"))
        .from(table)
        .where(table.column("id") == id)
        .orderBy(table.column("id"))
        .limit(1)
}

private func deterministicObservationKeyUpdate(
    _ table: DB.Schema.Table,
    id: Int32,
    value: Int32
) -> any SQLable {
    SQL.update(table)
        .set[items: table.column("value") == value]
        .where(table.column("id") == id)
}

private func deterministicGroupedObservationSelect(
    _ table: DB.Schema.Table
) -> any SQLable {
    SQL.select(table.column("id"), Fn.count(table.column("value")) => "row_count")
        .from(table)
        .groupBy(table.column("id"))
        .orderBy(table.column("id"))
}

private struct DeterministicRefreshEventReader {
    private var iterator: AsyncStream<ObservationRefreshCheckpoint>.Iterator
    private var pending: [ObservationRefreshCheckpoint] = []

    init(_ stream: AsyncStream<ObservationRefreshCheckpoint>) {
        iterator = stream.makeAsyncIterator()
    }

    mutating func next(
        phase: ObservationRefreshCheckpointPhase
    ) async -> ObservationRefreshCheckpoint? {
        if let index = pending.firstIndex(where: { $0.phase == phase }) {
            return pending.remove(at: index)
        }
        while let checkpoint = await iterator.next() {
            if checkpoint.phase == phase {
                return checkpoint
            }
            pending.append(checkpoint)
        }
        return nil
    }
}

private actor DeterministicCancellationGate {
    private var entered = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var resumeWaiter: CheckedContinuation<Void, Never>?

    func pause() async {
        entered = true
        let waiters = entryWaiters
        entryWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        await withCheckedContinuation { continuation in
            resumeWaiter = continuation
        }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { continuation in
            entryWaiters.append(continuation)
        }
    }

    func resume() {
        resumeWaiter?.resume()
        resumeWaiter = nil
    }
}

@Suite("Deterministic Observation stress closure")
struct ObservationDeterministicStressTests {
    @Test("Sustained committed INSERT UPDATE DELETE demand coalesces and converges exactly")
    func sustainedMutationsCoalesceToExactFinalState() async throws {
        let fixture = try await makeDeterministicObservationFixture(maximumConnections: 2)
        let table = deterministicObservationTable("observation_sustained")
        _ = try await fixture.database.connection { connection in
            try await connection.execute(
                SQL.create.table[any: table]
                    .tableDefinitions(NewColumn("id", .integer), NewColumn("value", .integer))
            )
        }

        let observerCount = 4
        let observation = try fixture.database.observe(deterministicObservationSelect(table))
        var iterators = (0..<observerCount).map { _ in observation.makeAsyncIterator() }
        defer {
            for iterator in iterators {
                iterator.cancelForTesting()
            }
        }
        for index in iterators.indices {
            let initial = try #require(try await iterators[index].next())
            #expect(initial.rows.isEmpty)
        }

        let coordinator = fixture.runtime.observationCoordinator
        #expect(await coordinator.subscriptionCountForTesting == observerCount)
        #expect(await fixture.pool.activeLeaseCount == 0)
        #expect(await fixture.pool.queuedCheckoutWaiterCount == 0)
        #expect(await fixture.pool.materializedConnectionCount <= 2)

        let control = ObservationRefreshTestControl()
        await coordinator.installTestControl(control)
        defer {
            Task {
                await coordinator.installTestControl(nil)
                await control.resumeAll()
            }
        }
        // All observers hold a stale snapshot, but none holds a native lease.
        await control.pauseNext(.afterLeaseReturnBeforeNarrowing, count: observerCount)
        var reader = DeterministicRefreshEventReader(await control.events())
        #expect(await coordinator.invalidateForTesting(.database) == observerCount)

        var staleIDs: Set<ObservationSubscriptionID> = []
        for _ in 0..<observerCount {
            let stale = try #require(await reader.next(phase: .afterLeaseReturnBeforeNarrowing))
            let inserted = staleIDs.insert(stale.subscriptionID).inserted
            try #require(inserted)
            #expect(stale.refresh.result.rows.isEmpty)
        }
        let widened = await coordinator.dependenciesForTesting
        #expect(Set(widened.keys) == staleIDs)
        #expect(widened.values.allSatisfy { $0 == .database })
        #expect(await fixture.pool.activeLeaseCount == 0)
        #expect(await fixture.pool.queuedCheckoutWaiterCount == 0)

        // This independent registration exposes the same one-element pending
        // invalidation stream used by every paused observation worker.
        let witness = await coordinator.register()
        var pendingDemand = witness.invalidations.makeAsyncIterator()
        #expect(await coordinator.subscriptionCountForTesting == observerCount + 1)

        // 64 INSERTs, 64 UPDATEs, and 63 DELETEs: 191 separate commits.
        for id in Int32(1)...Int32(64) {
            _ = try await fixture.database.transaction { transaction in
                try await transaction.execute(
                    SQL.insertInto(table, fields: "id", "value").values.values(id, Int32(0))
                )
            }
            _ = try await fixture.database.transaction { transaction in
                try await transaction.execute(
                    SQL.update(table).set[items: table.column("value") == id * 10]
                        .where(table.column("id") == id)
                )
            }
            if id > 1 {
                _ = try await fixture.database.transaction { transaction in
                    try await transaction.execute(
                        SQL.delete(from: table).where(table.column("id") == id - 1)
                    )
                }
            }
            #expect(await fixture.pool.activeLeaseCount == 0)
            #expect(await fixture.pool.queuedCheckoutWaiterCount == 0)
            #expect(await fixture.pool.materializedConnectionCount <= 2)
        }

        // Finishing the stream makes the negative assertion deterministic:
        // the entire committed burst leaves one pending signal, then EOF.
        await coordinator.unregister(witness.id)
        let signal = await pendingDemand.next()
        #expect(signal != nil)
        let exhausted = await pendingDemand.next()
        #expect(exhausted == nil)
        #expect(await coordinator.dependenciesForTesting == widened)

        await control.resumeAll()
        var caughtUpIDs: Set<ObservationSubscriptionID> = []
        for _ in 0..<observerCount {
            let refreshed = try #require(await reader.next(phase: .afterLeaseReturnBeforeNarrowing))
            let inserted = caughtUpIDs.insert(refreshed.subscriptionID).inserted
            try #require(inserted)
            #expect(refreshed.refresh.result.rows.count == 1)
            #expect(refreshed.refresh.result.rows.first?["id"] == .int32(64))
            #expect(refreshed.refresh.result.rows.first?["value"] == .int32(640))
        }
        #expect(caughtUpIDs == staleIDs)

        let committed = try await fixture.database.connection { connection in
            try await connection.query(deterministicObservationSelect(table))
        }
        #expect(committed.rows.count == 1)
        #expect(committed.rows.first?["id"] == .int32(64))
        #expect(committed.rows.first?["value"] == .int32(640))
        for index in iterators.indices {
            let final = try #require(try await iterators[index].next())
            #expect(final == committed)
        }
        #expect(await fixture.pool.activeLeaseCount == 0)
        #expect(await fixture.pool.queuedCheckoutWaiterCount == 0)
        #expect(await fixture.pool.materializedConnectionCount <= 2)

        await coordinator.installTestControl(nil)
        for iterator in iterators {
            iterator.cancelForTesting()
        }
        await coordinator.waitForSubscriptionCountForTesting(0)
        try await fixture.pool.shutdown()
    }

    @Test("Cancellation rollback never publishes an intermediate row to Observation")
    func cancelledTransactionRollbackKeepsObservationAtCommittedState() async throws {
        let fixture = try await makeDeterministicObservationFixture(maximumConnections: 3)
        let table = deterministicObservationTable("observation_cancelled_transaction")
        _ = try await fixture.database.connection { connection in
            try await connection.execute(
                SQL.create.table[any: table]
                    .tableDefinitions(NewColumn("id", .integer), NewColumn("value", .integer))
            )
        }

        let observation = try fixture.database.observe(deterministicObservationSelect(table))
        var iterator = observation.makeAsyncIterator()
        let initial = try #require(try await iterator.next())
        #expect(initial.rows.isEmpty)

        let gate = DeterministicCancellationGate()
        let transactionTask = Task {
            try await fixture.database.transaction { transaction in
                try await transaction.execute(
                    SQL.insertInto(table, fields: "id", "value").values.values(Int32(1), Int32(10))
                )
                await gate.pause()
                try Task.checkCancellation()
            }
        }
        await gate.waitUntilEntered()

        let control = ObservationRefreshTestControl()
        await fixture.runtime.observationCoordinator.installTestControl(control)
        defer { Task { await control.resumeAll() } }
        await control.pauseNext(.afterRefreshBeforeLeaseReturn)
        await control.pauseNext(.afterLeaseReturnBeforeNarrowing)
        let events = await control.events()
        var reader = DeterministicRefreshEventReader(events)

        await fixture.runtime.observationCoordinator.invalidate(.database)
        let duringTransaction = try #require(await reader.next(phase: .afterRefreshBeforeLeaseReturn))
        #expect(duringTransaction.refresh.result.rows.isEmpty)
        #expect(await fixture.pool.activeLeaseCount == 2)

        transactionTask.cancel()
        await gate.resume()
        do {
            try await transactionTask.value
            Issue.record("Expected the cancelled managed transaction to roll back.")
        } catch is CancellationError {
            // Expected cancellation after the inserted row remained uncommitted.
        }

        await control.resumeAll()
        _ = try #require(await reader.next(phase: .afterLeaseReturnBeforeNarrowing))
        await control.resumeAll()
        let afterRollback = try #require(await reader.next(phase: .afterRefreshBeforeLeaseReturn))
        #expect(afterRollback.refresh.result.rows.isEmpty)
        _ = try #require(await reader.next(phase: .afterLeaseReturnBeforeNarrowing))
        let committedRows = try await fixture.database.connection { connection in
            try await connection.query(deterministicObservationSelect(table))
        }
        #expect(committedRows.rows.isEmpty)
        #expect(await fixture.pool.activeLeaseCount == 0)
        #expect(await fixture.pool.queuedCheckoutWaiterCount == 0)

        await fixture.runtime.observationCoordinator.installTestControl(nil)
        iterator.cancelForTesting()
        await fixture.runtime.observationCoordinator.waitForSubscriptionCountForTesting(0)
        try await fixture.pool.shutdown()
    }

    @Test("Million-row selective observations route only exact matching writes")
    func millionRowSelectiveObservationsRouteOnlyMatchingKeys() async throws {
        let fixture = try await makeDeterministicObservationFixture(maximumConnections: 2)
        let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let hotName = "d8_million_hot_\(suffix)"
        let siblingSchemaName = "d8_million_schema_\(suffix)"
        let hot = DB.Catalog("memory").schema("main").table(hotName)
        let sameNamedSibling = DB.Catalog("memory").schema(siblingSchemaName).table(hotName)
        let observedIDs: [Int32] = [11, 101, 1_001, 10_001, 100_001, 200_001, 300_001, 400_001, 600_001, 900_001]
        let siblingOtherGroupID: Int32 = 500_000
        let replacementGroupID: Int32 = 1_100_000

        try await fixture.database.connection { connection in
            try await connection.execute(SQL.create.schema[any: DB.Object(siblingSchemaName)])
            for table in [hot, sameNamedSibling] {
                try await connection.execute(
                    SQL.create.table[any: table].tableDefinitions(
                        NewColumn("id", .integer),
                        NewColumn("value", .integer),
                        NewColumn("ignored", .integer)
                    )
                )
            }

            // SQL 3.2 structurally composes this deterministic INSERT-SELECT:
            // generate_series(1, 1_000_000), with each row set to
            // id = series, value = series, ignored = series.
            let generatedSeries = Fn.generateSeries(Int32(1), Int32(1_000_000))
            let generatedValue = DB.Column("generate_series")
            let seed = SQL.insertInto(hot, fields: "id", "value", "ignored")
                .select(generatedValue, generatedValue, generatedValue)
                .from(generatedSeries)
            #expect(try await connection.execute(seed) == 1_000_000)

            for id in [observedIDs[0], observedIDs[0], siblingOtherGroupID, siblingOtherGroupID] {
                try await connection.execute(
                    SQL.insertInto(sameNamedSibling, fields: "id", "value", "ignored")
                        .values.values(id, id, id)
                )
            }
        }

        let seededCount = try await fixture.database.connection { connection in
            try await connection.query(
                SQL.select(Fn.count(hot.column("id")) => "row_count").from(hot)
            )
        }
        #expect(seededCount.rows.first?["row_count"] == .int64(1_000_000))

        let coordinator = fixture.runtime.observationCoordinator
        let control = ObservationRefreshTestControl()
        await coordinator.installTestControl(control)
        let pool = fixture.pool
        var iterators: [QueryObservation.AsyncIterator] = []
        var didShutdown = false
        defer {
            for iterator in iterators {
                iterator.cancelForTesting()
            }
            if !didShutdown {
                Task {
                    await coordinator.installTestControl(nil)
                    await coordinator.waitForSubscriptionCountForTesting(0)
                    try? await pool.shutdown()
                }
            }
        }

        let idColumn = ObservationCertifiedKeyColumn(
            columnName: "id",
            columnIndex: 1,
            dataType: "INTEGER"
        )
        var subscriptionByObservedID: [Int32: ObservationSubscriptionID] = [:]
        var registeredIDs = Set<ObservationSubscriptionID>()
        for id in observedIDs {
            let observation = try fixture.runtime.observe(
                deterministicObservationKeySelect(hot, id: id)
            )
            var iterator = observation.makeAsyncIterator()
            let initial = try #require(try await iterator.next())
            #expect(initial.rows.count == 1)
            #expect(initial.rows.first?["id"] == .int32(id))
            #expect(initial.rows.first?["value"] == .int32(id))
            iterators.append(iterator)

            let dependencies = await coordinator.dependenciesForTesting
            #expect(dependencies.count == iterators.count)
            let newIDs = Set(dependencies.keys).subtracting(registeredIDs)
            #expect(newIDs.count == 1)
            let subscriptionID = try #require(newIDs.first)
            registeredIDs.insert(subscriptionID)
            subscriptionByObservedID[id] = subscriptionID

            guard case .certifiedKeyDomains(let identity, let domains) = dependencies[subscriptionID] else {
                Issue.record("Expected one exact key dependency for observed id \(id).")
                continue
            }
            #expect(identity.databaseName == "memory")
            #expect(identity.schemaName == "main")
            #expect(identity.tableName == hotName)
            #expect(identity.tableOid > 0)
            let expectedDomains = try #require(
                ObservationKeyDomains(valuesByColumn: [idColumn: [.int32(id)]])
            )
            #expect(domains == expectedDomains)
            #expect(await coordinator.observationExecutionCountsForTesting[subscriptionID] == 1)
        }

        #expect(await coordinator.subscriptionCountForTesting == 10)
        #expect(await coordinator.dependenciesForTesting.count == 10)
        let initialExecutionCounts = await coordinator.observationExecutionCountsForTesting
        #expect(initialExecutionCounts.count == 10)
        #expect(subscriptionByObservedID.count == 10)
        #expect(await fixture.pool.activeLeaseCount == 0)
        #expect(await fixture.pool.queuedCheckoutWaiterCount == 0)
        #expect(await fixture.pool.materializedConnectionCount <= 2)

        // The second relation deliberately has the same short table name in a
        // different schema. Its exact-key write must not wake main.hot observers.
        #expect(await coordinator.armPublicationRouteCaptureForTesting())
        let siblingWriteCount = try await fixture.database.connection { connection in
            try await connection.execute(
                deterministicObservationKeyUpdate(sameNamedSibling, id: observedIDs[0], value: 91)
            )
        }
        #expect(siblingWriteCount == 2)
        let siblingPublication = try #require(
            await coordinator.takePublicationRouteCaptureForTesting()
        )
        #expect(siblingPublication.kind == .certifiedKeyDomains)
        #expect(siblingPublication.matchingRouteCount == 0)
        #expect(await coordinator.observationExecutionCountsForTesting == initialExecutionCounts)

        for offset in 0..<64 {
            let id = Int32(550_000 + offset)
            #expect(await coordinator.armPublicationRouteCaptureForTesting())
            let affectedRows = try await fixture.database.connection { connection in
                try await connection.execute(
                    deterministicObservationKeyUpdate(hot, id: id, value: -id)
                )
            }
            #expect(affectedRows == 1)
            let publication = try #require(
                await coordinator.takePublicationRouteCaptureForTesting()
            )
            #expect(publication.kind == .certifiedKeyDomains)
            #expect(publication.matchingRouteCount == 0)
        }

        #expect(await coordinator.observationExecutionCountsForTesting == initialExecutionCounts)
        #expect(await coordinator.subscriptionCountForTesting == 10)
        #expect(await coordinator.dependenciesForTesting.count == 10)
        #expect(await fixture.pool.activeLeaseCount == 0)
        #expect(await fixture.pool.queuedCheckoutWaiterCount == 0)
        #expect(await fixture.pool.materializedConnectionCount <= 2)

        var expectedFinalValues: [Int32: Int32] = [:]
        for (index, id) in observedIDs.enumerated() {
            let updatedValue = id + 2_000_000
            #expect(await coordinator.armPublicationRouteCaptureForTesting())
            let affectedRows = try await fixture.database.connection { connection in
                try await connection.execute(
                    deterministicObservationKeyUpdate(hot, id: id, value: updatedValue)
                )
            }
            #expect(affectedRows == 1)
            let publication = try #require(
                await coordinator.takePublicationRouteCaptureForTesting()
            )
            #expect(publication.kind == .certifiedKeyDomains)
            #expect(publication.matchingRouteCount == 1)

            let changed = try #require(try await iterators[index].next())
            #expect(changed.rows.count == 1)
            #expect(changed.rows.first?["id"] == .int32(id))
            #expect(changed.rows.first?["value"] == .int32(updatedValue))
            expectedFinalValues[id] = updatedValue
            let subscriptionID = try #require(subscriptionByObservedID[id])
            #expect(await coordinator.observationExecutionCountsForTesting[subscriptionID] == 2)
        }

        var committedFinalValues: [Int32: Int32] = [:]
        for id in observedIDs {
            let committed = try await fixture.database.connection { connection in
                try await connection.query(
                    SQL.select(hot.column("id"), hot.column("value"))
                        .from(hot)
                        .where(hot.column("id") == id)
                )
            }
            #expect(committed.rows.count == 1)
            #expect(committed.rows.first?["id"] == .int32(id))
            let value = try #require(committed.rows.first?["value"]?.get(Int32.self))
            committedFinalValues[id] = value
        }
        #expect(committedFinalValues == expectedFinalValues)

        for iterator in iterators {
            iterator.cancelForTesting()
        }
        await coordinator.waitForSubscriptionCountForTesting(0)
        #expect(await coordinator.dependenciesForTesting.isEmpty)

        // GROUP BY is deliberately conservative. Its global dependency must
        // still converge after a same-named sibling table mutation.
        let groupedObservation = try fixture.runtime.observe(
            deterministicGroupedObservationSelect(sameNamedSibling)
        )
        var groupedIterator = groupedObservation.makeAsyncIterator()
        iterators.append(groupedIterator)
        let initialGroups = try #require(try await groupedIterator.next())
        #expect(initialGroups.rows.count == 2)
        #expect(initialGroups.rows[0]["id"] == .int32(observedIDs[0]))
        #expect(initialGroups.rows[0]["row_count"] == .int64(2))
        #expect(initialGroups.rows[1]["id"] == .int32(siblingOtherGroupID))
        #expect(initialGroups.rows[1]["row_count"] == .int64(2))

        let dependenciesBeforeGroupedMutation = await coordinator.dependenciesForTesting
        #expect(dependenciesBeforeGroupedMutation.count == 1)
        let groupedSubscriptionID = try #require(dependenciesBeforeGroupedMutation.keys.first)
        #expect(dependenciesBeforeGroupedMutation[groupedSubscriptionID] == .database)
        #expect(await coordinator.observationExecutionCountsForTesting[groupedSubscriptionID] == 1)

        #expect(await coordinator.armPublicationRouteCaptureForTesting())
        let groupedUpdateCount = try await fixture.database.connection { connection in
            try await connection.execute(
                SQL.update(sameNamedSibling)
                    .set[items: sameNamedSibling.column("id") == replacementGroupID]
                    .where(sameNamedSibling.column("id") == observedIDs[0])
            )
        }
        #expect(groupedUpdateCount == 2)
        let groupedPublication = try #require(
            await coordinator.takePublicationRouteCaptureForTesting()
        )
        #expect(groupedPublication.kind == .certifiedKeyDomains)
        #expect(groupedPublication.matchingRouteCount == 1)
        let changedGroups = try #require(try await groupedIterator.next())
        #expect(changedGroups.rows.count == 2)
        #expect(changedGroups.rows[0]["id"] == .int32(siblingOtherGroupID))
        #expect(changedGroups.rows[0]["row_count"] == .int64(2))
        #expect(changedGroups.rows[1]["id"] == .int32(replacementGroupID))
        #expect(changedGroups.rows[1]["row_count"] == .int64(2))
        #expect(await coordinator.observationExecutionCountsForTesting[groupedSubscriptionID] == 2)

        let committedGroups = try await fixture.database.connection { connection in
            try await connection.query(deterministicGroupedObservationSelect(sameNamedSibling))
        }
        #expect(changedGroups == committedGroups)
        #expect(await coordinator.subscriptionCountForTesting == 1)
        #expect(await coordinator.dependenciesForTesting.count == 1)
        #expect(await fixture.pool.activeLeaseCount == 0)
        #expect(await fixture.pool.queuedCheckoutWaiterCount == 0)
        #expect(await fixture.pool.materializedConnectionCount <= 2)

        for iterator in iterators {
            iterator.cancelForTesting()
        }
        await coordinator.waitForSubscriptionCountForTesting(0)
        #expect(await coordinator.dependenciesForTesting.isEmpty)
        #expect(await fixture.pool.activeLeaseCount == 0)
        #expect(await fixture.pool.queuedCheckoutWaiterCount == 0)
        #expect(await fixture.pool.materializedConnectionCount <= 2)
        await coordinator.installTestControl(nil)
        try await fixture.pool.shutdown()
        didShutdown = true
    }

    @Test("One hundred exact-key observations avoid irrelevant writes and converge")
    func hundredObservationRoutingAndRetainedWorkRemainBounded() async throws {
        let fixture = try await makeDeterministicObservationFixture(maximumConnections: 2)
        let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let table = DB.Catalog("memory").schema("main").table("d8_observation_fanout_\(suffix)")
        let observedIDs = Array(Int32(1)...Int32(100))
        let observedIDSet = Set(observedIDs)

        try await fixture.database.connection { connection in
            try await connection.execute(
                SQL.create.table[any: table].tableDefinitions(
                    NewColumn("id", .integer),
                    NewColumn("value", .integer)
                )
            )
            // Seed 612 deterministic rows so the 100 observed keys and 512
            // disjoint keys are all present before the measured phases.
            let generatedSeries = Fn.generateSeries(Int32(1), Int32(612))
            let generatedValue = DB.Column("generate_series")
            let seed = SQL.insertInto(table, fields: "id", "value")
                .select(generatedValue, generatedValue)
                .from(generatedSeries)
            #expect(try await connection.execute(seed) == 612)
        }

        let seededRows = try await fixture.database.connection { connection in
            try await connection.query(
                SQL.select(Fn.count(table.column("id")) => "row_count").from(table)
            )
        }
        #expect(seededRows.rows.first?["row_count"] == .int64(612))

        let coordinator = fixture.runtime.observationCoordinator
        let control = ObservationRefreshTestControl()
        await coordinator.installTestControl(control)
        let pool = fixture.pool
        var iterators: [QueryObservation.AsyncIterator] = []
        var didShutdown = false
        defer {
            for iterator in iterators {
                iterator.cancelForTesting()
            }
            if !didShutdown {
                Task {
                    await coordinator.installTestControl(nil)
                    await coordinator.waitForSubscriptionCountForTesting(0)
                    try? await pool.shutdown()
                }
            }
        }

        #expect(await coordinator.subscriptionCountForTesting == 0)
        #expect(await coordinator.dependenciesForTesting.isEmpty)
        #expect(await coordinator.observationExecutionCountsForTesting.isEmpty)
        #expect(await fixture.pool.activeLeaseCount == 0)
        #expect(await fixture.pool.queuedCheckoutWaiterCount == 0)
        #expect(await fixture.pool.materializedConnectionCount <= 2)

        let zeroObservationPhase = try await fixture.database.connection { connection in
            let statement = try await connection.prepare { parameters in
                SQL.update(table)
                    .set[items: table.column("value") == parameters.parameter()]
                    .where(table.column("id") == parameters.parameter())
            }
            var mutationCount = 0
            var publicationCount = 0
            var matchedRouteCount = 0
            for rawID in 101...228 {
                let id = Int32(rawID)
                #expect(await coordinator.armPublicationRouteCaptureForTesting())
                #expect(try await statement.execute(id + 1_000, id) == 1)
                let publication = try #require(
                    await coordinator.takePublicationRouteCaptureForTesting()
                )
                #expect(publication.kind == .certifiedKeyDomains)
                #expect(publication.matchingRouteCount == 0)
                mutationCount += 1
                publicationCount += 1
                matchedRouteCount += publication.matchingRouteCount
            }
            #expect(await coordinator.subscriptionCountForTesting == 0)
            #expect(await coordinator.dependenciesForTesting.isEmpty)
            #expect(await coordinator.observationExecutionCountsForTesting.isEmpty)
            #expect(await fixture.pool.activeLeaseCount <= 2)
            #expect(await fixture.pool.queuedCheckoutWaiterCount == 0)
            #expect(await fixture.pool.materializedConnectionCount <= 2)
            return (mutationCount, publicationCount, matchedRouteCount)
        }
        let zeroObservationMutationCount = zeroObservationPhase.0
        let zeroObservationPublicationCount = zeroObservationPhase.1
        let zeroObservationMatchedRouteCount = zeroObservationPhase.2
        #expect(zeroObservationMutationCount == 128)
        #expect(zeroObservationPublicationCount == 128)
        #expect(zeroObservationMatchedRouteCount == 0)
        #expect(await coordinator.subscriptionCountForTesting == 0)
        #expect(await coordinator.dependenciesForTesting.isEmpty)
        #expect(await fixture.pool.activeLeaseCount == 0)
        #expect(await fixture.pool.queuedCheckoutWaiterCount == 0)
        #expect(await fixture.pool.materializedConnectionCount <= 2)

        let idColumn = ObservationCertifiedKeyColumn(
            columnName: "id",
            columnIndex: 1,
            dataType: "INTEGER"
        )
        var subscriptionByObservedID: [Int32: ObservationSubscriptionID] = [:]
        var registeredIDs = Set<ObservationSubscriptionID>()
        for id in observedIDs {
            let observation = try fixture.runtime.observe(
                deterministicObservationKeySelect(table, id: id)
            )
            var iterator = observation.makeAsyncIterator()
            let initial = try #require(try await iterator.next())
            #expect(initial.rows.count == 1)
            #expect(initial.rows.first?["id"] == .int32(id))
            #expect(initial.rows.first?["value"] == .int32(id))
            iterators.append(iterator)

            let dependencies = await coordinator.dependenciesForTesting
            #expect(dependencies.count == iterators.count)
            let newIDs = Set(dependencies.keys).subtracting(registeredIDs)
            #expect(newIDs.count == 1)
            let subscriptionID = try #require(newIDs.first)
            registeredIDs.insert(subscriptionID)
            subscriptionByObservedID[id] = subscriptionID
            guard case .certifiedKeyDomains(let identity, let domains) = dependencies[subscriptionID] else {
                Issue.record("Expected an exact key dependency for observed id \(id).")
                continue
            }
            #expect(identity.databaseName == "memory")
            #expect(identity.schemaName == "main")
            #expect(identity.tableName == table.name)
            #expect(identity.tableOid > 0)
            let expectedDomains = try #require(
                ObservationKeyDomains(valuesByColumn: [idColumn: [.int32(id)]])
            )
            #expect(domains == expectedDomains)
            #expect(await coordinator.observationExecutionCountsForTesting[subscriptionID] == 1)
        }

        let initialExecutionCounts = await coordinator.observationExecutionCountsForTesting
        let initialNativeExecutionSum = initialExecutionCounts.values.reduce(0, +)
        #expect(await coordinator.subscriptionCountForTesting == 100)
        #expect(await coordinator.dependenciesForTesting.count == 100)
        #expect(initialExecutionCounts.count == 100)
        #expect(initialNativeExecutionSum == 100)
        #expect(subscriptionByObservedID.count == 100)
        #expect(subscriptionByObservedID.values.allSatisfy { initialExecutionCounts[$0] == 1 })
        #expect(await fixture.pool.activeLeaseCount == 0)
        #expect(await fixture.pool.queuedCheckoutWaiterCount == 0)
        #expect(await fixture.pool.materializedConnectionCount <= 2)

        let activePhase = try await fixture.database.connection { connection in
            let statement = try await connection.prepare { parameters in
                SQL.update(table)
                    .set[items: table.column("value") == parameters.parameter()]
                    .where(table.column("id") == parameters.parameter())
            }
            var irrelevantMutationCount = 0
            var relevantMutationCount = 0
            var publicationsWhile100Active = 0
            var matchedRouteCountSum = 0
            var actualReruns = 0
            var observedFinalValues: [Int32: Int32] = [:]

            for rawID in 101...612 {
                let id = Int32(rawID)
                #expect(await coordinator.armPublicationRouteCaptureForTesting())
                #expect(try await statement.execute(-id, id) == 1)
                let publication = try #require(
                    await coordinator.takePublicationRouteCaptureForTesting()
                )
                #expect(publication.kind == .certifiedKeyDomains)
                #expect(publication.matchingRouteCount == 0)
                irrelevantMutationCount += 1
                publicationsWhile100Active += 1
                matchedRouteCountSum += publication.matchingRouteCount
            }

            #expect(irrelevantMutationCount == 512)
            #expect(await coordinator.observationExecutionCountsForTesting == initialExecutionCounts)
            #expect(await coordinator.subscriptionCountForTesting == 100)
            #expect(await coordinator.dependenciesForTesting.count == 100)
            #expect(await fixture.pool.activeLeaseCount <= 2)
            #expect(await fixture.pool.queuedCheckoutWaiterCount == 0)
            #expect(await fixture.pool.materializedConnectionCount <= 2)

            for (index, id) in observedIDs.enumerated() {
                let updatedValue = id + 10_000
                #expect(await coordinator.armPublicationRouteCaptureForTesting())
                #expect(try await statement.execute(updatedValue, id) == 1)
                let publication = try #require(
                    await coordinator.takePublicationRouteCaptureForTesting()
                )
                #expect(publication.kind == .certifiedKeyDomains)
                #expect(publication.matchingRouteCount == 1)
                relevantMutationCount += 1
                publicationsWhile100Active += 1
                matchedRouteCountSum += publication.matchingRouteCount

                let changed = try #require(try await iterators[index].next())
                #expect(changed.rows.count == 1)
                #expect(changed.rows.first?["id"] == .int32(id))
                #expect(changed.rows.first?["value"] == .int32(updatedValue))
                observedFinalValues[id] = updatedValue
                let subscriptionID = try #require(subscriptionByObservedID[id])
                let executionCount = try #require(
                    await coordinator.observationExecutionCountsForTesting[subscriptionID]
                )
                #expect(executionCount == 2)
                actualReruns += executionCount - (initialExecutionCounts[subscriptionID] ?? 0)
                #expect(await coordinator.subscriptionCountForTesting == 100)
                #expect(await coordinator.dependenciesForTesting.count == 100)
                #expect(await fixture.pool.activeLeaseCount <= 2)
                #expect(await fixture.pool.queuedCheckoutWaiterCount == 0)
                #expect(await fixture.pool.materializedConnectionCount <= 2)
            }

            let finalExecutionCounts = await coordinator.observationExecutionCountsForTesting
            let finalNativeExecutionSum = finalExecutionCounts.values.reduce(0, +)
            let rerunsAvoidedFromDatabaseWideBaseline =
                (100 * publicationsWhile100Active) - matchedRouteCountSum
            #expect(irrelevantMutationCount == 512)
            #expect(relevantMutationCount == 100)
            #expect(publicationsWhile100Active == 612)
            #expect(matchedRouteCountSum == 100)
            #expect(initialNativeExecutionSum == 100)
            #expect(finalNativeExecutionSum == 200)
            #expect(actualReruns == 100)
            #expect(rerunsAvoidedFromDatabaseWideBaseline == 61_100)
            #expect(finalExecutionCounts.count == 100)
            #expect(subscriptionByObservedID.values.allSatisfy { finalExecutionCounts[$0] == 2 })
            #expect(await coordinator.subscriptionCountForTesting == 100)
            #expect(await coordinator.dependenciesForTesting.count == 100)
            #expect(await fixture.pool.activeLeaseCount <= 2)
            #expect(await fixture.pool.queuedCheckoutWaiterCount == 0)
            #expect(await fixture.pool.materializedConnectionCount <= 2)
            return (
                irrelevantMutationCount,
                relevantMutationCount,
                publicationsWhile100Active,
                matchedRouteCountSum,
                finalNativeExecutionSum,
                actualReruns,
                rerunsAvoidedFromDatabaseWideBaseline,
                observedFinalValues
            )
        }

        let irrelevantMutationCount = activePhase.0
        let relevantMutationCount = activePhase.1
        let publicationsWhile100Active = activePhase.2
        let matchedRouteCountSum = activePhase.3
        let finalNativeExecutionSum = activePhase.4
        let actualReruns = activePhase.5
        let rerunsAvoidedFromDatabaseWideBaseline = activePhase.6
        let observedFinalValues = activePhase.7
        let totalSuccessfulMutationPublications =
            zeroObservationPublicationCount + publicationsWhile100Active
        #expect(totalSuccessfulMutationPublications == 740)
        #expect(irrelevantMutationCount == 512)
        #expect(relevantMutationCount == 100)
        #expect(publicationsWhile100Active == 612)
        #expect(matchedRouteCountSum == 100)
        #expect(initialNativeExecutionSum == 100)
        #expect(finalNativeExecutionSum == 200)
        #expect(actualReruns == 100)
        #expect(rerunsAvoidedFromDatabaseWideBaseline == 61_100)

        let committed = try await fixture.database.connection { connection in
            try await connection.query(
                SQL.select(table.column("id"), table.column("value"))
                    .from(table)
                    .orderBy(table.column("id"))
            )
        }
        #expect(committed.rows.count == 612)
        var committedObservedValues: [Int32: Int32] = [:]
        for row in committed.rows {
            let id = try #require(row["id"]?.get(Int32.self))
            guard observedIDSet.contains(id) else { continue }
            let value = try #require(row["value"]?.get(Int32.self))
            committedObservedValues[id] = value
        }
        #expect(committedObservedValues == observedFinalValues)

        #expect(await coordinator.subscriptionCountForTesting == 100)
        #expect(await coordinator.dependenciesForTesting.count == 100)
        for iterator in iterators {
            iterator.cancelForTesting()
        }
        await coordinator.waitForSubscriptionCountForTesting(0)
        #expect(await coordinator.dependenciesForTesting.isEmpty)
        #expect(await fixture.pool.activeLeaseCount == 0)
        #expect(await fixture.pool.queuedCheckoutWaiterCount == 0)
        #expect(await fixture.pool.materializedConnectionCount <= 2)
        await coordinator.installTestControl(nil)
        try await fixture.pool.shutdown()
        didShutdown = true
    }
}
