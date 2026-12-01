import Foundation
@testable import Duck
import SQL
import Testing

private struct D5KeyRoutingFixture {
    let runtime: Database.Runtime
    let pool: ConnectionPool
    let table: DB.Schema.Table
}

private func d5KeyRoutingTable(_ name: String) -> DB.Schema.Table {
    DB.Catalog("memory").schema("main").table(name)
}

private func makeD5UUIDFixture(_ name: String) async throws -> D5KeyRoutingFixture {
    let runtime = try Database.Runtime()
    let table = d5KeyRoutingTable(name)
    let setup = try runtime.connect()
    try await setup.execute(
        SQL.create.table[any: table].tableDefinitions(
            NewColumn("id", .uuid),
            NewColumn("tenant", .integer),
            NewColumn("value", .integer),
            NewColumn("tag", .text)
        )
    )
    let pool = try await runtime.canonicalPool()
    return D5KeyRoutingFixture(runtime: runtime, pool: pool, table: table)
}

private func d5SelectById(_ table: DB.Schema.Table, _ id: UUID) -> any SQLable {
    SQL.select(table.column("id"), table.column("tenant"), table.column("value"))
        .from(table)
        .where(table.column("id") == id)
}

private func d5Insert(
    _ id: UUID,
    tenant: Int32 = 1,
    value: Int32 = 0,
    into table: DB.Schema.Table
) -> any SQLable {
    SQL.insertInto(table, fields: "id", "tenant", "value")
        .values.values(id, tenant, value)
}

private func d5Candidate(
    _ query: any SQLable,
    on runtime: Database.Runtime
) async throws -> ObservationRelationCandidate? {
    let connection = try runtime.connect()
    let result = try await connection.refreshObservation(PreparedQuerySnapshot(query))
    return result.relationCandidate
}

private func finishD5Observations(
    _ iterators: [QueryObservation.AsyncIterator],
    fixture: D5KeyRoutingFixture,
    control: ObservationRefreshTestControl
) async throws {
    for iterator in iterators {
        iterator.cancelForTesting()
    }
    await fixture.runtime.observationCoordinator.waitForSubscriptionCountForTesting(0)
    await fixture.runtime.observationCoordinator.installTestControl(nil)
    try await fixture.pool.shutdown()
}

@Suite("ObservationKeyRoutingTests")
struct ObservationKeyRoutingTests {
    @Test("UUID key routing proves a non-vacuous unrelated SQL skip")
    func uuidKeyRoutingSkipsOnlyUnrelatedKeyAndRefreshesRelevantKey() async throws {
        let fixture = try await makeD5UUIDFixture("d5_uuid_plus_zero")
        let coordinator = fixture.runtime.observationCoordinator
        let control = ObservationRefreshTestControl()
        await coordinator.installTestControl(control)
        let observedId = try #require(UUID(uuidString: "123e4567-e89b-12d3-a456-426614174001"))
        let unrelatedId = try #require(UUID(uuidString: "123e4567-e89b-12d3-a456-426614174002"))

        let observation = try fixture.runtime.observe(d5SelectById(fixture.table, observedId))
        var iterator = observation.makeAsyncIterator()
        let initial = try #require(try await iterator.next())
        #expect(initial.rows.isEmpty)

        let dependencies = await coordinator.dependenciesForTesting
        let subscriptionID = try #require(dependencies.keys.first)
        guard case .certifiedKeyDomains(let identity, let domains) = dependencies[subscriptionID] else {
            Issue.record("Expected an exact UUID key-domain dependency for the empty initial result.")
            return
        }
        #expect(identity.tableName == "d5_uuid_plus_zero")
        let (keyColumn, values) = try #require(domains.valuesByColumn.first)
        #expect(keyColumn.columnName == "id")
        #expect(keyColumn.columnIndex == 1)
        #expect(keyColumn.dataType == "UUID")
        #expect(values == [.uuid(observedId)])
        #expect(await coordinator.observationExecutionCountsForTesting[subscriptionID] == 1)

        #expect(await coordinator.armPublicationRouteCaptureForTesting())
        _ = try await fixture.pool.connection { connection in
            try await connection.execute(d5Insert(unrelatedId, into: fixture.table))
        }
        let unrelatedPublication = try #require(
            await coordinator.takePublicationRouteCaptureForTesting()
        )
        #expect(unrelatedPublication.kind == .certifiedKeyDomains)
        #expect(unrelatedPublication.matchingRouteCount == 0)
        #expect(await coordinator.observationExecutionCountsForTesting[subscriptionID] == 1)

        #expect(await coordinator.armPublicationRouteCaptureForTesting())
        _ = try await fixture.pool.connection { connection in
            try await connection.execute(d5Insert(observedId, value: 10, into: fixture.table))
        }
        let relevantPublication = try #require(
            await coordinator.takePublicationRouteCaptureForTesting()
        )
        #expect(relevantPublication.kind == .certifiedKeyDomains)
        #expect(relevantPublication.matchingRouteCount == 1)
        let converged = try #require(try await iterator.next())
        #expect(converged.rows.count == 1)
        #expect(converged.rows.first?["id"] == .uuid(observedId))
        #expect(converged.rows.first?["value"] == .int32(10))
        #expect(await coordinator.observationExecutionCountsForTesting[subscriptionID] == 2)

        try await finishD5Observations([iterator], fixture: fixture, control: control)
    }

    @Test("Nil-binding siblings and multiple AND atoms preserve exact domains")
    func nilBindingSiblingAndMultipleAndAtomsPreserveDomains() async throws {
        let fixture = try await makeD5UUIDFixture("d5_uuid_and_atoms")
        let uuid = try #require(UUID(uuidString: "123e4567-e89b-12d3-a456-426614174010"))
        let nilSiblingQuery = SQL.select(fixture.table.column("id"))
            .from(fixture.table)
            .where(
                (fixture.table.column("tag") == SQLableParts(parts: SQLPartSafeValue("fixed")))
                    && (fixture.table.column("id") == uuid)
            )
        let snapshot = try PreparedQuerySnapshot(nilSiblingQuery)
        guard case .complete(let semantics) = snapshot.preparationTrace,
              case .directSelect(let select) = semantics.statement,
              case .andEqualities(let conjunction) = select.predicate else {
            Issue.record("Expected complete equality semantics for the nil-binding sibling proof.")
            return
        }
        #expect(conjunction.equalities.contains { $0.bindingIndex == nil })
        #expect(conjunction.equalities.contains { $0.bindingIndex != nil })
        let nilSiblingCandidate = try await d5Candidate(nilSiblingQuery, on: fixture.runtime)
        let nilSiblingDomains = try #require(nilSiblingCandidate?.keyDomains)
        #expect(nilSiblingDomains.valuesByColumn.count == 1)
        #expect(try #require(nilSiblingDomains.valuesByColumn.first?.key.columnName) == "id")
        #expect(nilSiblingDomains.valuesByColumn.first?.value == [.uuid(uuid)])

        let multipleAtoms = SQL.select(fixture.table.column("id"))
            .from(fixture.table)
            .where(
                (fixture.table.column("id") == uuid)
                    && (fixture.table.column("tenant") == Int32(7))
            )
        let multipleCandidate = try await d5Candidate(multipleAtoms, on: fixture.runtime)
        let multipleDomains = try #require(multipleCandidate?.keyDomains)
        #expect(multipleDomains.valuesByColumn.count == 2)
        #expect(Set(multipleDomains.valuesByColumn.keys.map(\.columnName)) == ["id", "tenant"])

        try await fixture.pool.shutdown()
    }

    @Test("Unsupported, mismatched, cast, collation, and unrepresented predicates keep whole-relation scope")
    func unsupportedSelectPredicatesDoNotGainKeyPrecision() async throws {
        let fixture = try await makeD5UUIDFixture("d5_uuid_fallbacks")
        let uuid = try #require(UUID(uuidString: "123e4567-e89b-12d3-a456-426614174020"))
        let queries: [any SQLable] = [
            SQL.select(fixture.table.column("id")).from(fixture.table)
                .where(fixture.table.column("tag") == "text"),
            SQL.select(fixture.table.column("id")).from(fixture.table)
                .where(fixture.table.column("tenant") == Int64(7)),
            SQL.select(fixture.table.column("id")).from(fixture.table)
                .where(Fn.cast(fixture.table.column("id"), .uuid) == uuid),
            SQL.select(fixture.table.column("tag")).from(fixture.table)
                .where(fixture.table.column("tag") == SQL.raw("'literal' COLLATE nocase")),
            SQL.select(fixture.table.column("id")).from(fixture.table)
                .where(fixture.table.column("id") != uuid)
        ]
        for query in queries {
            let candidate = try await d5Candidate(query, on: fixture.runtime)
            #expect(candidate?.keyDomains == nil)
        }

        #expect(
            ObservationKeyScalar(value: .string(uuid.uuidString), dataType: "UUID") == nil
        )
        try await fixture.pool.shutdown()
    }

    @Test("Exact UUID and integer widths match real D3 metadata type spellings")
    func exactScalarTierMatchesRealMetadata() async throws {
        let runtime = try Database.Runtime()
        let table = d5KeyRoutingTable("d5_exact_type_matrix")
        let setup = try runtime.connect()
        try await setup.execute(SQL.raw("""
            CREATE TABLE memory.main.d5_exact_type_matrix (
                uuid_value UUID,
                tiny_value TINYINT,
                small_value SMALLINT,
                integer_value INTEGER,
                bigint_value BIGINT,
                utiny_value UTINYINT,
                usmall_value USMALLINT,
                uinteger_value UINTEGER,
                ubigint_value UBIGINT,
                varchar_value VARCHAR,
                boolean_value BOOLEAN,
                float_value FLOAT,
                double_value DOUBLE,
                decimal_value DECIMAL(10, 2),
                huge_value HUGEINT,
                uhuge_value UHUGEINT
            )
            """))

        let uuid = try #require(UUID(uuidString: "123e4567-e89b-12d3-a456-426614174030"))
        let swiftInt: Int = 41
        let swiftUInt: UInt = 42
        let supported: [(String, String, ObservationKeyScalar, any SQLable)] = [
            ("uuid_value", "UUID", .uuid(uuid), SQL.select(table.column("uuid_value")).from(table)
                .where(table.column("uuid_value") == uuid)),
            ("tiny_value", "TINYINT", .int8(1), SQL.select(table.column("tiny_value")).from(table)
                .where(table.column("tiny_value") == Int8(1))),
            ("small_value", "SMALLINT", .int16(2), SQL.select(table.column("small_value")).from(table)
                .where(table.column("small_value") == Int16(2))),
            ("integer_value", "INTEGER", .int32(3), SQL.select(table.column("integer_value")).from(table)
                .where(table.column("integer_value") == Int32(3))),
            ("bigint_value", "BIGINT", .int64(4), SQL.select(table.column("bigint_value")).from(table)
                .where(table.column("bigint_value") == Int64(4))),
            ("utiny_value", "UTINYINT", .uint8(5), SQL.select(table.column("utiny_value")).from(table)
                .where(table.column("utiny_value") == UInt8(5))),
            ("usmall_value", "USMALLINT", .uint16(6), SQL.select(table.column("usmall_value")).from(table)
                .where(table.column("usmall_value") == UInt16(6))),
            ("uinteger_value", "UINTEGER", .uint32(7), SQL.select(table.column("uinteger_value")).from(table)
                .where(table.column("uinteger_value") == UInt32(7))),
            ("ubigint_value", "UBIGINT", .uint64(8), SQL.select(table.column("ubigint_value")).from(table)
                .where(table.column("ubigint_value") == UInt64(8))),
            ("bigint_value", "BIGINT", .int64(Int64(swiftInt)), SQL.select(table.column("bigint_value")).from(table)
                .where(table.column("bigint_value") == swiftInt)),
            ("ubigint_value", "UBIGINT", .uint64(UInt64(swiftUInt)), SQL.select(table.column("ubigint_value")).from(table)
                .where(table.column("ubigint_value") == swiftUInt))
        ]

        for (columnName, dataType, expectedValue, query) in supported {
            let candidate = try await d5Candidate(query, on: runtime)
            let domains = try #require(candidate?.keyDomains)
            let (column, values) = try #require(domains.valuesByColumn.first)
            #expect(domains.valuesByColumn.count == 1)
            #expect(column.columnName == columnName)
            #expect(column.dataType == dataType)
            #expect(values == [expectedValue])
        }

        let bigintColumn = table.column("bigint_value")
        let overCapQuery = SQL.select(bigintColumn).from(table).where(
            (bigintColumn == Int64(0))
                && (bigintColumn == Int64(1))
                && (bigintColumn == Int64(2))
                && (bigintColumn == Int64(3))
                && (bigintColumn == Int64(4))
                && (bigintColumn == Int64(5))
                && (bigintColumn == Int64(6))
                && (bigintColumn == Int64(7))
                && (bigintColumn == Int64(8))
        )
        let overCapSnapshot = try PreparedQuerySnapshot(overCapQuery)
        guard case .complete(let semantics) = overCapSnapshot.preparationTrace,
              case .directSelect(let select) = semantics.statement,
              case .andEqualities(let conjunction) = select.predicate else {
            Issue.record("Expected complete equality semantics for the key-value cap proof.")
            return
        }
        #expect(conjunction.equalities.count == 9)
        #expect(conjunction.equalities.allSatisfy { $0.bindingIndex != nil })
        let overCapCandidate = try await d5Candidate(overCapQuery, on: runtime)
        #expect(overCapCandidate != nil)
        #expect(overCapCandidate?.keyDomains == nil)

        let exactTypeMismatches: [any SQLable] = [
            SQL.select(table.column("bigint_value")).from(table)
                .where(table.column("bigint_value") == Int32(4)),
            SQL.select(table.column("integer_value")).from(table)
                .where(table.column("integer_value") == Int64(3)),
            SQL.select(table.column("ubigint_value")).from(table)
                .where(table.column("ubigint_value") == Int64(8)),
            SQL.select(table.column("integer_value")).from(table)
                .where(table.column("integer_value") == UInt32(7))
        ]
        for query in exactTypeMismatches {
            let candidate = try await d5Candidate(
                query,
                on: runtime
            )
            #expect(candidate != nil)
            #expect(candidate?.keyDomains == nil)
        }

        let supportedTraceButUnsupportedValues: [any SQLable] = [
            SQL.select(table.column("varchar_value")).from(table)
                .where(table.column("varchar_value") == "unsupported"),
            SQL.select(table.column("boolean_value")).from(table)
                .where(table.column("boolean_value") == true),
            SQL.select(table.column("float_value")).from(table)
                .where(table.column("float_value") == Float(1.25)),
            SQL.select(table.column("double_value")).from(table)
                .where(table.column("double_value") == Double(2.5)),
            SQL.select(table.column("decimal_value")).from(table)
                .where(table.column("decimal_value") == Decimal(3))
        ]
        for query in supportedTraceButUnsupportedValues {
            let candidate = try await d5Candidate(
                query,
                on: runtime
            )
            #expect(candidate != nil)
            #expect(candidate?.keyDomains == nil)
        }

        let globallyUnsupportedShapes: [any SQLable] = [
            SQL.select(table.column("bigint_value")).from(table)
                .where(table.column("bigint_value") == Fn.cast(SQL.null, .bigint)),
            SQL.select(table.column("huge_value")).from(table)
                .where(table.column("huge_value") == SQL.raw("1::HUGEINT"))
        ]
        for query in globallyUnsupportedShapes {
            let candidate = try await d5Candidate(
                query,
                on: runtime
            )
            #expect(candidate == nil)
        }

        let unsigned128Shape = SQL.select(table.column("uhuge_value")).from(table)
            .where(table.column("uhuge_value") == SQL.raw("1::UHUGEINT"))
        let unsigned128Candidate = try await d5Candidate(
            unsigned128Shape,
            on: runtime
        )
        #expect(unsigned128Candidate?.keyDomains == nil)
        #expect(ObservationKeyScalar(value: .null, dataType: "BIGINT") == nil)
        #expect(ObservationKeyScalar(value: Value(signedUpper: 0, lower: 1), dataType: "HUGEINT") == nil)
        #expect(ObservationKeyScalar(value: Value(unsignedUpper: 0, lower: 1), dataType: "UHUGEINT") == nil)
        #expect(ObservationKeyScalar(value: .decimal(Decimal(3)), dataType: "DECIMAL(10,2)") == nil)
        #expect(ObservationKeyScalar(value: .boolean(true), dataType: "BOOLEAN") == nil)
        #expect(ObservationKeyScalar(value: .float(1.25), dataType: "FLOAT") == nil)
        #expect(ObservationKeyScalar(value: .double(2.5), dataType: "DOUBLE") == nil)
        #expect(ObservationKeyScalar(value: .string("unsupported"), dataType: "VARCHAR") == nil)

        let pool = try await runtime.canonicalPool()
        try await pool.shutdown()
    }

    @Test("INSERT, UPDATE, DELETE, and unrelated-column impacts use only exact old/new domains")
    func ordinaryMutationDomainsRouteAndConverge() async throws {
        let fixture = try await makeD5UUIDFixture("d5_uuid_dml")
        let coordinator = fixture.runtime.observationCoordinator
        let control = ObservationRefreshTestControl()
        await coordinator.installTestControl(control)
        let a = try #require(UUID(uuidString: "123e4567-e89b-12d3-a456-426614174040"))
        let b = try #require(UUID(uuidString: "123e4567-e89b-12d3-a456-426614174041"))
        let c = try #require(UUID(uuidString: "123e4567-e89b-12d3-a456-426614174042"))
        _ = try await fixture.pool.connection { connection in
            try await connection.execute(d5Insert(a, value: 1, into: fixture.table))
        }

        let observationA = try fixture.runtime.observe(d5SelectById(fixture.table, a))
        let observationB = try fixture.runtime.observe(d5SelectById(fixture.table, b))
        var iteratorA = observationA.makeAsyncIterator()
        var iteratorB = observationB.makeAsyncIterator()
        #expect(try #require(try await iteratorA.next()).rows.count == 1)
        #expect(try #require(try await iteratorB.next()).rows.isEmpty)
        let initialCounts = await coordinator.observationExecutionCountsForTesting
        #expect(initialCounts.values.sorted() == [1, 1])

        #expect(await coordinator.armPublicationRouteCaptureForTesting())
        _ = try await fixture.pool.connection { connection in
            try await connection.execute(
                SQL.update(fixture.table)
                    .set[items: fixture.table.column("id") == b]
                    .where(fixture.table.column("id") == a)
            )
        }
        let movePublication = try #require(await coordinator.takePublicationRouteCaptureForTesting())
        #expect(movePublication.kind == .certifiedKeyDomains)
        #expect(movePublication.matchingRouteCount == 2)
        let left = try #require(try await iteratorA.next())
        let entered = try #require(try await iteratorB.next())
        #expect(left.rows.isEmpty)
        #expect(entered.rows.count == 1)
        #expect(entered.rows.first?["id"] == .uuid(b))

        #expect(await coordinator.armPublicationRouteCaptureForTesting())
        _ = try await fixture.pool.connection { connection in
            try await connection.execute(SQL.delete(from: fixture.table).where(fixture.table.column("id") == b))
        }
        let deletePublication = try #require(await coordinator.takePublicationRouteCaptureForTesting())
        #expect(deletePublication.kind == .certifiedKeyDomains)
        #expect(deletePublication.matchingRouteCount == 1)
        #expect(try #require(try await iteratorB.next()).rows.isEmpty)
        let countsAfterDelete = await coordinator.observationExecutionCountsForTesting
        #expect(countsAfterDelete.values.sorted() == [2, 3])

        _ = try await fixture.pool.connection { connection in
            try await connection.execute(d5Insert(c, value: 1, into: fixture.table))
        }
        let tenantQuery = SQL.select(fixture.table.column("id"), fixture.table.column("value"))
            .from(fixture.table)
            .where(fixture.table.column("tenant") == Int32(1))
        let tenantObservation = try fixture.runtime.observe(tenantQuery)
        var tenantIterator = tenantObservation.makeAsyncIterator()
        _ = try #require(try await tenantIterator.next())

        #expect(await coordinator.armPublicationRouteCaptureForTesting())
        _ = try await fixture.pool.connection { connection in
            try await connection.execute(
                SQL.update(fixture.table)
                    .set[items: fixture.table.column("value") == Int32(2)]
                    .where(fixture.table.column("id") == c)
            )
        }
        let unrelatedColumnPublication = try #require(
            await coordinator.takePublicationRouteCaptureForTesting()
        )
        #expect(unrelatedColumnPublication.kind == .certifiedKeyDomains)
        #expect(unrelatedColumnPublication.matchingRouteCount == 1)
        let refreshedTenant = try #require(try await tenantIterator.next())
        #expect(refreshedTenant.rows.first?["value"] == .int32(2))

        try await finishD5Observations(
            [iteratorA, iteratorB, tenantIterator],
            fixture: fixture,
            control: control
        )
    }

    @Test("Case-variant UPDATE assignment broadens instead of preserving a stale old key domain")
    func caseVariantUpdateAssignmentBroadensWholeRelation() async throws {
        let fixture = try await makeD5UUIDFixture("d5_uuid_case_variant_update")
        let coordinator = fixture.runtime.observationCoordinator
        let control = ObservationRefreshTestControl()
        await coordinator.installTestControl(control)
        let a = try #require(UUID(uuidString: "123e4567-e89b-12d3-a456-426614174050"))
        let b = try #require(UUID(uuidString: "123e4567-e89b-12d3-a456-426614174051"))

        _ = try await fixture.pool.connection { connection in
            try await connection.execute(d5Insert(a, value: 1, into: fixture.table))
        }

        let observationB = try fixture.runtime.observe(d5SelectById(fixture.table, b))
        var iteratorB = observationB.makeAsyncIterator()
        #expect(try #require(try await iteratorB.next()).rows.isEmpty)

        let update = SQL.update(fixture.table)
            .set[items: DB.Column("ID") == b]
            .where(fixture.table.column("id") == a)
        let snapshot = try PreparedQuerySnapshot(update)
        guard case .complete(let semantics) = snapshot.preparationTrace,
              case .directUpdate(let tracedUpdate) = semantics.statement else {
            Issue.record("Expected complete direct UPDATE semantics for the case-variant assignment proof.")
            return
        }
        #expect(tracedUpdate.assignments.count == 1)
        #expect(tracedUpdate.assignments.first?.column.column == "ID")

        #expect(await coordinator.armPublicationRouteCaptureForTesting())
        _ = try await fixture.pool.connection { connection in
            try await connection.execute(update)
        }
        let publication = try #require(await coordinator.takePublicationRouteCaptureForTesting())
        #expect(publication.kind == .certifiedRelation)
        #expect(publication.matchingRouteCount == 1)

        let converged = try #require(try await iteratorB.next())
        #expect(converged.rows.count == 1)
        #expect(converged.rows.first?["id"] == .uuid(b))

        try await finishD5Observations(
            [iteratorB],
            fixture: fixture,
            control: control
        )
    }
}
