@testable import Duck
import SQL
import Testing

private struct D7StatementPrecisionFixture {
    let runtime: Database.Runtime
    let pool: ConnectionPool
    let table: DB.Schema.Table
}

private func d7StatementPrecisionTable(_ name: String) -> DB.Schema.Table {
    DB.Catalog("memory").schema("main").table(name)
}

private func makeD7StatementPrecisionFixture(
    _ name: String
) async throws -> D7StatementPrecisionFixture {
    let runtime = try Database.Runtime()
    let setup = try runtime.connect()
    let table = d7StatementPrecisionTable(name)
    try await setup.execute(
        SQL.create.table[any: table].tableDefinitions(
            NewColumn("id", .integer),
            NewColumn("tenant", .integer),
            NewColumn("value", .integer)
        )
    )
    let pool = try await runtime.canonicalPool()
    return D7StatementPrecisionFixture(runtime: runtime, pool: pool, table: table)
}

private func d7StatementPrecisionInsert(
    _ id: Int32,
    tenant: Int32 = 1,
    value: Int32 = 0,
    into table: DB.Schema.Table
) -> any SQLable {
    SQL.insertInto(table, fields: "id", "tenant", "value")
        .values.values(id, tenant, value)
}

private func d7StatementPrecisionSelect(
    from table: DB.Schema.Table,
    id: Int32,
    tenant: Int32? = nil
) -> any SQLable {
    let selection = SQL.select(table.column("id"), table.column("tenant"), table.column("value"))
        .from(table)
    if let tenant {
        return selection.where(
            (table.column("id") == id) && (table.column("tenant") == tenant)
        )
    }
    return selection.where(table.column("id") == id)
}

private func d7StatementPrecisionRelationKey(
    for table: DB.Schema.Table
) throws -> ObservationRelationLookupKey {
    let snapshot = try PreparedQuerySnapshot(
        SQL.select(table.column("id")).from(table)
    )
    guard case .complete(let semantics) = snapshot.preparationTrace,
          case .directSelect(let select) = semantics.statement,
          let key = ObservationRelationLookupKey(relationReference: select.relation) else {
        throw DatabaseError.invalidResult("Expected a fully-qualified relation key for the Statement precision test.")
    }
    return key
}

private func finishD7StatementPrecisionObservations(
    _ iterators: [QueryObservation.AsyncIterator],
    fixture: D7StatementPrecisionFixture,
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

@Test("Repeated logical Statement Parameter binds the current value into every native slot")
func repeatedStatementParameterBindsCurrentValueOnEveryExecution() async throws {
    let connection = try Database.Runtime().connect()
    let statement = try await connection.prepare { parameters in
        let value = parameters.parameter()
        return SQL.select(
            Fn.cast(value, .integer) => "first",
            Fn.cast(value, .integer) => "second"
        )
    }

    for value: Int32 in [37, 91] {
        let result = try await statement.query(value)
        let row = try #require(result.rows.first)
        #expect(row["first"] == .int32(value))
        #expect(row["second"] == .int32(value))
    }
}

@Test("Same ordinary Statement routes each execution's current key value")
func ordinaryStatementUsesEachCurrentDynamicKey() async throws {
    let fixture = try await makeD7StatementPrecisionFixture("d7_statement_current_key")
    let setup = try fixture.runtime.connect()
    let idA: Int32 = 41
    let idB: Int32 = 42
    try await setup.execute(d7StatementPrecisionInsert(idA, into: fixture.table))
    try await setup.execute(d7StatementPrecisionInsert(idB, into: fixture.table))

    let statementConnection = try fixture.runtime.connect()
    let statement = try await statementConnection.prepare { parameters in
        SQL.delete(from: fixture.table).where(fixture.table.column("id") == parameters.parameter())
    }
    #expect(await statementConnection.preparedStatementBindingLayout(statement.id) == [.dynamic(0)])

    let coordinator = fixture.runtime.observationCoordinator
    let control = ObservationRefreshTestControl()
    await coordinator.installTestControl(control)
    let observation = try fixture.runtime.observe(
        d7StatementPrecisionSelect(from: fixture.table, id: idA)
    )
    var iterator = observation.makeAsyncIterator()
    #expect(try await iterator.next()?.rows.first?["id"] == .int32(idA))
    let subscriptionID = try #require((await coordinator.dependenciesForTesting).keys.first)
    #expect(await coordinator.observationExecutionCountsForTesting[subscriptionID] == 1)

    #expect(await coordinator.armPublicationRouteCaptureForTesting())
    #expect(try await statement.execute(idB) == 1)
    let unrelated = try #require(await coordinator.takePublicationRouteCaptureForTesting())
    #expect(unrelated.kind == .certifiedKeyDomains)
    #expect(unrelated.matchingRouteCount == 0)
    #expect(await coordinator.observationExecutionCountsForTesting[subscriptionID] == 1)

    #expect(await coordinator.armPublicationRouteCaptureForTesting())
    #expect(try await statement.execute(idA) == 1)
    let relevant = try #require(await coordinator.takePublicationRouteCaptureForTesting())
    #expect(relevant.kind == .certifiedKeyDomains)
    #expect(relevant.matchingRouteCount == 1)
    #expect(try await iterator.next()?.rows.isEmpty == true)
    #expect(await coordinator.observationExecutionCountsForTesting[subscriptionID] == 2)

    try await finishD7StatementPrecisionObservations([iterator], fixture: fixture, control: control)
}

@Test("Statement candidate combines fixed key domains with the current dynamic slot")
func statementFixedAndDynamicKeyDomainsRouteIndependently() async throws {
    let fixture = try await makeD7StatementPrecisionFixture("d7_statement_fixed_dynamic")
    let setup = try fixture.runtime.connect()
    let idB: Int32 = 51
    let idC: Int32 = 52
    let fixedTenant: Int32 = 7
    let otherTenant: Int32 = 8
    for (id, tenant) in [(idB, fixedTenant), (idB, otherTenant), (idC, fixedTenant)] {
        try await setup.execute(
            d7StatementPrecisionInsert(id, tenant: tenant, into: fixture.table)
        )
    }

    let statementConnection = try fixture.runtime.connect()
    let statement = try await statementConnection.prepare { parameters in
        SQL
            .update(fixture.table)
            .set[items: fixture.table.column("value") == Int32(99)]
            .where(
                (fixture.table.column("tenant") == fixedTenant)
                    && (fixture.table.column("id") == parameters.parameter())
            )
    }
    #expect(
        await statementConnection.preparedStatementBindingLayout(statement.id)
            == [.fixed(.int32(99)), .fixed(.int32(fixedTenant)), .dynamic(0)]
    )

    let coordinator = fixture.runtime.observationCoordinator
    let control = ObservationRefreshTestControl()
    await coordinator.installTestControl(control)
    let observationB = try fixture.runtime.observe(
        d7StatementPrecisionSelect(from: fixture.table, id: idB, tenant: fixedTenant)
    )
    let observationWrongTenant = try fixture.runtime.observe(
        d7StatementPrecisionSelect(from: fixture.table, id: idB, tenant: otherTenant)
    )
    let observationC = try fixture.runtime.observe(
        d7StatementPrecisionSelect(from: fixture.table, id: idC, tenant: fixedTenant)
    )
    var iteratorB = observationB.makeAsyncIterator()
    var iteratorWrongTenant = observationWrongTenant.makeAsyncIterator()
    var iteratorC = observationC.makeAsyncIterator()
    #expect(try await iteratorB.next()?.rows.first?["tenant"] == .int32(fixedTenant))
    #expect(try await iteratorWrongTenant.next()?.rows.first?["tenant"] == .int32(otherTenant))
    #expect(try await iteratorC.next()?.rows.first?["tenant"] == .int32(fixedTenant))

    let subscriptionIDs = await coordinator.dependenciesForTesting.keys
    #expect(subscriptionIDs.count == 3)
    let countsBefore = await coordinator.observationExecutionCountsForTesting
    #expect(countsBefore.values.sorted() == [1, 1, 1])

    #expect(await coordinator.armPublicationRouteCaptureForTesting())
    #expect(try await statement.execute(idB) == 1)
    let publicationB = try #require(await coordinator.takePublicationRouteCaptureForTesting())
    #expect(publicationB.kind == .certifiedKeyDomains)
    #expect(publicationB.matchingRouteCount == 1)
    #expect(try await iteratorB.next()?.rows.first?["value"] == .int32(99))
    let countsAfterB = await coordinator.observationExecutionCountsForTesting
    #expect(countsAfterB.values.sorted() == [1, 1, 2])

    #expect(await coordinator.armPublicationRouteCaptureForTesting())
    #expect(try await statement.execute(idC) == 1)
    let publicationC = try #require(await coordinator.takePublicationRouteCaptureForTesting())
    #expect(publicationC.kind == .certifiedKeyDomains)
    #expect(publicationC.matchingRouteCount == 1)
    #expect(try await iteratorC.next()?.rows.first?["value"] == .int32(99))
    let countsAfterC = await coordinator.observationExecutionCountsForTesting
    #expect(countsAfterC.values.sorted() == [1, 2, 2])

    try await finishD7StatementPrecisionObservations(
        [iteratorB, iteratorWrongTenant, iteratorC],
        fixture: fixture,
        control: control
    )
}

@Test("Dynamic type mismatch broadens only that Statement execution")
func statementDynamicTypeMismatchFallsBackAndRecovers() async throws {
    let fixture = try await makeD7StatementPrecisionFixture("d7_statement_type_recovery")
    let setup = try fixture.runtime.connect()
    for id: Int32 in [61, 62, 63] {
        try await setup.execute(d7StatementPrecisionInsert(id, into: fixture.table))
    }

    let statementConnection = try fixture.runtime.connect()
    let statement = try await statementConnection.prepare { parameters in
        SQL.delete(from: fixture.table).where(fixture.table.column("id") == parameters.parameter())
    }
    let coordinator = fixture.runtime.observationCoordinator
    let control = ObservationRefreshTestControl()
    await coordinator.installTestControl(control)
    let observation = try fixture.runtime.observe(
        d7StatementPrecisionSelect(from: fixture.table, id: 61)
    )
    var iterator = observation.makeAsyncIterator()
    #expect(try await iterator.next()?.rows.first?["id"] == .int32(61))

    #expect(await coordinator.armPublicationRouteCaptureForTesting())
    #expect(try await statement.execute(Int32(61)) == 1)
    let exact = try #require(await coordinator.takePublicationRouteCaptureForTesting())
    #expect(exact.kind == .certifiedKeyDomains)
    #expect(exact.matchingRouteCount == 1)
    #expect(try await iterator.next()?.rows.isEmpty == true)

    #expect(await coordinator.armPublicationRouteCaptureForTesting())
    #expect(try await statement.execute(Int64(62)) == 1)
    let mismatch = try #require(await coordinator.takePublicationRouteCaptureForTesting())
    #expect(mismatch.kind == .database)
    #expect(mismatch.matchingRouteCount == 1)

    iterator.cancelForTesting()
    await coordinator.waitForSubscriptionCountForTesting(0)
    let recoveryObservation = try fixture.runtime.observe(
        d7StatementPrecisionSelect(from: fixture.table, id: 63)
    )
    var recoveryIterator = recoveryObservation.makeAsyncIterator()
    #expect(try await recoveryIterator.next()?.rows.first?["id"] == .int32(63))

    #expect(await coordinator.armPublicationRouteCaptureForTesting())
    #expect(try await statement.execute(Int32(63)) == 1)
    let recovered = try #require(await coordinator.takePublicationRouteCaptureForTesting())
    #expect(recovered.kind == .certifiedKeyDomains)
    #expect(recovered.matchingRouteCount == 1)
    #expect(try await recoveryIterator.next()?.rows.isEmpty == true)
    let counts = await coordinator.observationExecutionCountsForTesting
    #expect(counts.values.sorted() == [2])

    try await finishD7StatementPrecisionObservations(
        [recoveryIterator],
        fixture: fixture,
        control: control
    )
}

@Test("Statement.query RETURNING publishes the direct DML candidate")
func statementQueryReturningUsesNativeMutationTruth() async throws {
    let fixture = try await makeD7StatementPrecisionFixture("d7_statement_returning")
    let statementConnection = try fixture.runtime.connect()
    let id: Int32 = 71
    let statement = try await statementConnection.prepare { parameters in
        SQL
            .insertInto(fixture.table, fields: "id", "value")
            .values.values(parameters.parameter(), parameters.parameter())
            .returning.asterisk
    }
    #expect(
        await statementConnection.preparedStatementBindingLayout(statement.id)
            == [.dynamic(0), .dynamic(1)]
    )
    let returningSnapshot = try PreparedQuerySnapshot(
        SQL
            .insertInto(fixture.table, fields: "id", "value")
            .values.values(Int32(71), Int32(70))
            .returning.asterisk
    )
    if case .complete(let semantics) = returningSnapshot.preparationTrace {
        #expect(semantics.preparedBindingCount == returningSnapshot.bindings.count)
        if case .directInsert(let insert) = semantics.statement {
            #expect(insert.values.compactMap(\.bindingIndex) == [0, 1])
        } else {
            Issue.record("Expected RETURNING preparation trace to retain direct INSERT semantics.")
        }
    } else {
        Issue.record("Expected a complete RETURNING preparation trace.")
    }

    let coordinator = fixture.runtime.observationCoordinator
    let control = ObservationRefreshTestControl()
    await coordinator.installTestControl(control)
    let observation = try fixture.runtime.observe(
        d7StatementPrecisionSelect(from: fixture.table, id: id)
    )
    var iterator = observation.makeAsyncIterator()
    #expect(try await iterator.next()?.rows.isEmpty == true)

    #expect(await coordinator.armPublicationRouteCaptureForTesting())
    let returned = try await statement.query(id, Int32(70))
    #expect(returned.rows.first?["id"] == .int32(id))
    let publication = try #require(await coordinator.takePublicationRouteCaptureForTesting())
    #expect(publication.kind == .certifiedKeyDomains)
    #expect(publication.matchingRouteCount == 1)
    #expect(try await iterator.next()?.rows.first?["id"] == .int32(id))

    try await finishD7StatementPrecisionObservations([iterator], fixture: fixture, control: control)
}

@Test("Target trigger installed after prepare causes a real prepared rebind and global publication")
func statementPreparedBeforeTargetTriggerFallsBackAfterRebind() async throws {
    let runtime = try Database.Runtime()
    let target = d7StatementPrecisionTable("d7_statement_trigger_target")
    let side = d7StatementPrecisionTable("d7_statement_trigger_side")
    let setup = try runtime.connect()
    try await setup.execute(
        SQL.create.table[any: target].tableDefinitions(
            NewColumn("id", .integer).primaryKey(),
            NewColumn("value", .integer)
        )
    )
    try await setup.execute(
        SQL.create.table[any: side].tableDefinitions(NewColumn("id", .integer))
    )

    let statementConnection = try runtime.connect()
    let statement = try await statementConnection.prepare { parameters in
        SQL
            .insertInto(target, fields: "id", "value")
            .values.values(parameters.parameter(), parameters.parameter())
    }

    let triggerConnection = try runtime.connect()
    try await triggerConnection.execute(
        SQL.raw(
            "CREATE TRIGGER d7_statement_copy AFTER INSERT ON d7_statement_trigger_target "
                + "FOR EACH ROW INSERT INTO d7_statement_trigger_side VALUES (NEW.id)"
        )
    )

    let coordinator = runtime.observationCoordinator
    let control = ObservationRefreshTestControl()
    await coordinator.installTestControl(control)
    let sideObservation = try runtime.observe(SQL.select(side.column("id")).from(side))
    var sideIterator = sideObservation.makeAsyncIterator()
    #expect(try await sideIterator.next()?.rows.isEmpty == true)

    #expect(await coordinator.armPublicationRouteCaptureForTesting())
    #expect(try await statement.execute(Int32(72), Int32(720)) == 1)
    let publication = try #require(await coordinator.takePublicationRouteCaptureForTesting())
    #expect(publication.kind == .database)
    #expect(publication.matchingRouteCount == 1)
    #expect(try await sideIterator.next()?.rows.first?["id"] == .int32(72))
    let sideRows = try await triggerConnection.query(SQL.select(side.column("id")).from(side))
    #expect(sideRows.rows.map { $0["id"] } == [.int32(72)])

    for iterator in [sideIterator] {
        iterator.cancelForTesting()
    }
    await control.resumeAll()
    await coordinator.waitForSubscriptionCountForTesting(0)
    await coordinator.installTestControl(nil)
    let pool = try await runtime.canonicalPool()
    try await pool.shutdown()
}

@Test("Semantically unsupported reusable Statement stays executable and publishes globally")
func semanticallyUnsupportedStatementRemainsExecutable() async throws {
    let fixture = try await makeD7StatementPrecisionFixture("d7_statement_semantic_fallback")
    let sequenceName = "d7_statement_semantic_fallback_sequence"
    let setup = try fixture.runtime.connect()
    try await setup.execute(
        SQL.create.sequence[any: DB.Object(sequenceName)].start(31)
    )

    let statementConnection = try fixture.runtime.connect()
    let statement = try await statementConnection.prepare { parameters in
        SQL.select(
            Fn.cast(parameters.parameter(), .integer) => "parameter_value",
            Fn.nextVal(SQLableParts(parts: SQLPartSafeValue(sequenceName))) => "sequence_value"
        )
    }
    #expect(await statementConnection.preparedStatementBindingLayout(statement.id) == [.dynamic(0)])

    let coordinator = fixture.runtime.observationCoordinator
    let control = ObservationRefreshTestControl()
    await coordinator.installTestControl(control)
    let observation = try fixture.runtime.observe(
        SQL.select(fixture.table.column("id")).from(fixture.table)
    )
    var iterator = observation.makeAsyncIterator()
    #expect(try await iterator.next()?.rows.isEmpty == true)

    #expect(await coordinator.armPublicationRouteCaptureForTesting())
    let result = try await statement.query(Int32(83))
    #expect(result.rows.first?["parameter_value"] == .int32(83))
    #expect(result.rows.first?["sequence_value"] == .int64(31))
    let publication = try #require(await coordinator.takePublicationRouteCaptureForTesting())
    #expect(publication.kind == .database)
    #expect(publication.matchingRouteCount == 1)

    try await finishD7StatementPrecisionObservations([iterator], fixture: fixture, control: control)
}

@Test("Transaction Statement uses current key values from cached facts without metadata loads")
func transactionStatementUsesCurrentKeyValuesWithoutMetadataLoads() async throws {
    let fixture = try await makeD7StatementPrecisionFixture("d7_statement_transaction_current")
    let setup = try fixture.runtime.connect()
    let idA: Int32 = 91
    let idB: Int32 = 92
    try await setup.execute(d7StatementPrecisionInsert(idA, into: fixture.table))
    try await setup.execute(d7StatementPrecisionInsert(idB, into: fixture.table))

    let statementConnection = try fixture.runtime.connect()
    let statement = try await statementConnection.prepare { parameters in
        SQL.delete(from: fixture.table).where(fixture.table.column("id") == parameters.parameter())
    }
    let relationKey = try d7StatementPrecisionRelationKey(for: fixture.table)
    let warmedFacts = try #require(
        await statementConnection.runtime.relationFacts(
            for: relationKey,
            authority: statementConnection.authority
        )
    )
    #expect(warmedFacts.mutationEffectEligibility)
    let metadataLoadCount = await statementConnection.runtime.relationMetadataLoadCountForTesting()
    let coordinator = fixture.runtime.observationCoordinator
    let epoch = try #require(await coordinator.captureCleanCatalogEpoch())
    #expect(warmedFacts.identity.epoch == epoch)
    #expect(
        await coordinator.cachedRelationFacts(for: relationKey, expectedEpoch: epoch) == warmedFacts
    )

    let control = ObservationRefreshTestControl()
    await coordinator.installTestControl(control)
    let observationA = try fixture.runtime.observe(
        d7StatementPrecisionSelect(from: fixture.table, id: idA)
    )
    let observationB = try fixture.runtime.observe(
        d7StatementPrecisionSelect(from: fixture.table, id: idB)
    )
    var iteratorA = observationA.makeAsyncIterator()
    var iteratorB = observationB.makeAsyncIterator()
    #expect(try await iteratorA.next()?.rows.first?["id"] == .int32(idA))
    #expect(try await iteratorB.next()?.rows.first?["id"] == .int32(idB))
    let subscriptionIDs = await coordinator.dependenciesForTesting.keys
    #expect(subscriptionIDs.count == 2)

    let transactionB = try await statementConnection.transaction()
    let proofBAtBegin = try #require(
        await statementConnection.runtime.transactionCatalogProofStateForTesting(
            transactionB.reservationId
        )
    )
    #expect(proofBAtBegin.catalogEpochAtBegin == epoch)
    #expect(!proofBAtBegin.isGlobal)
    #expect(await coordinator.armPublicationRouteCaptureForTesting())
    #expect(try await statement.execute(on: transactionB, idB) == 1)
    let impactB = try #require(
        await statementConnection.runtime.transactionCatalogProofStateForTesting(
            transactionB.reservationId
        )
    )
    guard case .certifiedKeyDomains(let identityB, let domainsB) = impactB.observationInvalidation else {
        Issue.record("Expected the transaction Statement's current B value in precise accumulated impact.")
        try await transactionB.rollback()
        return
    }
    let idColumn = ObservationCertifiedKeyColumn(
        columnName: "id",
        columnIndex: 1,
        dataType: "INTEGER"
    )
    #expect(identityB == warmedFacts.identity)
    #expect(domainsB.valuesByColumn[idColumn] == [.int32(idB)])
    #expect(await statementConnection.runtime.relationMetadataLoadCountForTesting() == metadataLoadCount)
    try await transactionB.commit()
    let publicationB = try #require(await coordinator.takePublicationRouteCaptureForTesting())
    #expect(publicationB.kind == .certifiedKeyDomains)
    #expect(publicationB.matchingRouteCount == 1)
    #expect(try await iteratorB.next()?.rows.isEmpty == true)
    #expect(await statementConnection.runtime.relationMetadataLoadCountForTesting() == metadataLoadCount)

    let transactionA = try await statementConnection.transaction()
    let proofAAtBegin = try #require(
        await statementConnection.runtime.transactionCatalogProofStateForTesting(
            transactionA.reservationId
        )
    )
    #expect(proofAAtBegin.catalogEpochAtBegin == epoch)
    #expect(!proofAAtBegin.isGlobal)
    #expect(await coordinator.armPublicationRouteCaptureForTesting())
    #expect(try await statement.execute(on: transactionA, idA) == 1)
    let impactA = try #require(
        await statementConnection.runtime.transactionCatalogProofStateForTesting(
            transactionA.reservationId
        )
    )
    guard case .certifiedKeyDomains(let identityA, let domainsA) = impactA.observationInvalidation else {
        Issue.record("Expected the second transaction Statement call to use current A, not prior B.")
        try await transactionA.rollback()
        return
    }
    #expect(identityA == warmedFacts.identity)
    #expect(domainsA.valuesByColumn[idColumn] == [.int32(idA)])
    #expect(await statementConnection.runtime.relationMetadataLoadCountForTesting() == metadataLoadCount)
    try await transactionA.commit()
    let publicationA = try #require(await coordinator.takePublicationRouteCaptureForTesting())
    #expect(publicationA.kind == .certifiedKeyDomains)
    #expect(publicationA.matchingRouteCount == 1)
    #expect(try await iteratorA.next()?.rows.isEmpty == true)
    #expect(await statementConnection.runtime.relationMetadataLoadCountForTesting() == metadataLoadCount)

    try await finishD7StatementPrecisionObservations(
        [iteratorA, iteratorB],
        fixture: fixture,
        control: control
    )
}

@Test("Transaction Statement cache miss stays metadata-free and commits database-wide")
func transactionStatementCacheMissFallsBackWithoutMetadataLoad() async throws {
    let fixture = try await makeD7StatementPrecisionFixture("d7_statement_transaction_cache_miss")
    let unrelated = d7StatementPrecisionTable("d7_statement_transaction_unrelated")
    let setup = try fixture.runtime.connect()
    try await setup.execute(d7StatementPrecisionInsert(101, into: fixture.table))
    try await setup.execute(
        SQL.create.table[any: unrelated].tableDefinitions(NewColumn("id", .integer))
    )

    let statementConnection = try fixture.runtime.connect()
    let statement = try await statementConnection.prepare { parameters in
        SQL.delete(from: fixture.table).where(fixture.table.column("id") == parameters.parameter())
    }
    let relationKey = try d7StatementPrecisionRelationKey(for: fixture.table)
    let coordinator = fixture.runtime.observationCoordinator
    let epoch = try #require(await coordinator.captureCleanCatalogEpoch())
    #expect(await coordinator.cachedRelationFacts(for: relationKey, expectedEpoch: epoch) == nil)
    let metadataLoadCount = await statementConnection.runtime.relationMetadataLoadCountForTesting()

    let control = ObservationRefreshTestControl()
    await coordinator.installTestControl(control)
    let unrelatedObservation = try fixture.runtime.observe(
        SQL.select(unrelated.column("id")).from(unrelated)
    )
    var unrelatedIterator = unrelatedObservation.makeAsyncIterator()
    #expect(try await unrelatedIterator.next()?.rows.isEmpty == true)
    #expect(await coordinator.cachedRelationFacts(for: relationKey, expectedEpoch: epoch) == nil)

    let transaction = try await statementConnection.transaction()
    let proofAtBegin = try #require(
        await statementConnection.runtime.transactionCatalogProofStateForTesting(
            transaction.reservationId
        )
    )
    #expect(proofAtBegin.catalogEpochAtBegin == epoch)
    #expect(!proofAtBegin.isGlobal)
    #expect(await coordinator.armPublicationRouteCaptureForTesting())
    #expect(try await statement.execute(on: transaction, Int32(101)) == 1)
    let impact = try #require(
        await statementConnection.runtime.transactionCatalogProofStateForTesting(
            transaction.reservationId
        )
    )
    #expect(impact.observationInvalidation == .database)
    #expect(impact.isGlobal)
    #expect(await statementConnection.runtime.relationMetadataLoadCountForTesting() == metadataLoadCount)
    try await transaction.commit()
    let publication = try #require(await coordinator.takePublicationRouteCaptureForTesting())
    #expect(publication.kind == .database)
    #expect(publication.matchingRouteCount == 1)
    #expect(await statementConnection.runtime.relationMetadataLoadCountForTesting() == metadataLoadCount)

    try await finishD7StatementPrecisionObservations(
        [unrelatedIterator],
        fixture: fixture,
        control: control
    )
}

@Test("Transaction Statement type mismatch broadens a previously precise impact without metadata")
func transactionStatementTypeMismatchBecomesDatabaseWide() async throws {
    let fixture = try await makeD7StatementPrecisionFixture("d7_statement_transaction_type_mismatch")
    let setup = try fixture.runtime.connect()
    try await setup.execute(d7StatementPrecisionInsert(111, into: fixture.table))
    try await setup.execute(d7StatementPrecisionInsert(112, into: fixture.table))

    let statementConnection = try fixture.runtime.connect()
    let statement = try await statementConnection.prepare { parameters in
        SQL.delete(from: fixture.table).where(fixture.table.column("id") == parameters.parameter())
    }
    let relationKey = try d7StatementPrecisionRelationKey(for: fixture.table)
    let warmedFacts = try #require(
        await statementConnection.runtime.relationFacts(
            for: relationKey,
            authority: statementConnection.authority
        )
    )
    let metadataLoadCount = await statementConnection.runtime.relationMetadataLoadCountForTesting()

    let coordinator = fixture.runtime.observationCoordinator
    let control = ObservationRefreshTestControl()
    await coordinator.installTestControl(control)
    let observation = try fixture.runtime.observe(
        d7StatementPrecisionSelect(from: fixture.table, id: 111)
    )
    var iterator = observation.makeAsyncIterator()
    #expect(try await iterator.next()?.rows.first?["id"] == .int32(111))

    let transaction = try await statementConnection.transaction()
    let proofAtBegin = try #require(
        await statementConnection.runtime.transactionCatalogProofStateForTesting(
            transaction.reservationId
        )
    )
    #expect(proofAtBegin.catalogEpochAtBegin == warmedFacts.identity.epoch)
    #expect(!proofAtBegin.isGlobal)
    let idColumn = ObservationCertifiedKeyColumn(
        columnName: "id",
        columnIndex: 1,
        dataType: "INTEGER"
    )
    #expect(try await statement.execute(on: transaction, Int32(111)) == 1)
    let preciseImpact = try #require(
        await statementConnection.runtime.transactionCatalogProofStateForTesting(
            transaction.reservationId
        )
    )
    guard case .certifiedKeyDomains(_, let exactDomains) = preciseImpact.observationInvalidation else {
        Issue.record("Expected an exact dynamic transaction Statement value to be precise.")
        try await transaction.rollback()
        return
    }
    #expect(!preciseImpact.isGlobal)
    #expect(exactDomains.valuesByColumn[idColumn] == [.int32(111)])

    #expect(try await statement.execute(on: transaction, Int64(112)) == 1)
    let broadImpact = try #require(
        await statementConnection.runtime.transactionCatalogProofStateForTesting(
            transaction.reservationId
        )
    )
    #expect(broadImpact.observationInvalidation == .database)
    #expect(broadImpact.isGlobal)
    #expect(await statementConnection.runtime.relationMetadataLoadCountForTesting() == metadataLoadCount)

    #expect(await coordinator.armPublicationRouteCaptureForTesting())
    try await transaction.commit()
    let publication = try #require(await coordinator.takePublicationRouteCaptureForTesting())
    #expect(publication.kind == .database)
    #expect(publication.matchingRouteCount == 1)
    #expect(await statementConnection.runtime.relationMetadataLoadCountForTesting() == metadataLoadCount)

    try await finishD7StatementPrecisionObservations([iterator], fixture: fixture, control: control)
}
