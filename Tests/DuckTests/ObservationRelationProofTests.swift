@testable import Duck
import SQL
import Testing

private actor RelationProofGate {
    private var reachedWaiters: [CheckedContinuation<Void, Never>] = []
    private var resumeContinuation: CheckedContinuation<Void, Never>?
    private var didReach = false
    private var snapshotFacts: ObservationRelationFacts?

    func pause(with facts: ObservationRelationFacts) async {
        snapshotFacts = facts
        didReach = true
        let waiters = reachedWaiters
        reachedWaiters.removeAll()
        for waiter in waiters {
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
            reachedWaiters.append(continuation)
        }
    }

    func resume() {
        let continuation = resumeContinuation
        resumeContinuation = nil
        continuation?.resume()
    }

    func capturedFacts() -> ObservationRelationFacts? {
        snapshotFacts
    }
}

private func qualifiedRelation(
    _ table: String,
    catalog: String = "memory",
    schema: String = "main"
) -> DB.Schema.Table {
    DB.Catalog(catalog).schema(schema).table(table)
}

private func relationLookupKey(
    from query: any SQLable
) -> ObservationRelationLookupKey? {
    guard let snapshot = try? PreparedQuerySnapshot(query) else {
        return nil
    }
    guard case .complete(let semantics) = snapshot.preparationTrace,
          case .directSelect(let select) = semantics.statement else {
        return nil
    }
    return ObservationRelationLookupKey(relationReference: select.relation)
}

private func relationQuery(_ relation: DB.Schema.Table) -> any SQLable {
    SQL.select(relation.column("id")).from(relation)
}

private func syntheticRelationFacts(
    for key: ObservationRelationLookupKey,
    epoch: ObservationCatalogEpoch,
    tableOid: UInt64 = 30,
    catalogType: String = "duckdb",
    isInternal: Bool = false,
    isTemporary: Bool = false,
    isBaseTable: Bool = true,
    columnFactsAreComplete: Bool = true,
    triggerCount: UInt64 = 0,
    checkConstraintCount: UInt64 = 0,
    hasDefault: Bool = false,
    isGenerated: Bool = false,
    generationExpression: String? = nil
) -> ObservationRelationFacts {
    let column = ObservationRelationColumnFacts(
        columnName: "id",
        dataType: "INTEGER",
        hasDefault: hasDefault,
        isGenerated: isGenerated,
        generationExpression: generationExpression,
        isNullable: false,
        columnIndex: 1
    )
    return ObservationRelationFacts(
        identity: ObservationCertifiedRelationIdentity(
            epoch: epoch,
            databaseName: key.catalog,
            schemaName: key.schema,
            tableName: key.table,
            databaseOid: 10,
            schemaOid: 20,
            tableOid: tableOid
        ),
        columnsByName: [column.columnName: column],
        catalogType: catalogType,
        isInternal: isInternal,
        isTemporary: isTemporary,
        isBaseTable: isBaseTable,
        columnFactsAreComplete: columnFactsAreComplete,
        triggerCount: triggerCount,
        checkConstraintCount: checkConstraintCount,
        hasPrimaryKey: true,
        indexCount: 1
    )
}

@Suite("ObservationRelationProofTests")
struct ObservationRelationProofTests {
    @Test("Only exact catalog schema table SQL references form lookup keys")
    func structuralQualificationIsFullyQualifiedAndExact() throws {
        let relation = qualifiedRelation(
            "Table_MiXeD",
            catalog: "Catalog_MiXeD",
            schema: "Schema_MiXeD"
        )
        let key = try #require(relationLookupKey(from: relationQuery(relation)))
        #expect(key.catalog == "Catalog_MiXeD")
        #expect(key.schema == "Schema_MiXeD")
        #expect(key.table == "Table_MiXeD")

        let schemaOnly = DB.Schema("Schema_MiXeD").table("Table_MiXeD")
        let tableOnly = DB.Table("Table_MiXeD")
        let emptyTable = qualifiedRelation("", catalog: "Catalog_MiXeD", schema: "Schema_MiXeD")
        #expect(relationLookupKey(from: relationQuery(schemaOnly)) == nil)
        #expect(relationLookupKey(from: SQL.select(tableOnly.column("id")).from(tableOnly)) == nil)
        #expect(relationLookupKey(from: relationQuery(emptyTable)) == nil)
    }

    @Test("Public metadata proves exact OID identity and warm cache avoids another snapshot")
    func publicMetadataIdentityAndWarmCache() async throws {
        let database = try Database.Runtime()
        let setup = try database.connect()
        let table = qualifiedRelation("relation_identity")
        try await setup.execute(
            SQL.create.table[any: table].tableDefinitions(
                NewColumn("id", .integer).primaryKey(),
                NewColumn("label", .varchar).notNull()
            )
        )

        let proof = try database.connect()
        let key = try #require(relationLookupKey(from: relationQuery(table)))
        let coordinator = database.observationCoordinator
        await coordinator.installTestControl(ObservationRefreshTestControl())
        let registration = await coordinator.register(initial: .database)
        #expect(await coordinator.armDatabasePublicationCaptureForTesting())
        let initialProofState = await coordinator.catalogProofStateForTesting
        let first = try #require(await proof.runtime.relationFacts(for: key, authority: proof.authority))
        #expect(first.identity.databaseName == "memory")
        #expect(first.identity.schemaName == "main")
        #expect(first.identity.tableName == "relation_identity")
        #expect(first.identity.databaseOid > 0)
        #expect(first.identity.schemaOid > 0)
        #expect(first.identity.tableOid > 0)
        #expect(first.columnsByName["id"]?.dataType == "INTEGER")
        #expect(first.columnsByName["id"]?.isNullable == false)
        #expect(first.columnsByName["label"]?.dataType == "VARCHAR")
        #expect(first.readEligibility)
        #expect(first.mutationEffectEligibility)
        #expect(await proof.runtime.isCatalogCoreTaintedForTesting() == false)
        let loadedProofState = await coordinator.catalogProofStateForTesting
        #expect(loadedProofState.currentEpoch == initialProofState.currentEpoch)
        #expect(loadedProofState.activeUncertaintyCount == 0)
        #expect(await coordinator.takeDatabasePublicationCaptureForTesting() == nil)
        #expect(await proof.runtime.relationMetadataLoadCountForTesting() == 1)
        #expect(await coordinator.relationFactsCacheCountForTesting == 1)

        let warm = try #require(await proof.runtime.relationFacts(for: key, authority: proof.authority))
        #expect(warm == first)
        #expect(warm.identity == first.identity)
        #expect(await proof.runtime.relationMetadataLoadCountForTesting() == 1)
        await coordinator.unregister(registration.id)
    }

    @Test("Mutation facts allow only source-proven constraints and exclude other effects")
    func mutationEffectEligibility() async throws {
        let database = try Database.Runtime()
        let setup = try database.connect()
        let parent = qualifiedRelation("relation_effect_parent")
        let eligible = qualifiedRelation("relation_effect_eligible")
        try await setup.execute(
            SQL.create.table[any: parent].tableDefinitions(
                NewColumn("id", .integer).primaryKey()
            )
        )
        try await setup.execute(
            SQL.create.table[any: eligible].tableDefinitions(
                NewColumn("id", .integer).primaryKey(),
                NewColumn("natural_key", .integer).unique().notNull(),
                NewColumn("parent_id", .integer)
                    .notNull()
                    .constraint(expression: SQL.references[any: parent])
            )
        )

        let proof = try database.connect()
        let eligibleKey = try #require(relationLookupKey(from: relationQuery(eligible)))
        let allowed = try #require(
            await proof.runtime.relationFacts(for: eligibleKey, authority: proof.authority)
        )
        #expect(allowed.readEligibility)
        #expect(allowed.mutationEffectEligibility)
        #expect(allowed.triggerCount == 0)
        #expect(allowed.checkConstraintCount == 0)
        #expect(allowed.hasPrimaryKey)
        #expect(allowed.indexCount > 0)
        #expect(allowed.columnsByName["parent_id"]?.isNullable == false)

        let defaultTable = qualifiedRelation("relation_effect_default")
        try await setup.execute(
            SQL.create.table[any: defaultTable].tableDefinitions(
                NewColumn("id", .integer),
                NewColumn("value", .integer).constraint(expression: SQL.raw("DEFAULT 7"))
            )
        )
        let defaultKey = try #require(relationLookupKey(from: relationQuery(defaultTable)))
        let defaultFacts = try #require(
            await proof.runtime.relationFacts(for: defaultKey, authority: proof.authority)
        )
        #expect(defaultFacts.readEligibility)
        #expect(defaultFacts.columnsByName["value"]?.hasDefault == true)
        #expect(!defaultFacts.mutationEffectEligibility)

        let checkTable = qualifiedRelation("relation_effect_check")
        try await setup.execute(
            SQL.create.table[any: checkTable].tableDefinitions(
                NewColumn("id", .integer).check(SQL.raw("id > 0"))
            )
        )
        let checkKey = try #require(relationLookupKey(from: relationQuery(checkTable)))
        let checkFacts = try #require(
            await proof.runtime.relationFacts(for: checkKey, authority: proof.authority)
        )
        #expect(checkFacts.checkConstraintCount > 0)
        #expect(!checkFacts.mutationEffectEligibility)

        let generatedTable = qualifiedRelation("relation_effect_generated")
        try await setup.execute(
            SQL.raw(
                "CREATE TABLE memory.main.relation_effect_generated (base INTEGER, derived INTEGER GENERATED ALWAYS AS (base + 1))"
            )
        )
        let generatedKey = try #require(relationLookupKey(from: relationQuery(generatedTable)))
        let generatedFacts = try #require(
            await proof.runtime.relationFacts(for: generatedKey, authority: proof.authority)
        )
        #expect(generatedFacts.columnsByName["derived"]?.isGenerated == true)
        #expect(generatedFacts.columnsByName["derived"]?.generationExpression != nil)
        #expect(!generatedFacts.mutationEffectEligibility)

        let epoch = try #require(await database.observationCoordinator.captureCleanCatalogEpoch())
        let baseline = syntheticRelationFacts(for: eligibleKey, epoch: epoch)
        #expect(baseline.mutationEffectEligibility)
        #expect(!syntheticRelationFacts(for: eligibleKey, epoch: epoch, triggerCount: 1).mutationEffectEligibility)
        #expect(!syntheticRelationFacts(for: eligibleKey, epoch: epoch, isTemporary: true).readEligibility)
        #expect(!syntheticRelationFacts(for: eligibleKey, epoch: epoch, isInternal: true).readEligibility)
        #expect(!syntheticRelationFacts(for: eligibleKey, epoch: epoch, catalogType: "sqlite").readEligibility)
        #expect(!syntheticRelationFacts(for: eligibleKey, epoch: epoch, isBaseTable: false).readEligibility)
        #expect(!syntheticRelationFacts(for: eligibleKey, epoch: epoch, columnFactsAreComplete: false).mutationEffectEligibility)
        #expect(!syntheticRelationFacts(for: eligibleKey, epoch: epoch, hasDefault: true).mutationEffectEligibility)
        #expect(!syntheticRelationFacts(
            for: eligibleKey,
            epoch: epoch,
            isGenerated: true,
            generationExpression: "id + 1"
        ).mutationEffectEligibility)
    }

    @Test("Views, temp relations, attached catalogs, and exact-name mismatches stay unproven")
    func partialAmbiguousAndUnsupportedRelationsAreRejected() async throws {
        let database = try Database.Runtime()
        let setup = try database.connect()
        let base = qualifiedRelation("relation_reject_base")
        try await setup.execute(
            SQL.create.table[any: base].tableDefinitions(NewColumn("id", .integer))
        )
        try await setup.execute(
            SQL.raw("CREATE VIEW memory.main.relation_reject_view AS SELECT 1 AS id")
        )

        let proof = try database.connect()
        let baseKey = try #require(relationLookupKey(from: relationQuery(base)))
        let wrongCatalog = try #require(relationLookupKey(from: relationQuery(
            qualifiedRelation("relation_reject_base", catalog: "wrong_catalog")
        )))
        let wrongSchema = try #require(relationLookupKey(from: relationQuery(
            qualifiedRelation("relation_reject_base", schema: "wrong_schema")
        )))
        let wrongTable = try #require(relationLookupKey(from: relationQuery(
            qualifiedRelation("relation_reject_other")
        )))
        #expect(await proof.runtime.relationFacts(for: wrongCatalog, authority: proof.authority) == nil)
        #expect(await proof.runtime.relationFacts(for: wrongSchema, authority: proof.authority) == nil)
        #expect(await proof.runtime.relationFacts(for: wrongTable, authority: proof.authority) == nil)

        let view = qualifiedRelation("relation_reject_view")
        let viewKey = try #require(relationLookupKey(from: relationQuery(view)))
        #expect(await proof.runtime.relationFacts(for: viewKey, authority: proof.authority) == nil)

        try await setup.execute(SQL.raw("ATTACH ':memory:' AS relation_attached"))
        let attached = qualifiedRelation("relation_attached_table", catalog: "relation_attached")
        try await setup.execute(
            SQL.create.table[any: attached].tableDefinitions(NewColumn("id", .integer))
        )
        let attachedProof = try database.connect()
        let attachedKey = try #require(relationLookupKey(from: relationQuery(attached)))
        #expect(await attachedProof.runtime.relationFacts(for: attachedKey, authority: attachedProof.authority) == nil)
        #expect(await attachedProof.runtime.relationFacts(for: baseKey, authority: attachedProof.authority) == nil)

        let temporaryDatabase = try Database.Runtime()
        let temporaryConnection = try temporaryDatabase.connect()
        try await temporaryConnection.execute(SQL.raw("CREATE TEMP TABLE relation_temp_only (id INTEGER)"))
        let temporaryKey = try #require(relationLookupKey(from: relationQuery(
            qualifiedRelation("relation_temp_only", catalog: "temp")
        )))
        #expect(await temporaryConnection.runtime.relationFacts(
            for: temporaryKey,
            authority: temporaryConnection.authority
        ) == nil)
        #expect(await temporaryConnection.runtime.relationMetadataLoadCountForTesting() == 0)
    }

    @Test("Cache install and lookup require a current clean epoch and evict within the fixed bound")
    func boundedEpochCache() async throws {
        let coordinator = ObservationCoordinator()
        let epoch = try #require(await coordinator.captureCleanCatalogEpoch())
        let key = try #require(relationLookupKey(from: relationQuery(qualifiedRelation("relation_cache_first"))))
        let facts = syntheticRelationFacts(for: key, epoch: epoch)
        #expect(await coordinator.installRelationFacts(facts, for: key, expectedEpoch: epoch))
        #expect(await coordinator.cachedRelationFacts(for: key, expectedEpoch: epoch) == facts)
        #expect(await coordinator.installRelationFacts(
            facts,
            for: key,
            expectedEpoch: ObservationCatalogEpoch(rawValue: epoch.rawValue + 1)
        ) == false)

        let token = await coordinator.enterCatalogUncertainty()
        #expect(await coordinator.cachedRelationFacts(for: key, expectedEpoch: epoch) == nil)
        let during = syntheticRelationFacts(for: key, epoch: token.enteredAt)
        #expect(await coordinator.installRelationFacts(
            during,
            for: key,
            expectedEpoch: token.enteredAt
        ) == false)
        #expect(await coordinator.relationFactsCacheCountForTesting == 0)
        #expect(await coordinator.releaseCatalogUncertainty(token))
        #expect(await coordinator.installRelationFacts(facts, for: key, expectedEpoch: epoch) == false)

        let bounded = ObservationCoordinator()
        let boundedEpoch = try #require(await bounded.captureCleanCatalogEpoch())
        var keys: [ObservationRelationLookupKey] = []
        for ordinal in 0...ObservationCoordinator.relationFactsCacheCapacity {
            let table = qualifiedRelation("relation_cache_\(ordinal)")
            let candidate = try #require(relationLookupKey(from: relationQuery(table)))
            keys.append(candidate)
            let candidateFacts = syntheticRelationFacts(
                for: candidate,
                epoch: boundedEpoch,
                tableOid: UInt64(ordinal + 1)
            )
            #expect(await bounded.installRelationFacts(
                candidateFacts,
                for: candidate,
                expectedEpoch: boundedEpoch
            ))
        }
        #expect(await bounded.relationFactsCacheCountForTesting == ObservationCoordinator.relationFactsCacheCapacity)
        #expect(await bounded.cachedRelationFacts(for: keys[0], expectedEpoch: boundedEpoch) == nil)
        #expect(await bounded.cachedRelationFacts(for: keys[keys.count - 1], expectedEpoch: boundedEpoch) != nil)
    }

    @Test("A catalog epoch change rejects a completed old metadata snapshot before cache install")
    func staleSnapshotInstallRejected() async throws {
        let database = try Database.Runtime()
        let setup = try database.connect()
        let table = qualifiedRelation("relation_stale_snapshot")
        try await setup.execute(
            SQL.create.table[any: table].tableDefinitions(NewColumn("id", .integer))
        )
        let proof = try database.connect()
        let key = try #require(relationLookupKey(from: relationQuery(table)))
        let gate = RelationProofGate()
        await proof.runtime.installRelationFactsBeforeInstallTestHookForTesting { facts in
            await gate.pause(with: facts)
        }

        let snapshotLoad = Task {
            await proof.runtime.relationFacts(for: key, authority: proof.authority)
        }
        await gate.waitUntilReached()
        let oldSnapshotFacts = try #require(await gate.capturedFacts())
        let oldEpoch = try #require(await database.observationCoordinator.captureCleanCatalogEpoch())
        #expect(oldSnapshotFacts.identity.epoch == oldEpoch)
        try await setup.execute(SQL.drop.table[any: table])
        try await setup.execute(
            SQL.create.table[any: table].tableDefinitions(NewColumn("id", .integer))
        )
        let currentEpoch = try #require(await database.observationCoordinator.captureCleanCatalogEpoch())
        #expect(currentEpoch != oldEpoch)

        await gate.resume()
        #expect(await snapshotLoad.value == nil)
        #expect(await database.observationCoordinator.relationFactsCacheCountForTesting == 0)

        let newFacts = try #require(
            await proof.runtime.relationFacts(for: key, authority: proof.authority)
        )
        #expect(newFacts.identity.epoch == currentEpoch)
        #expect(newFacts.identity != oldSnapshotFacts.identity)
        #expect(
            newFacts.identity.epoch != oldSnapshotFacts.identity.epoch
                || newFacts.identity.tableOid != oldSnapshotFacts.identity.tableOid
        )
        #expect(await proof.runtime.relationMetadataLoadCountForTesting() == 2)
    }

    @Test("An active explicit transaction cache miss starts no metadata snapshot")
    func activeTransactionCacheMissDoesNotInjectMetadata() async throws {
        let database = try Database.Runtime()
        let connection = try database.connect()
        let relation = qualifiedRelation("relation_active_transaction")
        let key = try #require(relationLookupKey(from: relationQuery(relation)))
        let transaction = try await connection.transaction()
        let initialLoadCount = await connection.runtime.relationMetadataLoadCountForTesting()

        #expect(await connection.runtime.relationFacts(for: key, authority: connection.authority) == nil)
        #expect(await connection.runtime.relationMetadataLoadCountForTesting() == initialLoadCount)
        #expect(await connection.runtime.isManualTransactionLive(authority: connection.authority))
        let result = try await transaction.query(SQL.select(Fn.cast(Int32(17), .integer) => "proof_value"))
        #expect(result.rows.first?["proof_value"] == .int32(17))
        #expect(await connection.runtime.relationMetadataLoadCountForTesting() == initialLoadCount)
        try await transaction.rollback()
    }
}
