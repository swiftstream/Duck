@testable import Duck
import Foundation
import SQL
import Testing

private func transactionPrecisionIdentity(
    epoch: UInt64 = 17,
    tableName: String = "items",
    tableOid: UInt64 = 30
) -> ObservationCertifiedRelationIdentity {
    ObservationCertifiedRelationIdentity(
        epoch: ObservationCatalogEpoch(rawValue: epoch),
        databaseName: "memory",
        schemaName: "main",
        tableName: tableName,
        databaseOid: 10,
        schemaOid: 20,
        tableOid: tableOid
    )
}

private func transactionPrecisionColumn(
    _ name: String,
    index: UInt64
) -> ObservationCertifiedKeyColumn {
    ObservationCertifiedKeyColumn(
        columnName: name,
        columnIndex: index,
        dataType: "BIGINT"
    )
}

private func transactionPrecisionState() -> TransactionReservationState {
    var state = TransactionReservationState(
        id: TransactionReservationId(),
        connectionAuthority: .standalone(coreId: ConnectionId()),
        ownership: .manualHandle
    )
    state.capturePrecisionCatalogEpoch(ObservationCatalogEpoch(rawValue: 17))
    return state
}

private struct LiveTransactionPrecisionFixture {
    let database: Database.Runtime
    let connection: Connection
    let cachedTable: DB.Schema.Table
    let uncachedTable: DB.Schema.Table
}

private struct WarmedTransactionPrecision {
    let epoch: ObservationCatalogEpoch
    let identitiesByTable: [String: ObservationCertifiedRelationIdentity]
    let metadataLoadCount: Int
}

private func warmTransactionPrecisionRelations(
    _ fixture: LiveTransactionPrecisionFixture,
    tables: [DB.Schema.Table]
) async throws -> WarmedTransactionPrecision {
    var identitiesByTable: [String: ObservationCertifiedRelationIdentity] = [:]
    for table in tables {
        let snapshot = try PreparedQuerySnapshot(
            SQL.select(table.column("id")).from(table)
        )
        let refresh = try await fixture.connection.refreshObservation(snapshot)
        let candidate = try #require(refresh.relationCandidate)
        identitiesByTable[table.name] = candidate.identity
    }
    let epoch = try #require(
        await fixture.database.observationCoordinator.captureCleanCatalogEpoch()
    )
    let metadataLoadCount = await fixture.connection.runtime
        .relationMetadataLoadCountForTesting()
    return WarmedTransactionPrecision(
        epoch: epoch,
        identitiesByTable: identitiesByTable,
        metadataLoadCount: metadataLoadCount
    )
}

private func beginWarmedTransaction(
    _ fixture: LiveTransactionPrecisionFixture,
    warmed: WarmedTransactionPrecision
) async throws -> DuckTransaction {
    #expect(await fixture.connection.runtime.isCatalogCoreTaintedForTesting() == false)
    let transaction = try await fixture.connection.transaction()
    let proof = try #require(
        await fixture.connection.runtime.transactionCatalogProofStateForTesting(
            transaction.reservationId
        )
    )
    #expect(proof.catalogEpochAtBegin == warmed.epoch)
    #expect(!proof.isGlobal)
    return transaction
}

private func transactionPrecisionInsert(
    _ id: UUID,
    into table: DB.Schema.Table
) -> any SQLable {
    SQL.insertInto(table, fields: "id").values.values(id)
}

private func transactionPrecisionObservationQuery(
    _ table: DB.Schema.Table,
    id: UUID
) -> any SQLable {
    SQL.select(table.column("id"), table.column("value"))
        .from(table)
        .where(table.column("id") == id)
}

private actor TransactionPrecisionImpactCapture {
    private var capturedImpact: ObservationInvalidation?

    func record(_ impact: ObservationInvalidation) {
        capturedImpact = impact
    }

    func impact() -> ObservationInvalidation? {
        capturedImpact
    }
}

private func finishTransactionPrecisionObservation(
    _ iterators: [QueryObservation.AsyncIterator],
    database: Database.Runtime
) async throws {
    let coordinator = database.observationCoordinator
    for iterator in iterators {
        iterator.cancelForTesting()
    }
    await coordinator.waitForSubscriptionCountForTesting(0)
    await coordinator.installTestControl(nil)
    let pool = try await database.canonicalPool()
    try await pool.shutdown()
}

private func makeLiveTransactionPrecisionFixture() async throws -> LiveTransactionPrecisionFixture {
    let database = try Database.Runtime()
    let setup = try database.connect()
    let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "")
    let cachedTable = DB.Catalog("memory").schema("main").table("tx_precision_cached_\(suffix)")
    let uncachedTable = DB.Catalog("memory").schema("main").table("tx_precision_uncached_\(suffix)")
    for table in [cachedTable, uncachedTable] {
        try await setup.execute(
            SQL.create.table[any: table].tableDefinitions(
                NewColumn("id", .uuid),
                NewColumn("value", .integer)
            )
        )
    }
    return LiveTransactionPrecisionFixture(
        database: database,
        connection: try database.connect(),
        cachedTable: cachedTable,
        uncachedTable: uncachedTable
    )
}

private actor TransactionPrecisionPublicationGate {
    private var reachedInvalidation: ObservationInvalidation?
    private var reachedWaiter: CheckedContinuation<ObservationInvalidation?, Never>?
    private var resumeContinuation: CheckedContinuation<Void, Never>?
    private var didFinish = false
    private var resumeBeforePause = false

    func pause(_ invalidation: ObservationInvalidation) async {
        reachedInvalidation = invalidation
        reachedWaiter?.resume(returning: invalidation)
        reachedWaiter = nil
        await withCheckedContinuation { continuation in
            if resumeBeforePause {
                resumeBeforePause = false
                continuation.resume()
            } else {
                resumeContinuation = continuation
            }
        }
    }

    func waitUntilPauseOrFinish() async -> ObservationInvalidation? {
        if let reachedInvalidation {
            return reachedInvalidation
        }
        guard !didFinish else {
            return nil
        }
        return await withCheckedContinuation { continuation in
            reachedWaiter = continuation
        }
    }

    func resume() {
        guard let continuation = resumeContinuation else {
            resumeBeforePause = true
            return
        }
        resumeContinuation = nil
        continuation.resume()
    }

    func finish() {
        didFinish = true
        reachedWaiter?.resume(returning: nil)
        reachedWaiter = nil
    }
}

@Suite("ObservationTransactionPrecisionTests")
struct ObservationTransactionPrecisionTests {
    @Test("D6 merge preserves none identity")
    func mergePreservesNoneIdentity() {
        var state = transactionPrecisionState()
        let impact = ObservationInvalidation.certifiedRelation(transactionPrecisionIdentity())

        state.mergeObservationInvalidation(.none)
        #expect(state.observationInvalidation == .none)
        state.mergeObservationInvalidation(impact)
        #expect(state.observationInvalidation == impact)
        state.mergeObservationInvalidation(.none)
        #expect(state.observationInvalidation == impact)
    }

    @Test("D6 database impact dominates and makes precision global")
    func databaseImpactDominates() {
        var state = transactionPrecisionState()
        state.mergeObservationInvalidation(
            .certifiedRelation(transactionPrecisionIdentity())
        )
        state.mergeObservationInvalidation(.database)

        #expect(state.observationInvalidation == .database)
        #expect(state.precisionIsGlobal)
        state.mergeObservationInvalidation(
            .certifiedRelation(transactionPrecisionIdentity(tableName: "other", tableOid: 31))
        )
        #expect(state.observationInvalidation == .database)
    }

    @Test("D6 same relation key impacts union exact values")
    func sameRelationKeyImpactsUnionValues() throws {
        let identity = transactionPrecisionIdentity()
        let id = transactionPrecisionColumn("id", index: 1)
        let domainA = try #require(ObservationKeyDomains(valuesByColumn: [id: [.int64(10)]]))
        let domainB = try #require(ObservationKeyDomains(valuesByColumn: [id: [.int64(20)]]))
        var state = transactionPrecisionState()

        state.mergeObservationInvalidation(.certifiedKeyDomains(identity, domainA))
        state.mergeObservationInvalidation(.certifiedKeyDomains(identity, domainB))

        let union = try #require(
            ObservationKeyDomains(valuesByColumn: [id: [.int64(10), .int64(20)]])
        )
        #expect(state.observationInvalidation == .certifiedKeyDomains(identity, union))
        #expect(!state.precisionIsGlobal)
    }

    @Test("D6 key merge retains shared columns and drops a missing restriction")
    func sharedColumnRetentionAndMissingColumnLoss() throws {
        let identity = transactionPrecisionIdentity()
        let id = transactionPrecisionColumn("id", index: 1)
        let tenant = transactionPrecisionColumn("tenant", index: 2)
        let first = try #require(
            ObservationKeyDomains(valuesByColumn: [id: [.int64(10)], tenant: [.int64(1)]])
        )
        let second = try #require(ObservationKeyDomains(valuesByColumn: [id: [.int64(20)]]))
        let expected = try #require(
            ObservationKeyDomains(valuesByColumn: [id: [.int64(10), .int64(20)]])
        )
        var state = transactionPrecisionState()

        state.mergeObservationInvalidation(.certifiedKeyDomains(identity, first))
        state.mergeObservationInvalidation(.certifiedKeyDomains(identity, second))

        #expect(state.observationInvalidation == .certifiedKeyDomains(identity, expected))
    }

    @Test("D6 key merge with no shared columns becomes relation-wide")
    func noSharedColumnsBecomeRelationWhole() throws {
        let identity = transactionPrecisionIdentity()
        let id = transactionPrecisionColumn("id", index: 1)
        let tenant = transactionPrecisionColumn("tenant", index: 2)
        let idDomain = try #require(ObservationKeyDomains(valuesByColumn: [id: [.int64(10)]]))
        let tenantDomain = try #require(
            ObservationKeyDomains(valuesByColumn: [tenant: [.int64(1)]])
        )
        var state = transactionPrecisionState()

        state.mergeObservationInvalidation(.certifiedKeyDomains(identity, idDomain))
        state.mergeObservationInvalidation(.certifiedKeyDomains(identity, tenantDomain))

        #expect(state.observationInvalidation == .certifiedRelation(identity))
        #expect(!state.precisionIsGlobal)
    }

    @Test("D6 relation-wide impact dominates same relation key domains")
    func relationWholeDominatesKeys() throws {
        let identity = transactionPrecisionIdentity()
        let id = transactionPrecisionColumn("id", index: 1)
        let domains = try #require(ObservationKeyDomains(valuesByColumn: [id: [.int64(10)]]))
        var keyThenWhole = transactionPrecisionState()
        keyThenWhole.mergeObservationInvalidation(.certifiedKeyDomains(identity, domains))
        keyThenWhole.mergeObservationInvalidation(.certifiedRelation(identity))

        var wholeThenKey = transactionPrecisionState()
        wholeThenKey.mergeObservationInvalidation(.certifiedRelation(identity))
        wholeThenKey.mergeObservationInvalidation(.certifiedKeyDomains(identity, domains))

        #expect(keyThenWhole.observationInvalidation == .certifiedRelation(identity))
        #expect(wholeThenKey.observationInvalidation == .certifiedRelation(identity))
    }

    @Test("D6 key union cap overflow becomes relation-wide without truncation")
    func keyUnionCapOverflowBecomesRelationWhole() throws {
        let identity = transactionPrecisionIdentity()
        let id = transactionPrecisionColumn("id", index: 1)
        let eightValues = Set((0..<8).map { ObservationKeyScalar.int64(Int64($0)) })
        let ninthValue = try #require(
            ObservationKeyDomains(valuesByColumn: [id: [.int64(8)]])
        )
        let firstPerColumnOverflow = try #require(
            ObservationKeyDomains(valuesByColumn: [id: eightValues])
        )
        var perColumnState = transactionPrecisionState()
        perColumnState.mergeObservationInvalidation(
            .certifiedKeyDomains(identity, firstPerColumnOverflow)
        )
        perColumnState.mergeObservationInvalidation(
            .certifiedKeyDomains(identity, ninthValue)
        )
        #expect(perColumnState.observationInvalidation == .certifiedRelation(identity))

        var firstTotal: [ObservationCertifiedKeyColumn: Set<ObservationKeyScalar>] = [:]
        var secondTotal: [ObservationCertifiedKeyColumn: Set<ObservationKeyScalar>] = [:]
        for index in 0..<4 {
            let column = transactionPrecisionColumn("c\(index)", index: UInt64(index + 1))
            firstTotal[column] = Set((0..<4).map {
                .int64(Int64(index * 8 + $0))
            })
            secondTotal[column] = Set((4..<8).map {
                .int64(Int64(index * 8 + $0))
            })
        }
        let firstTotalDomain = try #require(ObservationKeyDomains(valuesByColumn: firstTotal))
        let secondTotalDomain = try #require(ObservationKeyDomains(valuesByColumn: secondTotal))
        var totalState = transactionPrecisionState()
        totalState.mergeObservationInvalidation(
            .certifiedKeyDomains(identity, firstTotalDomain)
        )
        totalState.mergeObservationInvalidation(
            .certifiedKeyDomains(identity, secondTotalDomain)
        )
        #expect(totalState.observationInvalidation == .certifiedRelation(identity))
    }

    @Test("D6 different certified identity or epoch becomes database-wide")
    func differentIdentityOrEpochBecomesDatabaseWide() throws {
        let identity = transactionPrecisionIdentity()
        let nextEpoch = transactionPrecisionIdentity(epoch: 18)
        let otherRelation = transactionPrecisionIdentity(tableName: "other", tableOid: 31)
        let id = transactionPrecisionColumn("id", index: 1)
        let domains = try #require(ObservationKeyDomains(valuesByColumn: [id: [.int64(10)]]))

        var epochState = transactionPrecisionState()
        epochState.mergeObservationInvalidation(.certifiedRelation(identity))
        epochState.mergeObservationInvalidation(.certifiedRelation(nextEpoch))
        #expect(epochState.observationInvalidation == .database)
        #expect(epochState.precisionIsGlobal)

        var identityState = transactionPrecisionState()
        identityState.mergeObservationInvalidation(.certifiedKeyDomains(identity, domains))
        identityState.mergeObservationInvalidation(.certifiedKeyDomains(otherRelation, domains))
        #expect(identityState.observationInvalidation == .database)
        #expect(identityState.precisionIsGlobal)
    }

    @Test("D6 legacy table impacts fail closed with certified and table impacts")
    func legacyTableImpactsFailClosed() throws {
        let identity = transactionPrecisionIdentity()
        let table = try #require(ObservationTableName(components: ["memory", "main", "items"]))
        let id = transactionPrecisionColumn("id", index: 1)
        let domains = try #require(ObservationKeyDomains(valuesByColumn: [id: [.int64(10)]]))
        var mixedState = transactionPrecisionState()
        mixedState.mergeObservationInvalidation(.certifiedKeyDomains(identity, domains))
        mixedState.mergeObservationInvalidation(.tables([table]))
        #expect(mixedState.observationInvalidation == .database)

        var tableState = transactionPrecisionState()
        tableState.mergeObservationInvalidation(.tables([table]))
        tableState.mergeObservationInvalidation(.tables([]))
        #expect(tableState.observationInvalidation == .database)
    }

    @Test("D6 marking a precise transaction global broadens prior impact")
    func markingGlobalBroadensPreciseImpact() throws {
        let identity = transactionPrecisionIdentity()
        let id = transactionPrecisionColumn("id", index: 1)
        let domains = try #require(ObservationKeyDomains(valuesByColumn: [id: [.int64(10)]]))
        var state = transactionPrecisionState()
        state.mergeObservationInvalidation(.certifiedKeyDomains(identity, domains))

        state.markPrecisionGlobal()

        #expect(state.precisionIsGlobal)
        #expect(state.observationInvalidation == .database)
    }

    @Test("D6 marking an empty transaction global preserves none and blocks later narrowing")
    func markingEmptyGlobalPreservesNoneAndBlocksLaterPrecision() {
        let identity = transactionPrecisionIdentity()
        var state = transactionPrecisionState()

        state.markPrecisionGlobal()
        #expect(state.precisionIsGlobal)
        #expect(state.observationInvalidation == .none)

        state.mergeObservationInvalidation(.certifiedRelation(identity))
        #expect(state.precisionIsGlobal)
        #expect(state.observationInvalidation == .database)
    }

    @Test("D6 uncertainty ownership broadens prior impact and accepts only one token")
    func uncertaintyTokenMakesGlobalAndRemainsSingleOwner() throws {
        let identity = transactionPrecisionIdentity()
        let id = transactionPrecisionColumn("id", index: 1)
        let domains = try #require(ObservationKeyDomains(valuesByColumn: [id: [.int64(10)]]))
        var state = transactionPrecisionState()
        state.mergeObservationInvalidation(.certifiedKeyDomains(identity, domains))

        let token = ObservationCatalogUncertaintyToken(enteredAt: identity.epoch)
        let secondToken = ObservationCatalogUncertaintyToken(enteredAt: identity.epoch)
        let acceptedToken = state.holdCatalogUncertaintyToken(token)
        let acceptedSecondToken = state.holdCatalogUncertaintyToken(secondToken)
        #expect(acceptedToken)
        #expect(!acceptedSecondToken)
        #expect(state.heldCatalogUncertaintyToken == token)
        #expect(state.precisionIsGlobal)
        #expect(state.observationInvalidation == .database)
    }

    @Test("D6 cache lookup requires a fully qualified exact-epoch hit without loading metadata")
    func transactionCacheLookupRequiresQualifiedExactEpochHit() async throws {
        let database = try Database.Runtime()
        let setup = try database.connect()
        let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let table = DB.Catalog("memory").schema("main").table("tx_cache_\(suffix)")
        let missingTable = DB.Catalog("memory").schema("main").table("tx_missing_\(suffix)")
        try await setup.execute(
            SQL.create.table[any: table].tableDefinitions(NewColumn("id", .uuid))
        )

        let connection = try database.connect()
        let snapshot = try PreparedQuerySnapshot(SQL.select(table.column("id")).from(table))
        let refresh = try await connection.refreshObservation(snapshot)
        let candidate = try #require(refresh.relationCandidate)
        let epoch = try #require(await database.observationCoordinator.captureCleanCatalogEpoch())
        #expect(candidate.expectedEpoch == epoch)
        #expect(await connection.runtime.relationMetadataLoadCountForTesting() == 1)

        guard case .complete(let semantics) = snapshot.preparationTrace,
              case .directSelect(let select) = semantics.statement,
              let exactKey = ObservationRelationLookupKey(relationReference: select.relation) else {
            Issue.record("Expected the warmed relation to have a fully qualified lookup key.")
            return
        }
        let cachedFacts = try #require(
            await database.observationCoordinator.cachedRelationFacts(
                for: exactKey,
                expectedEpoch: epoch
            )
        )
        #expect(cachedFacts.identity == candidate.identity)

        let partialTable = DB.Schema("main").table("tx_cache_\(suffix)")
        let partialSnapshot = try PreparedQuerySnapshot(
            SQL.select(partialTable.column("id")).from(partialTable)
        )
        guard case .complete(let partialSemantics) = partialSnapshot.preparationTrace,
              case .directSelect(let partialSelect) = partialSemantics.statement else {
            Issue.record("Expected a complete direct SELECT trace for the partial relation.")
            return
        }
        #expect(ObservationRelationLookupKey(relationReference: partialSelect.relation) == nil)

        let missingSnapshot = try PreparedQuerySnapshot(
            SQL.select(missingTable.column("id")).from(missingTable)
        )
        guard case .complete(let missingSemantics) = missingSnapshot.preparationTrace,
              case .directSelect(let missingSelect) = missingSemantics.statement,
              let missingKey = ObservationRelationLookupKey(relationReference: missingSelect.relation) else {
            Issue.record("Expected a fully qualified key for the deliberately uncached relation.")
            return
        }
        #expect(
            await database.observationCoordinator.cachedRelationFacts(
                for: missingKey,
                expectedEpoch: epoch
            ) == nil
        )

        let transaction = try await connection.transaction()
        let proof = try #require(
            await connection.runtime.transactionCatalogProofStateForTesting(
                transaction.reservationId
            )
        )
        #expect(proof.catalogEpochAtBegin == epoch)
        #expect(!proof.isGlobal)
        let loadCountAtBegin = await connection.runtime.relationMetadataLoadCountForTesting()
        let cachedFactsInsideTransaction = try #require(
            await database.observationCoordinator.cachedRelationFacts(
                for: exactKey,
                expectedEpoch: epoch
            )
        )
        #expect(cachedFactsInsideTransaction.identity == candidate.identity)
        #expect(
            await database.observationCoordinator.cachedRelationFacts(
                for: missingKey,
                expectedEpoch: epoch
            ) == nil
        )
        #expect(
            await connection.runtime.relationFacts(
                for: missingKey,
                authority: connection.authority
            ) == nil
        )
        #expect(await connection.runtime.relationMetadataLoadCountForTesting() == loadCountAtBegin)
        try await transaction.rollback()
    }

    @Test("D6 direct exact mutations accumulate transaction-local key domains")
    func directExactMutationsAccumulateTransactionKeyDomains() async throws {
        let fixture = try await makeLiveTransactionPrecisionFixture()
        let snapshot = try PreparedQuerySnapshot(
            SQL.select(fixture.cachedTable.column("id")).from(fixture.cachedTable)
        )
        let refresh = try await fixture.connection.refreshObservation(snapshot)
        let cachedCandidate = try #require(refresh.relationCandidate)
        let epoch = try #require(
            await fixture.database.observationCoordinator.captureCleanCatalogEpoch()
        )
        #expect(cachedCandidate.expectedEpoch == epoch)
        let loadCountBeforeTransaction = await fixture.connection.runtime
            .relationMetadataLoadCountForTesting()

        let firstID = try #require(UUID(uuidString: "123e4567-e89b-12d3-a456-426614174101"))
        let secondID = try #require(UUID(uuidString: "123e4567-e89b-12d3-a456-426614174102"))
        let transaction = try await fixture.connection.transaction()
        let proof = try #require(
            await fixture.connection.runtime.transactionCatalogProofStateForTesting(
                transaction.reservationId
            )
        )
        #expect(proof.catalogEpochAtBegin == epoch)
        #expect(!proof.isGlobal)

        for id in [firstID, secondID] {
            try await transaction.execute(
                SQL.insertInto(fixture.cachedTable, fields: "id", "value")
                    .values.values(id, Int32(1))
            )
        }

        let accumulated = try #require(
            await fixture.connection.runtime.transactionCatalogProofStateForTesting(
                transaction.reservationId
            )
        )
        guard case .certifiedKeyDomains(let identity, let domains) = accumulated.observationInvalidation else {
            Issue.record("Expected exact successful transaction INSERTs to accumulate key domains.")
            try await transaction.rollback()
            return
        }
        let idColumn = ObservationCertifiedKeyColumn(
            columnName: "id",
            columnIndex: 1,
            dataType: "UUID"
        )
        #expect(identity == cachedCandidate.identity)
        #expect(identity.epoch == epoch)
        #expect(
            domains.valuesByColumn[idColumn]
                == Set([.uuid(firstID), .uuid(secondID)])
        )
        #expect(!accumulated.isGlobal)
        #expect(
            await fixture.connection.runtime.relationMetadataLoadCountForTesting()
                == loadCountBeforeTransaction
        )
        try await transaction.rollback()
    }

    @Test("D6 successful transaction mutation cache miss becomes database-wide without loading metadata")
    func successfulTransactionMutationCacheMissBecomesDatabaseWide() async throws {
        let fixture = try await makeLiveTransactionPrecisionFixture()
        let snapshot = try PreparedQuerySnapshot(
            SQL.select(fixture.cachedTable.column("id")).from(fixture.cachedTable)
        )
        let refresh = try await fixture.connection.refreshObservation(snapshot)
        let cachedCandidate = try #require(refresh.relationCandidate)
        let epoch = try #require(
            await fixture.database.observationCoordinator.captureCleanCatalogEpoch()
        )
        let loadCountBeforeTransaction = await fixture.connection.runtime
            .relationMetadataLoadCountForTesting()
        let transaction = try await fixture.connection.transaction()
        let proof = try #require(
            await fixture.connection.runtime.transactionCatalogProofStateForTesting(
                transaction.reservationId
            )
        )
        #expect(proof.catalogEpochAtBegin == epoch)
        #expect(!proof.isGlobal)

        let missingSnapshot = try PreparedQuerySnapshot(
            SQL.select(fixture.uncachedTable.column("id")).from(fixture.uncachedTable)
        )
        guard case .complete(let semantics) = missingSnapshot.preparationTrace,
              case .directSelect(let select) = semantics.statement,
              let missingKey = ObservationRelationLookupKey(relationReference: select.relation) else {
            Issue.record("Expected a fully qualified relation lookup key for the uncached table.")
            try await transaction.rollback()
            return
        }
        #expect(
            await fixture.database.observationCoordinator.cachedRelationFacts(
                for: missingKey,
                expectedEpoch: epoch
            ) == nil
        )

        let insertedID = try #require(UUID(uuidString: "123e4567-e89b-12d3-a456-426614174103"))
        try await transaction.execute(
            SQL.insertInto(fixture.uncachedTable, fields: "id", "value")
                .values.values(insertedID, Int32(1))
        )

        let accumulated = try #require(
            await fixture.connection.runtime.transactionCatalogProofStateForTesting(
                transaction.reservationId
            )
        )
        #expect(accumulated.observationInvalidation == .database)
        #expect(accumulated.isGlobal)
        #expect(
            await fixture.connection.runtime.relationMetadataLoadCountForTesting()
                == loadCountBeforeTransaction
        )
        #expect(cachedCandidate.identity.epoch == epoch)
        try await transaction.rollback()
    }

    @Test("D6 terminal precise publication revalidates epoch after a concurrent DDL")
    func terminalPrecisePublicationRevalidatesEpochAfterConcurrentDDL() async throws {
        let fixture = try await makeLiveTransactionPrecisionFixture()
        let coordinator = fixture.database.observationCoordinator
        let testControl = ObservationRefreshTestControl()
        await coordinator.installTestControl(testControl)

        let warmedSnapshot = try PreparedQuerySnapshot(
            SQL.select(fixture.cachedTable.column("id")).from(fixture.cachedTable)
        )
        let warmed = try await fixture.connection.refreshObservation(warmedSnapshot)
        let warmedCandidate = try #require(warmed.relationCandidate)
        let epoch = try #require(await coordinator.captureCleanCatalogEpoch())
        let insertedID = try #require(UUID(uuidString: "123e4567-e89b-12d3-a456-426614174104"))
        let transaction = try await fixture.connection.transaction()
        let beginProof = try #require(
            await fixture.connection.runtime.transactionCatalogProofStateForTesting(
                transaction.reservationId
            )
        )
        #expect(beginProof.catalogEpochAtBegin == epoch)
        #expect(!beginProof.isGlobal)

        try await transaction.execute(
            SQL.insertInto(fixture.cachedTable, fields: "id", "value")
                .values.values(insertedID, Int32(4))
        )
        let accumulated = try #require(
            await fixture.connection.runtime.transactionCatalogProofStateForTesting(
                transaction.reservationId
            )
        )
        guard case .certifiedKeyDomains(let identity, let domains) = accumulated.observationInvalidation else {
            Issue.record("Expected the transaction to hold its precise impact before COMMIT.")
            try await transaction.rollback()
            await coordinator.installTestControl(nil)
            return
        }
        #expect(identity == warmedCandidate.identity)
        #expect(identity.epoch == epoch)
        let expectedTerminalImpact = ObservationInvalidation.certifiedKeyDomains(identity, domains)

        let gate = TransactionPrecisionPublicationGate()
        await coordinator.installInvalidationTestHookForTesting { invalidation in
            await gate.pause(invalidation)
        }
        let commitTask = Task {
            do {
                try await transaction.commit()
                await gate.finish()
            } catch {
                await gate.finish()
                throw error
            }
        }
        guard let hookImpact = await gate.waitUntilPauseOrFinish() else {
            try await commitTask.value
            Issue.record("Expected COMMIT to reach its precise terminal publication hook.")
            await coordinator.installTestControl(nil)
            return
        }
        guard hookImpact == expectedTerminalImpact else {
            Issue.record("Expected the terminal hook to receive the accumulated precise impact.")
            await gate.resume()
            _ = await commitTask.result
            await coordinator.installTestControl(nil)
            return
        }

        let ddlConnection = try fixture.database.connect()
        let ddlName = "tx_precision_epoch_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        do {
            try await ddlConnection.execute(
                SQL.raw("CREATE TABLE memory.main.\(ddlName) (id INTEGER)")
            )
        } catch {
            await gate.resume()
            _ = await commitTask.result
            await coordinator.installTestControl(nil)
            throw error
        }

        let epochAfterDDL = await coordinator.catalogProofStateForTesting.currentEpoch
        #expect(epochAfterDDL.rawValue > epoch.rawValue)
        let didArmRouteCapture = await coordinator.armPublicationRouteCaptureForTesting()
        #expect(didArmRouteCapture)
        await gate.resume()
        try await commitTask.value

        let publication = try #require(await coordinator.takePublicationRouteCaptureForTesting())
        #expect(publication.kind == .database)
        #expect(await coordinator.catalogProofStateForTesting.activeUncertaintyCount == 0)
        let persisted = try await ddlConnection.query(
            SQL.select(fixture.cachedTable.column("id")).from(fixture.cachedTable)
        )
        #expect(persisted.rows.count == 1)
        #expect(persisted.rows.first?["id"] == .uuid(insertedID))
        await coordinator.installInvalidationTestHookForTesting(nil)
        await coordinator.installTestControl(nil)
    }

    @Test("D6 P01 unrelated transaction key skips and matching key refreshes")
    func transactionKeyRoutingHasUnrelatedAndPositiveControls() async throws {
        let fixture = try await makeLiveTransactionPrecisionFixture()
        let coordinator = fixture.database.observationCoordinator
        let testControl = ObservationRefreshTestControl()
        await coordinator.installTestControl(testControl)
        let warmed = try await warmTransactionPrecisionRelations(
            fixture,
            tables: [fixture.cachedTable]
        )
        let observedID = try #require(UUID(uuidString: "123e4567-e89b-12d3-a456-426614174201"))
        let unrelatedID = try #require(UUID(uuidString: "123e4567-e89b-12d3-a456-426614174202"))

        let observation = try fixture.database.observe(
            transactionPrecisionObservationQuery(fixture.cachedTable, id: observedID)
        )
        var iterator = observation.makeAsyncIterator()
        let initial = try #require(try await iterator.next())
        #expect(initial.rows.isEmpty)
        let dependencies = await coordinator.dependenciesForTesting
        let subscriptionID = try #require(dependencies.keys.first)
        guard case .certifiedKeyDomains(let identity, let domains) = dependencies[subscriptionID] else {
            Issue.record("Expected an exact key dependency for P01's initial observation.")
            try await finishTransactionPrecisionObservation([iterator], database: fixture.database)
            return
        }
        let idColumn = ObservationCertifiedKeyColumn(
            columnName: "id",
            columnIndex: 1,
            dataType: "UUID"
        )
        #expect(identity == warmed.identitiesByTable[fixture.cachedTable.name])
        #expect(domains.valuesByColumn[idColumn] == Set([.uuid(observedID)]))
        let initialExecutionCount = try #require(
            await coordinator.observationExecutionCountsForTesting[subscriptionID]
        )
        #expect(initialExecutionCount == 1)

        let unrelatedTransaction = try await beginWarmedTransaction(fixture, warmed: warmed)
        try await unrelatedTransaction.execute(
            transactionPrecisionInsert(unrelatedID, into: fixture.cachedTable)
        )
        #expect(await coordinator.armPublicationRouteCaptureForTesting())
        try await unrelatedTransaction.commit()
        let unrelatedPublication = try #require(
            await coordinator.takePublicationRouteCaptureForTesting()
        )
        #expect(unrelatedPublication.kind == .certifiedKeyDomains)
        #expect(unrelatedPublication.matchingRouteCount == 0)
        #expect(
            await coordinator.observationExecutionCountsForTesting[subscriptionID]
                == initialExecutionCount
        )

        let matchingTransaction = try await beginWarmedTransaction(fixture, warmed: warmed)
        try await matchingTransaction.execute(
            transactionPrecisionInsert(observedID, into: fixture.cachedTable)
        )
        #expect(await coordinator.armPublicationRouteCaptureForTesting())
        try await matchingTransaction.commit()
        let matchingPublication = try #require(
            await coordinator.takePublicationRouteCaptureForTesting()
        )
        #expect(matchingPublication.kind == .certifiedKeyDomains)
        #expect(matchingPublication.matchingRouteCount == 1)
        let converged = try #require(try await iterator.next())
        #expect(converged.rows.count == 1)
        #expect(converged.rows.first?["id"] == .uuid(observedID))
        #expect(
            await coordinator.observationExecutionCountsForTesting[subscriptionID]
                == initialExecutionCount + 1
        )
        try await finishTransactionPrecisionObservation([iterator], database: fixture.database)
    }

    @Test("D6 P02 same-relation transaction mutations publish the exact key union")
    func sameRelationTransactionMutationsPublishKeyUnion() async throws {
        let fixture = try await makeLiveTransactionPrecisionFixture()
        let coordinator = fixture.database.observationCoordinator
        await coordinator.installTestControl(ObservationRefreshTestControl())
        let warmed = try await warmTransactionPrecisionRelations(
            fixture,
            tables: [fixture.cachedTable]
        )
        let firstID = try #require(UUID(uuidString: "123e4567-e89b-12d3-a456-426614174203"))
        let secondID = try #require(UUID(uuidString: "123e4567-e89b-12d3-a456-426614174204"))
        let transaction = try await beginWarmedTransaction(fixture, warmed: warmed)
        try await transaction.execute(transactionPrecisionInsert(firstID, into: fixture.cachedTable))
        try await transaction.execute(transactionPrecisionInsert(secondID, into: fixture.cachedTable))

        let state = try #require(
            await fixture.connection.runtime.transactionCatalogProofStateForTesting(
                transaction.reservationId
            )
        )
        let identity = try #require(warmed.identitiesByTable[fixture.cachedTable.name])
        let idColumn = ObservationCertifiedKeyColumn(
            columnName: "id",
            columnIndex: 1,
            dataType: "UUID"
        )
        let expectedDomains = try #require(
            ObservationKeyDomains(
                valuesByColumn: [idColumn: [.uuid(firstID), .uuid(secondID)]]
            )
        )
        let expectedImpact = ObservationInvalidation.certifiedKeyDomains(identity, expectedDomains)
        #expect(state.observationInvalidation == expectedImpact)
        #expect(!state.isGlobal)

        let impactCapture = TransactionPrecisionImpactCapture()
        await coordinator.installInvalidationTestHookForTesting { impact in
            await impactCapture.record(impact)
        }
        #expect(await coordinator.armPublicationRouteCaptureForTesting())
        try await transaction.commit()
        #expect(await impactCapture.impact() == expectedImpact)
        let publication = try #require(await coordinator.takePublicationRouteCaptureForTesting())
        #expect(publication.kind == .certifiedKeyDomains)
        #expect(publication.matchingRouteCount == 0)
        await coordinator.installInvalidationTestHookForTesting(nil)
        await coordinator.installTestControl(nil)
    }

    @Test("D6 P03 later mutation drops a missing shared-column restriction")
    func laterMutationDropsMissingSharedColumnRestriction() async throws {
        let fixture = try await makeLiveTransactionPrecisionFixture()
        let coordinator = fixture.database.observationCoordinator
        await coordinator.installTestControl(ObservationRefreshTestControl())
        let warmed = try await warmTransactionPrecisionRelations(
            fixture,
            tables: [fixture.cachedTable]
        )
        let firstID = try #require(UUID(uuidString: "123e4567-e89b-12d3-a456-426614174205"))
        let secondID = try #require(UUID(uuidString: "123e4567-e89b-12d3-a456-426614174206"))
        let transaction = try await beginWarmedTransaction(fixture, warmed: warmed)
        try await transaction.execute(
            SQL.insertInto(fixture.cachedTable, fields: "id", "value")
                .values.values(firstID, Int32(10))
        )
        try await transaction.execute(
            transactionPrecisionInsert(secondID, into: fixture.cachedTable)
        )

        let identity = try #require(warmed.identitiesByTable[fixture.cachedTable.name])
        let idColumn = ObservationCertifiedKeyColumn(
            columnName: "id",
            columnIndex: 1,
            dataType: "UUID"
        )
        let accumulated = try #require(
            await fixture.connection.runtime.transactionCatalogProofStateForTesting(
                transaction.reservationId
            )
        )
        let expectedDomains = try #require(
            ObservationKeyDomains(valuesByColumn: [idColumn: [.uuid(firstID), .uuid(secondID)]])
        )
        #expect(
            accumulated.observationInvalidation
                == .certifiedKeyDomains(identity, expectedDomains)
        )

        let impactCapture = TransactionPrecisionImpactCapture()
        await coordinator.installInvalidationTestHookForTesting { impact in
            await impactCapture.record(impact)
        }
        #expect(await coordinator.armPublicationRouteCaptureForTesting())
        try await transaction.commit()
        #expect(
            await impactCapture.impact()
                == .certifiedKeyDomains(identity, expectedDomains)
        )
        let publication = try #require(await coordinator.takePublicationRouteCaptureForTesting())
        #expect(publication.kind == .certifiedKeyDomains)
        await coordinator.installInvalidationTestHookForTesting(nil)
        await coordinator.installTestControl(nil)
    }

    @Test("D6 P04 same-relation relation-whole mutation dominates prior key impact")
    func sameRelationWholeMutationDominatesKeyImpact() async throws {
        let fixture = try await makeLiveTransactionPrecisionFixture()
        let coordinator = fixture.database.observationCoordinator
        await coordinator.installTestControl(ObservationRefreshTestControl())
        let warmed = try await warmTransactionPrecisionRelations(
            fixture,
            tables: [fixture.cachedTable]
        )
        let insertedID = try #require(UUID(uuidString: "123e4567-e89b-12d3-a456-426614174207"))
        let transaction = try await beginWarmedTransaction(fixture, warmed: warmed)
        try await transaction.execute(transactionPrecisionInsert(insertedID, into: fixture.cachedTable))
        try await transaction.execute(
            SQL.update(fixture.cachedTable)
                .set[items: fixture.cachedTable.column("value") == Int32(42)]
        )

        let identity = try #require(warmed.identitiesByTable[fixture.cachedTable.name])
        let state = try #require(
            await fixture.connection.runtime.transactionCatalogProofStateForTesting(
                transaction.reservationId
            )
        )
        #expect(state.observationInvalidation == .certifiedRelation(identity))
        #expect(!state.isGlobal)
        let impactCapture = TransactionPrecisionImpactCapture()
        await coordinator.installInvalidationTestHookForTesting { impact in
            await impactCapture.record(impact)
        }
        #expect(await coordinator.armPublicationRouteCaptureForTesting())
        try await transaction.commit()
        #expect(await impactCapture.impact() == .certifiedRelation(identity))
        let publication = try #require(await coordinator.takePublicationRouteCaptureForTesting())
        #expect(publication.kind == .certifiedRelation)
        await coordinator.installInvalidationTestHookForTesting(nil)
        await coordinator.installTestControl(nil)
    }

    @Test("D6 P05 different relation identities broaden transaction impact database-wide")
    func differentRelationTransactionMutationsBecomeDatabaseWide() async throws {
        let fixture = try await makeLiveTransactionPrecisionFixture()
        let coordinator = fixture.database.observationCoordinator
        await coordinator.installTestControl(ObservationRefreshTestControl())
        let warmed = try await warmTransactionPrecisionRelations(
            fixture,
            tables: [fixture.cachedTable, fixture.uncachedTable]
        )
        let firstID = try #require(UUID(uuidString: "123e4567-e89b-12d3-a456-426614174208"))
        let secondID = try #require(UUID(uuidString: "123e4567-e89b-12d3-a456-426614174209"))
        let firstIdentity = try #require(warmed.identitiesByTable[fixture.cachedTable.name])
        let secondIdentity = try #require(warmed.identitiesByTable[fixture.uncachedTable.name])
        #expect(firstIdentity.epoch == warmed.epoch)
        #expect(secondIdentity.epoch == warmed.epoch)
        #expect(firstIdentity != secondIdentity)

        let transaction = try await beginWarmedTransaction(fixture, warmed: warmed)
        try await transaction.execute(transactionPrecisionInsert(firstID, into: fixture.cachedTable))
        try await transaction.execute(transactionPrecisionInsert(secondID, into: fixture.uncachedTable))
        let state = try #require(
            await fixture.connection.runtime.transactionCatalogProofStateForTesting(
                transaction.reservationId
            )
        )
        #expect(state.observationInvalidation == .database)
        #expect(state.isGlobal)
        #expect(
            await fixture.connection.runtime.relationMetadataLoadCountForTesting()
                == warmed.metadataLoadCount
        )

        let impactCapture = TransactionPrecisionImpactCapture()
        await coordinator.installInvalidationTestHookForTesting { impact in
            await impactCapture.record(impact)
        }
        #expect(await coordinator.armPublicationRouteCaptureForTesting())
        try await transaction.commit()
        #expect(await impactCapture.impact() == .database)
        let publication = try #require(await coordinator.takePublicationRouteCaptureForTesting())
        #expect(publication.kind == .database)
        await coordinator.installInvalidationTestHookForTesting(nil)
        await coordinator.installTestControl(nil)
    }

    @Test("D6 P07 epoch change before transaction mutation prevents stale precision")
    func epochChangeBeforeTransactionMutationPreventsStalePrecision() async throws {
        let fixture = try await makeLiveTransactionPrecisionFixture()
        let coordinator = fixture.database.observationCoordinator
        let warmed = try await warmTransactionPrecisionRelations(
            fixture,
            tables: [fixture.cachedTable]
        )
        let transaction = try await beginWarmedTransaction(fixture, warmed: warmed)

        let ddlConnection = try fixture.database.connect()
        let ddlName = "tx_precision_epoch_p07_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        try await ddlConnection.execute(
            SQL.raw("CREATE TABLE memory.main.\(ddlName) (id INTEGER)")
        )
        let epochAfterDDL = await coordinator.catalogProofStateForTesting.currentEpoch
        #expect(epochAfterDDL.rawValue > warmed.epoch.rawValue)

        let insertedID = try #require(UUID(uuidString: "123e4567-e89b-12d3-a456-426614174210"))
        try await transaction.execute(
            transactionPrecisionInsert(insertedID, into: fixture.cachedTable)
        )
        let state = try #require(
            await fixture.connection.runtime.transactionCatalogProofStateForTesting(
                transaction.reservationId
            )
        )
        #expect(state.observationInvalidation == .database)
        #expect(state.isGlobal)
        #expect(
            await fixture.connection.runtime.relationMetadataLoadCountForTesting()
                == warmed.metadataLoadCount
        )
        try await transaction.rollback()
    }

    @Test("D6 P08 unknown transaction operation broadens impact and holds one token through publication")
    func unknownTransactionOperationBroadensAndHoldsUncertaintyThroughPublication() async throws {
        let fixture = try await makeLiveTransactionPrecisionFixture()
        let coordinator = fixture.database.observationCoordinator
        await coordinator.installTestControl(ObservationRefreshTestControl())
        let warmed = try await warmTransactionPrecisionRelations(
            fixture,
            tables: [fixture.cachedTable]
        )
        let transaction = try await beginWarmedTransaction(fixture, warmed: warmed)
        let insertedID = try #require(UUID(uuidString: "123e4567-e89b-12d3-a456-426614174211"))
        try await transaction.execute(transactionPrecisionInsert(insertedID, into: fixture.cachedTable))
        let ddlName = "tx_precision_unknown_p08_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        try await transaction.execute(SQL.raw("CREATE TABLE memory.main.\(ddlName) (id INTEGER)"))

        let proof = try #require(
            await fixture.connection.runtime.transactionCatalogProofStateForTesting(
                transaction.reservationId
            )
        )
        #expect(proof.isGlobal)
        #expect(proof.observationInvalidation == .database)
        #expect(proof.holdsUncertaintyToken)
        #expect(await coordinator.catalogProofStateForTesting.activeUncertaintyCount == 1)

        let gate = TransactionPrecisionPublicationGate()
        await coordinator.installInvalidationTestHookForTesting { invalidation in
            await gate.pause(invalidation)
        }
        let commitTask = Task {
            do {
                try await transaction.commit()
                await gate.finish()
            } catch {
                await gate.finish()
                throw error
            }
        }
        guard let hookImpact = await gate.waitUntilPauseOrFinish() else {
            try await commitTask.value
            Issue.record("Expected the transaction's database publication hook.")
            await coordinator.installTestControl(nil)
            return
        }
        #expect(hookImpact == .database)
        #expect(await coordinator.catalogProofStateForTesting.activeUncertaintyCount == 1)
        #expect(await coordinator.armPublicationRouteCaptureForTesting())
        await gate.resume()
        try await commitTask.value

        let publication = try #require(await coordinator.takePublicationRouteCaptureForTesting())
        #expect(publication.kind == .database)
        #expect(await coordinator.catalogProofStateForTesting.activeUncertaintyCount == 0)
        await coordinator.installInvalidationTestHookForTesting(nil)
        await coordinator.installTestControl(nil)
    }

    @Test("D6 P09 rollback publishes safe precise impact and removes the transaction row")
    func preciseTransactionRollbackPublishesAndRemovesRow() async throws {
        let fixture = try await makeLiveTransactionPrecisionFixture()
        let coordinator = fixture.database.observationCoordinator
        await coordinator.installTestControl(ObservationRefreshTestControl())
        let warmed = try await warmTransactionPrecisionRelations(
            fixture,
            tables: [fixture.cachedTable]
        )
        let insertedID = try #require(UUID(uuidString: "123e4567-e89b-12d3-a456-426614174212"))
        let transaction = try await beginWarmedTransaction(fixture, warmed: warmed)
        try await transaction.execute(transactionPrecisionInsert(insertedID, into: fixture.cachedTable))

        let identity = try #require(warmed.identitiesByTable[fixture.cachedTable.name])
        let idColumn = ObservationCertifiedKeyColumn(
            columnName: "id",
            columnIndex: 1,
            dataType: "UUID"
        )
        let domains = try #require(
            ObservationKeyDomains(valuesByColumn: [idColumn: [.uuid(insertedID)]])
        )
        let expectedImpact = ObservationInvalidation.certifiedKeyDomains(identity, domains)
        let impactCapture = TransactionPrecisionImpactCapture()
        await coordinator.installInvalidationTestHookForTesting { impact in
            await impactCapture.record(impact)
        }
        #expect(await coordinator.armPublicationRouteCaptureForTesting())
        try await transaction.rollback()
        #expect(await impactCapture.impact() == expectedImpact)
        let publication = try #require(await coordinator.takePublicationRouteCaptureForTesting())
        #expect(publication.kind == .certifiedKeyDomains)

        let observerConnection = try fixture.database.connect()
        let persisted = try await observerConnection.query(
            SQL.select(fixture.cachedTable.column("id")).from(fixture.cachedTable)
        )
        #expect(persisted.rows.isEmpty)
        await coordinator.installInvalidationTestHookForTesting(nil)
        await coordinator.installTestControl(nil)
    }

    @Test("D7 P10 reusable Statement accumulates exact key domains inside a transaction")
    func reusableStatementMutationAccumulatesExactKeyDomainsInsideTransaction() async throws {
        let fixture = try await makeLiveTransactionPrecisionFixture()
        let coordinator = fixture.database.observationCoordinator
        await coordinator.installTestControl(ObservationRefreshTestControl())
        let warmed = try await warmTransactionPrecisionRelations(
            fixture,
            tables: [fixture.cachedTable]
        )
        let statement = try await fixture.connection.prepare { parameters in
            SQL.insertInto(fixture.cachedTable, fields: "id", "value")
                .values.values(parameters.parameter(), parameters.parameter())
        }
        #expect(await fixture.connection.runtime.isCatalogCoreTaintedForTesting() == false)
        let transaction = try await beginWarmedTransaction(fixture, warmed: warmed)
        let firstID = try #require(UUID(uuidString: "123e4567-e89b-12d3-a456-426614174213"))
        let statementID = try #require(UUID(uuidString: "123e4567-e89b-12d3-a456-426614174214"))
        try await transaction.execute(transactionPrecisionInsert(firstID, into: fixture.cachedTable))
        try await statement.execute(on: transaction, statementID, Int32(8))

        let state = try #require(
            await fixture.connection.runtime.transactionCatalogProofStateForTesting(
                transaction.reservationId
            )
        )
        guard case .certifiedKeyDomains(let identity, let domains) = state.observationInvalidation else {
            Issue.record("Expected the transaction Statement to accumulate its current key domain precisely.")
            try await transaction.rollback()
            return
        }
        let expectedIdentity = try #require(warmed.identitiesByTable[fixture.cachedTable.name])
        let idColumn = ObservationCertifiedKeyColumn(
            columnName: "id",
            columnIndex: 1,
            dataType: "UUID"
        )
        let expectedDomains = try #require(
            ObservationKeyDomains(valuesByColumn: [idColumn: [.uuid(firstID), .uuid(statementID)]])
        )
        #expect(identity == expectedIdentity)
        #expect(domains == expectedDomains)
        #expect(!state.isGlobal)
        let impactCapture = TransactionPrecisionImpactCapture()
        await coordinator.installInvalidationTestHookForTesting { impact in
            await impactCapture.record(impact)
        }
        #expect(await coordinator.armPublicationRouteCaptureForTesting())
        try await transaction.commit()
        #expect(await impactCapture.impact() == .certifiedKeyDomains(expectedIdentity, expectedDomains))
        let publication = try #require(await coordinator.takePublicationRouteCaptureForTesting())
        #expect(publication.kind == .certifiedKeyDomains)
        await coordinator.installInvalidationTestHookForTesting(nil)
        await coordinator.installTestControl(nil)
    }

    @Test("D6 P11 transaction Appender remains database-wide after precise DML")
    func transactionAppenderRemainsDatabaseWideAfterPreciseMutation() async throws {
        let fixture = try await makeLiveTransactionPrecisionFixture()
        let coordinator = fixture.database.observationCoordinator
        await coordinator.installTestControl(ObservationRefreshTestControl())
        let warmed = try await warmTransactionPrecisionRelations(
            fixture,
            tables: [fixture.cachedTable]
        )
        let transaction = try await beginWarmedTransaction(fixture, warmed: warmed)
        let firstID = try #require(UUID(uuidString: "123e4567-e89b-12d3-a456-426614174215"))
        let appenderID = try #require(UUID(uuidString: "123e4567-e89b-12d3-a456-426614174216"))
        try await transaction.execute(transactionPrecisionInsert(firstID, into: fixture.cachedTable))
        try await transaction.appender(to: fixture.cachedTable) { appender in
            try await appender.append(appenderID, Int32(9))
        }

        let state = try #require(
            await fixture.connection.runtime.transactionCatalogProofStateForTesting(
                transaction.reservationId
            )
        )
        #expect(state.observationInvalidation == .database)
        #expect(state.isGlobal)
        let impactCapture = TransactionPrecisionImpactCapture()
        await coordinator.installInvalidationTestHookForTesting { impact in
            await impactCapture.record(impact)
        }
        #expect(await coordinator.armPublicationRouteCaptureForTesting())
        try await transaction.commit()
        #expect(await impactCapture.impact() == .database)
        let publication = try #require(await coordinator.takePublicationRouteCaptureForTesting())
        #expect(publication.kind == .database)
        await coordinator.installInvalidationTestHookForTesting(nil)
        await coordinator.installTestControl(nil)
    }
}
