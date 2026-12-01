@testable import Duck
import SQL
import Testing

private struct ObservationRelationRoutingFixture {
    let runtime: Database.Runtime
    let pool: ConnectionPool
}

private func relationRoutingTable(_ name: String) -> DB.Schema.Table {
    DB.Catalog("memory").schema("main").table(name)
}

private func makeRelationRoutingFixture(
    tables: [DB.Schema.Table]
) async throws -> ObservationRelationRoutingFixture {
    let runtime = try Database.Runtime()
    try await withRelationRoutingRuntimeConnection(runtime) { setup in
        for table in tables {
            try await setup.execute(
                SQL.create.table[any: table].tableDefinitions(
                    NewColumn("id", .integer),
                    NewColumn("value", .integer)
                )
            )
        }
    }
    let pool = try await runtime.canonicalPool()
    return ObservationRelationRoutingFixture(runtime: runtime, pool: pool)
}

private func withRelationRoutingRuntimeConnection<Result>(
    _ runtime: Database.Runtime,
    _ body: (Connection) async throws -> Result
) async throws -> Result {
    let connection = try runtime.connect()
    return try await body(connection)
}

private func insertRelationRoutingRow(
    _ id: Int32,
    value: Int32,
    into table: DB.Schema.Table
) -> any SQLable {
    SQL.insertInto(table, fields: "id", "value").values.values(id, value)
}

private func insertRelationRoutingRow(
    _ id: Int32,
    value: Int32,
    into table: DB.Table
) -> any SQLable {
    SQL.insertInto(table, fields: "id", "value").values.values(id, value)
}

private func selectRelationRoutingRows(
    from table: any SQLable
) -> any SQLable {
    SQL.select(DB.Column("id"), DB.Column("value")).from(table)
}

private func finishRelationRoutingObservations(
    _ iterators: [QueryObservation.AsyncIterator],
    fixture: ObservationRelationRoutingFixture,
    control: ObservationRefreshTestControl
) async throws {
    for iterator in iterators {
        iterator.cancelForTesting()
    }
    await control.resumeAll()
    await fixture.runtime.observationCoordinator.waitForSubscriptionCountForTesting(0)
    await fixture.runtime.observationCoordinator.installTestControl(nil)
    try await fixture.pool.shutdown()
}

private struct RelationRoutingEventReader {
    private var iterator: AsyncStream<ObservationRefreshCheckpoint>.Iterator

    init(_ stream: AsyncStream<ObservationRefreshCheckpoint>) {
        iterator = stream.makeAsyncIterator()
    }

    mutating func next() async throws -> ObservationRefreshCheckpoint {
        try #require(await iterator.next())
    }

    mutating func next(
        phase: ObservationRefreshCheckpointPhase
    ) async throws -> ObservationRefreshCheckpoint {
        while true {
            let checkpoint = try await next()
            if checkpoint.phase == phase {
                return checkpoint
            }
        }
    }
}

private actor RelationRoutingGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var resumeContinuation: CheckedContinuation<Void, Never>?
    private var didReach = false
    private var observedInvalidation: ObservationInvalidation?

    func pause(_ invalidation: ObservationInvalidation) async {
        didReach = true
        observedInvalidation = invalidation
        let currentWaiters = waiters
        waiters.removeAll()
        for waiter in currentWaiters {
            waiter.resume()
        }
        await withCheckedContinuation { continuation in
            resumeContinuation = continuation
        }
    }

    func waitUntilReached() async {
        guard !didReach else {
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func resume() {
        let continuation = resumeContinuation
        resumeContinuation = nil
        continuation?.resume()
    }

    func invalidation() -> ObservationInvalidation? {
        observedInvalidation
    }
}

@Suite("ObservationRelationRoutingTests")
struct ObservationRelationRoutingTests {
    @Test("Certified unrelated mutation executes zero observation SQL and relevant mutation converges")
    func unrelatedRelationSkipsAndRelevantRelationRefreshes() async throws {
        let tableA = relationRoutingTable("d4_relation_a")
        let tableB = relationRoutingTable("d4_relation_b")
        let fixture = try await makeRelationRoutingFixture(tables: [tableA, tableB])
        let coordinator = fixture.runtime.observationCoordinator
        let control = ObservationRefreshTestControl()
        await coordinator.installTestControl(control)

        let observation = try fixture.runtime.observe(selectRelationRoutingRows(from: tableA))
        var iterator = observation.makeAsyncIterator()
        let initial = try #require(try await iterator.next())
        #expect(initial.rows.isEmpty)

        let dependencies = await coordinator.dependenciesForTesting
        let subscriptionID = try #require(dependencies.keys.first)
        guard case .certifiedRelation(let identity) = dependencies[subscriptionID] else {
            Issue.record("Expected the fully-qualified base-table observation to be certified.")
            return
        }
        #expect(identity.databaseName == "memory")
        #expect(identity.schemaName == "main")
        #expect(identity.tableName == "d4_relation_a")
        #expect(identity.tableOid > 0)
        #expect(await coordinator.observationExecutionCountsForTesting[subscriptionID] == 1)

        #expect(await coordinator.armPublicationRouteCaptureForTesting())
        _ = try await fixture.pool.connection { connection in
            try await connection.execute(insertRelationRoutingRow(1, value: 10, into: tableB))
        }
        let unrelatedPublication = try #require(
            await coordinator.takePublicationRouteCaptureForTesting()
        )
        #expect(unrelatedPublication.kind == .certifiedKeyDomains)
        #expect(unrelatedPublication.matchingRouteCount == 0)
        #expect(await coordinator.observationExecutionCountsForTesting[subscriptionID] == 1)

        #expect(await coordinator.armPublicationRouteCaptureForTesting())
        _ = try await fixture.pool.connection { connection in
            try await connection.execute(insertRelationRoutingRow(2, value: 20, into: tableA))
        }
        let relevantPublication = try #require(
            await coordinator.takePublicationRouteCaptureForTesting()
        )
        #expect(relevantPublication.kind == .certifiedKeyDomains)
        #expect(relevantPublication.matchingRouteCount == 1)

        let converged = try #require(try await iterator.next())
        #expect(converged.rows.count == 1)
        #expect(converged.rows.first?["id"] == .int32(2))
        #expect(converged.rows.first?["value"] == .int32(20))
        #expect(await coordinator.observationExecutionCountsForTesting[subscriptionID] == 2)

        try await finishRelationRoutingObservations([iterator], fixture: fixture, control: control)
    }

    @Test("Unqualified and schema-only reads and writes remain database-wide")
    func partialRelationsStayDatabaseWide() async throws {
        let tableA = relationRoutingTable("d4_partial_a")
        let tableB = relationRoutingTable("d4_partial_b")
        let fixture = try await makeRelationRoutingFixture(tables: [tableA, tableB])
        let coordinator = fixture.runtime.observationCoordinator
        let control = ObservationRefreshTestControl()
        await coordinator.installTestControl(control)
        var events = RelationRoutingEventReader(await control.events())

        let unqualifiedA = DB.Table("d4_partial_a")
        let schemaOnlyA = DB.Schema("main").table("d4_partial_a")
        let observations = [
            try fixture.runtime.observe(selectRelationRoutingRows(from: unqualifiedA)),
            try fixture.runtime.observe(selectRelationRoutingRows(from: schemaOnlyA))
        ]
        var iterators = observations.map { $0.makeAsyncIterator() }
        for index in iterators.indices {
            var iterator = iterators[index]
            #expect(try #require(try await iterator.next()).rows.isEmpty)
            iterators[index] = iterator
        }

        let dependencies = await coordinator.dependenciesForTesting
        #expect(dependencies.count == 2)
        let subscriptionIDs = Set(dependencies.keys)
        #expect(dependencies.values.allSatisfy { $0 == .database })
        let initialExecutionCounts = await coordinator.observationExecutionCountsForTesting
        #expect(subscriptionIDs.allSatisfy { initialExecutionCounts[$0] == 1 })

        #expect(await coordinator.armPublicationRouteCaptureForTesting())
        _ = try await fixture.pool.connection { connection in
            try await connection.execute(insertRelationRoutingRow(1, value: 10, into: tableB))
        }
        let certifiedUnrelatedWrite = try #require(
            await coordinator.takePublicationRouteCaptureForTesting()
        )
        #expect(certifiedUnrelatedWrite.kind == .certifiedKeyDomains)
        #expect(certifiedUnrelatedWrite.matchingRouteCount == 2)
        let afterCertifiedWrite = try await events.next(phase: .afterRefreshBeforeLeaseReturn)
        let afterCertifiedWrite2 = try await events.next(phase: .afterRefreshBeforeLeaseReturn)
        #expect(Set([afterCertifiedWrite.subscriptionID, afterCertifiedWrite2.subscriptionID]) == subscriptionIDs)

        #expect(await coordinator.armPublicationRouteCaptureForTesting())
        _ = try await fixture.pool.connection { connection in
            try await connection.execute(insertRelationRoutingRow(
                2,
                value: 20,
                into: DB.Table("d4_partial_b")
            ))
        }
        let unqualifiedWrite = try #require(await coordinator.takePublicationRouteCaptureForTesting())
        #expect(unqualifiedWrite.kind == .database)
        #expect(unqualifiedWrite.matchingRouteCount == 2)
        _ = try await events.next(phase: .afterRefreshBeforeLeaseReturn)
        _ = try await events.next(phase: .afterRefreshBeforeLeaseReturn)

        #expect(await coordinator.armPublicationRouteCaptureForTesting())
        _ = try await fixture.pool.connection { connection in
            try await connection.execute(insertRelationRoutingRow(
                3,
                value: 30,
                into: DB.Schema("main").table("d4_partial_b")
            ))
        }
        let schemaOnlyWrite = try #require(await coordinator.takePublicationRouteCaptureForTesting())
        #expect(schemaOnlyWrite.kind == .database)
        #expect(schemaOnlyWrite.matchingRouteCount == 2)
        _ = try await events.next(phase: .afterRefreshBeforeLeaseReturn)
        _ = try await events.next(phase: .afterRefreshBeforeLeaseReturn)

        let finalExecutionCounts = await coordinator.observationExecutionCountsForTesting
        #expect(subscriptionIDs.allSatisfy { finalExecutionCounts[$0] == 4 })
        let finalDependencies = await coordinator.dependenciesForTesting
        #expect(finalDependencies.values.allSatisfy { $0 == .database })

        try await finishRelationRoutingObservations(iterators, fixture: fixture, control: control)
    }

    @Test("Unsupported live read shapes stay database-wide and preserving JOIN stays untainted")
    func unsupportedReadsStayDatabaseWide() async throws {
        let tableA = relationRoutingTable("d4_unsupported_a")
        let tableB = relationRoutingTable("d4_unsupported_b")
        let fixture = try await makeRelationRoutingFixture(tables: [tableA, tableB])
        let view = DB.Object("d4_unsupported_view")
        _ = try await withRelationRoutingRuntimeConnection(fixture.runtime) { setup in
            try await setup.execute(
                SQL.create.view[any: view].as.select(tableA.column("id")).from(tableA)
            )
        }

        let join = SQL.select(tableA.column("id"))
            .from(tableA)
            .join(.inner, tableB, on: tableA.column("id") == tableB.column("id"))
        let joinSnapshot = try PreparedQuerySnapshot(join)
        guard case .complete(let joinSemantics) = joinSnapshot.preparationTrace else {
            Issue.record("Expected complete preserving semantics for the canonical JOIN.")
            return
        }
        #expect(joinSemantics.connectionContext == .preserving)
        #expect(joinSemantics.statement == .unavailable)

        let (directRefresh, wasTainted) = try await withRelationRoutingRuntimeConnection(fixture.runtime) { connection in
            let refresh = try await connection.refreshObservation(joinSnapshot)
            let tainted = await connection.runtime.isCatalogCoreTaintedForTesting()
            return (refresh, tainted)
        }
        #expect(directRefresh.relationCandidate == nil)
        #expect(wasTainted == false)

        let sequences = Fn.build(.custom("duckdb_sequences"), body: [])
        let queries: [any SQLable] = [
            join,
            SQL.select(DB.Column("id")).from(DB.Object("d4_unsupported_view")),
            SQL.select(DB.Column("sequence_name")).from(sequences),
            SQL.select(tableA.column("id")).from(tableA)
                .where(tableA.column("id") != Int32(99)),
            SQL.select(Fn.count(tableA.column("id")) => "count").from(tableA),
            SQL.select(Int32(42) => "value"),
            SQL.select(DB.Column("last_value")).from(
                Fn.build(.custom("duckdb_sequences"), body: [])
            )
        ]

        let coordinator = fixture.runtime.observationCoordinator
        let control = ObservationRefreshTestControl()
        await coordinator.installTestControl(control)
        var iterators: [QueryObservation.AsyncIterator] = []
        for query in queries {
            iterators.append(try fixture.runtime.observe(query).makeAsyncIterator())
        }
        for index in iterators.indices {
            var iterator = iterators[index]
            _ = try #require(try await iterator.next())
            iterators[index] = iterator
        }
        let dependencies = await coordinator.dependenciesForTesting
        #expect(dependencies.count == queries.count)
        #expect(dependencies.values.allSatisfy { $0 == .database })
        try await finishRelationRoutingObservations(iterators, fixture: fixture, control: control)
    }

    @Test("Trigger, DEFAULT, generated, and CHECK targets publish database-wide; trigger effects converge")
    func mutationEffectFallbacksRemainDatabaseWide() async throws {
        let source = relationRoutingTable("d4_trigger_source")
        let sink = relationRoutingTable("d4_trigger_sink")
        let defaults = relationRoutingTable("d4_default_target")
        let generated = relationRoutingTable("d4_generated_target")
        let checked = relationRoutingTable("d4_check_target")
        let runtime = try Database.Runtime()
        try await withRelationRoutingRuntimeConnection(runtime) { setup in
            for table in [source, sink] {
                try await setup.execute(
                    SQL.create.table[any: table].tableDefinitions(
                        NewColumn("id", .integer),
                        NewColumn("value", .integer)
                    )
                )
            }
            try await setup.execute(
                SQL.create.table[any: defaults].tableDefinitions(
                    NewColumn("id", .integer),
                    NewColumn("value", .integer).constraint(expression: SQL.raw("DEFAULT 7"))
                )
            )
            try await setup.execute(SQL.raw(
                "CREATE TABLE memory.main.d4_generated_target (id INTEGER, derived INTEGER GENERATED ALWAYS AS (id + 1))"
            ))
            try await setup.execute(
                SQL.create.table[any: checked].tableDefinitions(
                    NewColumn("id", .integer).check(SQL.raw("id > 0"))
                )
            )
            try await setup.execute(SQL.raw(
                "CREATE TRIGGER d4_copy_source AFTER INSERT ON memory.main.d4_trigger_source FOR EACH ROW INSERT INTO memory.main.d4_trigger_sink VALUES (new.id, new.value)"
            ))
        }
        let pool = try await runtime.canonicalPool()
        let coordinator = runtime.observationCoordinator
        let control = ObservationRefreshTestControl()
        await coordinator.installTestControl(control)

        let observation = try runtime.observe(selectRelationRoutingRows(from: sink))
        var iterator = observation.makeAsyncIterator()
        #expect(try #require(try await iterator.next()).rows.isEmpty)
        let dependencySnapshot = await coordinator.dependenciesForTesting
        let subscriptionID = try #require(dependencySnapshot.keys.first)
        guard case .certifiedRelation = dependencySnapshot[subscriptionID] else {
            Issue.record("Expected the trigger-effect observation to certify its sink table.")
            return
        }

        #expect(await coordinator.armPublicationRouteCaptureForTesting())
        _ = try await pool.connection { connection in
            try await connection.execute(insertRelationRoutingRow(41, value: 410, into: source))
        }
        let triggerPublication = try #require(
            await coordinator.takePublicationRouteCaptureForTesting()
        )
        #expect(triggerPublication.kind == .database)
        #expect(triggerPublication.matchingRouteCount == 1)
        let triggerResult = try #require(try await iterator.next())
        #expect(triggerResult.rows.count == 1)
        #expect(triggerResult.rows.first?["id"] == .int32(41))
        #expect(triggerResult.rows.first?["value"] == .int32(410))
        #expect(await coordinator.observationExecutionCountsForTesting[subscriptionID] == 2)

        iterator.cancelForTesting()
        await coordinator.waitForSubscriptionCountForTesting(0)

        #expect(await coordinator.armPublicationRouteCaptureForTesting())
        _ = try await pool.connection { connection in
            try await connection.execute(SQL.insertInto(defaults, fields: "id", "value").values.values(
                Int32(1), Int32(10)
            ))
        }
        let defaultPublication = try #require(await coordinator.takePublicationRouteCaptureForTesting())
        #expect(defaultPublication.kind == .database)

        #expect(await coordinator.armPublicationRouteCaptureForTesting())
        _ = try await pool.connection { connection in
            try await connection.execute(SQL.insertInto(generated, fields: "id").values.values(Int32(2)))
        }
        let generatedPublication = try #require(await coordinator.takePublicationRouteCaptureForTesting())
        #expect(generatedPublication.kind == .database)

        #expect(await coordinator.armPublicationRouteCaptureForTesting())
        _ = try await pool.connection { connection in
            try await connection.execute(SQL.insertInto(checked, fields: "id").values.values(Int32(3)))
        }
        let checkPublication = try #require(await coordinator.takePublicationRouteCaptureForTesting())
        #expect(checkPublication.kind == .database)

        await coordinator.installTestControl(nil)
        try await pool.shutdown()
    }

    @Test("Epoch advancement alone does not wake; actual DDL publishes and refreshes")
    func epochAdvanceAloneDoesNotPublish() async throws {
        let table = relationRoutingTable("d4_epoch_observed")
        let fixture = try await makeRelationRoutingFixture(tables: [table])
        let coordinator = fixture.runtime.observationCoordinator
        let control = ObservationRefreshTestControl()
        await coordinator.installTestControl(control)
        var events = RelationRoutingEventReader(await control.events())

        let observation = try fixture.runtime.observe(selectRelationRoutingRows(from: table))
        var iterator = observation.makeAsyncIterator()
        _ = try #require(try await iterator.next())
        let dependencies = await coordinator.dependenciesForTesting
        let subscriptionID = try #require(dependencies.keys.first)
        #expect(await coordinator.observationExecutionCountsForTesting[subscriptionID] == 1)

        let token = await coordinator.enterCatalogUncertainty()
        #expect(await coordinator.releaseCatalogUncertainty(token))
        #expect(await coordinator.observationExecutionCountsForTesting[subscriptionID] == 1)

        #expect(await coordinator.armPublicationRouteCaptureForTesting())
        _ = try await withRelationRoutingRuntimeConnection(fixture.runtime) { ddl in
            try await ddl.execute(SQL.raw("CREATE TABLE memory.main.d4_epoch_extra (id INTEGER)"))
        }
        let ddlPublication = try #require(await coordinator.takePublicationRouteCaptureForTesting())
        #expect(ddlPublication.kind == .database)
        #expect(ddlPublication.matchingRouteCount == 1)
        let refreshEvent = try await events.next()
        #expect(refreshEvent.subscriptionID == subscriptionID)
        #expect(await coordinator.observationExecutionCountsForTesting[subscriptionID] == 2)

        try await finishRelationRoutingObservations([iterator], fixture: fixture, control: control)
    }

    @Test("A DDL epoch change rejects an observation candidate before post-lease installation")
    func staleObservationCandidateIsRejectedAfterDDL() async throws {
        let table = relationRoutingTable("d4_observation_race")
        let fixture = try await makeRelationRoutingFixture(tables: [table])
        let coordinator = fixture.runtime.observationCoordinator
        let control = ObservationRefreshTestControl()
        await coordinator.installTestControl(control)
        var events = RelationRoutingEventReader(await control.events())

        let observation = try fixture.runtime.observe(selectRelationRoutingRows(from: table))
        var iterator = observation.makeAsyncIterator()
        _ = try #require(try await iterator.next())
        let subscriptions = await coordinator.dependenciesForTesting
        let subscriptionID = try #require(subscriptions.keys.first)
        guard case .certifiedRelation(let originalIdentity) = subscriptions[subscriptionID] else {
            Issue.record("Expected initial relation certification before the race.")
            return
        }

        await control.pauseNext(.afterRefreshBeforeLeaseReturn)
        await control.pauseNext(.afterLeaseReturnBeforeNarrowing)
        await coordinator.invalidate(.database)
        let proved = try await events.next()
        #expect(proved.phase == .afterRefreshBeforeLeaseReturn)
        let staleCandidate = try #require(proved.refresh.relationCandidate)
        #expect(staleCandidate.identity == originalIdentity)

        _ = try await withRelationRoutingRuntimeConnection(fixture.runtime) { ddl in
            try await ddl.execute(SQL.raw("CREATE TABLE memory.main.d4_observation_race_ddl (id INTEGER)"))
        }
        let currentEpoch = try #require(await coordinator.captureCleanCatalogEpoch())
        #expect(currentEpoch != staleCandidate.expectedEpoch)

        #expect(await coordinator.installObservationDependency(
            subscriptionID: subscriptionID,
            candidate: staleCandidate
        ) == false)
        #expect(await coordinator.dependenciesForTesting[subscriptionID] == .database)

        await control.resumeAll()
        let returned = try await events.next()
        #expect(returned.phase == .afterLeaseReturnBeforeNarrowing)
        #expect(await fixture.pool.activeLeaseCount == 0)
        await control.resumeAll()

        let nextProof = try await events.next()
        #expect(nextProof.phase == .afterRefreshBeforeLeaseReturn)
        #expect(nextProof.refresh.relationCandidate?.expectedEpoch == currentEpoch)
        await control.resumeAll()
        _ = try await events.next()

        try await finishRelationRoutingObservations([iterator], fixture: fixture, control: control)
    }

    @Test("A DDL after mutation proof broadens publication atomically")
    func staleMutationCandidatePublishesDatabase() async throws {
        let table = relationRoutingTable("d4_mutation_race")
        let fixture = try await makeRelationRoutingFixture(tables: [table])
        let coordinator = fixture.runtime.observationCoordinator
        let control = ObservationRefreshTestControl()
        await coordinator.installTestControl(control)
        let registration = await coordinator.register(initial: .database)
        let gate = RelationRoutingGate()
        await coordinator.installInvalidationTestHookForTesting { invalidation in
            await gate.pause(invalidation)
        }

        let mutation = Task {
            try await fixture.pool.connection { connection in
                try await connection.execute(insertRelationRoutingRow(9, value: 90, into: table))
            }
        }
        await gate.waitUntilReached()

        _ = try await withRelationRoutingRuntimeConnection(fixture.runtime) { ddl in
            try await ddl.execute(SQL.raw("CREATE TABLE memory.main.d4_mutation_race_ddl (id INTEGER)"))
        }

        #expect(await coordinator.armPublicationRouteCaptureForTesting())
        await gate.resume()
        _ = try await mutation.value
        if case .certifiedKeyDomains? = await gate.invalidation() {
            #expect(Bool(true))
        } else {
            Issue.record("Expected the pre-publication mutation candidate to be certified.")
        }
        let publication = try #require(await coordinator.takePublicationRouteCaptureForTesting())
        #expect(publication.kind == .database)
        #expect(publication.matchingRouteCount == 1)

        await coordinator.unregister(registration.id)
        await coordinator.installTestControl(nil)
        try await fixture.pool.shutdown()
    }
}
