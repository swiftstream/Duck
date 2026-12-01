import Foundation
import SQL

/// Owns one observed preparation's execution SQL, normalized bindings, and semantic trace.
struct PreparedQuerySnapshot: Sendable {
    /// SQL sent to DuckDB for real execution.
    let sql: String
    /// Values bound to the split execution SQL.
    let bindings: [Value]
    /// Plain SQL retained for isolated legacy analyzer compatibility coverage.
    let analysisSQL: String
    /// SQL-owned preparation semantics from the same render as the execution SQL.
    let preparationTrace: SQLPreparationTrace

    /// Synchronously snapshots one SQLable and its same-render SQL preparation trace.
    init(_ query: any SQLable) throws {
        let observed = query.prepareObserving(.duck)
        let prepared = observed.prepared
        let split = prepared.splitted
        sql = split.query
        bindings = try split.values.map { try normalizeBinding($0) }
        analysisSQL = prepared.plain
        preparationTrace = observed.preparationTrace
    }
}

private struct TransactionLifecycleSnapshots {
    let begin: PreparedQuerySnapshot
    let commit: PreparedQuerySnapshot
    let rollback: PreparedQuerySnapshot

    init() throws {
        begin = try PreparedQuerySnapshot(SQL.begin)
        commit = try PreparedQuerySnapshot(SQL.commit)
        rollback = try PreparedQuerySnapshot(SQL.rollback)
    }
}

private struct ObservationLifecycleSnapshots {
    let begin: PreparedQuerySnapshot
    let commit: PreparedQuerySnapshot
    let rollback: PreparedQuerySnapshot

    init() throws {
        begin = try PreparedQuerySnapshot(SQL.raw("BEGIN TRANSACTION READ ONLY"))
        commit = try PreparedQuerySnapshot(SQL.commit)
        rollback = try PreparedQuerySnapshot(SQL.rollback)
    }
}

private protocol OptionalBindingValue {
    var wrappedBindingValue: Any? { get }
}

extension Optional: OptionalBindingValue {
    var wrappedBindingValue: Any? {
        switch self {
        case .some(let value):
            return value
        case .none:
            return nil
        }
    }
}

private func exactCast<ValueType>(_ value: Any, as type: ValueType.Type) -> ValueType? {
    guard Swift.type(of: value) == type else {
        return nil
    }
    return value as? ValueType
}

func normalizeBinding(_ value: Any) throws -> Value {
    if let value = exactCast(value, as: Value.self) {
        return value
    }

    if let preparedModelValue = exactCast(value, as: PreparedModelValue.self) {
        return preparedModelValue.value
    }

    if let optional = value as? OptionalBindingValue {
        guard let wrapped = optional.wrappedBindingValue else {
            return .null
        }
        return try normalizeBinding(wrapped)
    }

    if let value = exactCast(value, as: Bool.self) {
        return .boolean(value)
    }
    if let value = exactCast(value, as: Int8.self) {
        return .int8(value)
    }
    if let value = exactCast(value, as: Int16.self) {
        return .int16(value)
    }
    if let value = exactCast(value, as: Int32.self) {
        return .int32(value)
    }
    if let value = exactCast(value, as: Int64.self) {
        return .int64(value)
    }
    if let value = exactCast(value, as: Int.self) {
        guard let normalized = Int64(exactly: value) else {
            throw DatabaseError.unsupportedBindingType("Int value does not fit in Int64.")
        }
        return .int64(normalized)
    }
    if let value = exactCast(value, as: UInt8.self) {
        return .uint8(value)
    }
    if let value = exactCast(value, as: UInt16.self) {
        return .uint16(value)
    }
    if let value = exactCast(value, as: UInt32.self) {
        return .uint32(value)
    }
    if let value = exactCast(value, as: UInt64.self) {
        return .uint64(value)
    }
    if let value = exactCast(value, as: UInt.self) {
        guard let normalized = UInt64(exactly: value) else {
            throw DatabaseError.unsupportedBindingType("UInt value does not fit in UInt64.")
        }
        return .uint64(normalized)
    }
    if let value = exactCast(value, as: Float.self) {
        return .float(value)
    }
    if let value = exactCast(value, as: Double.self) {
        return .double(value)
    }
    if let value = exactCast(value, as: Decimal.self) {
        return .decimal(value)
    }
    if let value = exactCast(value, as: String.self) {
        return .string(value)
    }
    if let value = exactCast(value, as: Data.self) {
        return .blob(value)
    }
    if #available(macOS 15.0, iOS 18.0, *) {
        if let value = exactCast(value, as: Int128.self) {
            return .int128(value)
        }
        if let value = exactCast(value, as: UInt128.self) {
            return .uint128(value)
        }
    }
    if let value = exactCast(value, as: UUID.self) {
        return .uuid(value)
    }
    if let value = exactCast(value, as: Date.self) {
        return .timestampTZ(value)
    }
    if let value = exactCast(value, as: PureDate.self) {
        return .date(value)
    }
    if let value = exactCast(value, as: PureTime.self) {
        return .time(value)
    }
    if let value = exactCast(value, as: DateTime.self) {
        return .dateTime(value)
    }
    if let value = exactCast(value, as: Interval.self) {
        return .interval(value)
    }

    throw DatabaseError.unsupportedBindingType(String(reflecting: Swift.type(of: value)))
}

enum TransactionBeginOutcome: Sendable {
    case started
    case cancelledBeforeStart
    case failed(primary: DatabaseError, rollbackFailure: DatabaseError?)
}

enum TransactionCommitOutcome: Sendable {
    case committed
    case cancelledBeforeStart
    case failed(primary: DatabaseError, rollbackFailure: DatabaseError?)
}

private enum ConnectionUsability {
    case usable
    case unusable(String)
}

private enum CatalogProofEligibility: Equatable {
    case pristine
    case tainted
}

private enum NativeStatementPolicy {
    case user
    case lifecycle
    case internalMetadataRead
}

private enum NativeCancellationPolicy: Equatable {
    case cooperative
    case definitive
}

private enum NativeObservationPublicationPolicy: Equatable {
    case none
    case ordinary(ObservationRelationCandidate?)
    case transaction(TransactionReservationId, ObservationRelationCandidate?)
}

private struct ManualFinalizationAdmission {
    let rollbackOnlyReason: TransactionRollbackOnlyReason?
    let retainsTerminalState: Bool
    let failClosedError: DatabaseError?
}

private struct PreparedStatementEntry {
    var statement: NativePreparedStatement?
    let bindingLayout: [StatementBindingSource]
    let dynamicArgumentCount: Int
    let preparationTrace: SQLPreparationTrace
    let authority: ConnectionAuthority
    let poolLeaseToken: ConnectionPoolLeaseToken?
    var unusableMessage: String?
}

/// Exact DuckDB v1.5.5 `BaseAppender::DEFAULT_FLUSH_COUNT` (`STANDARD_VECTOR_SIZE * 100ULL`).
private let ordinaryAppenderAutoFlushRowCount = 204_800

private enum AppenderObservationMode: Equatable, Sendable {
    case ordinary
    case transaction(TransactionReservationId)
}

private struct AppenderEntry {
    var appender: NativeAppender?
    let authority: ConnectionAuthority
    let registeredTransactionOperationToken: TransactionOperationToken?
    let expectedArgumentCount: Int
    var terminalFailure: AppenderStoredFailure?
    let targetInvalidation: ObservationInvalidation
    let mode: AppenderObservationMode
    var ordinaryRowsSinceFlush: Int
}

private struct AppenderDiscardResult {
    let error: DatabaseError?
    let bufferedDataOutcomeAmbiguous: Bool
}

private struct AppenderFinalizationSuccess: Sendable {
    let targetInvalidation: ObservationInvalidation
    let mode: AppenderObservationMode
}

extension Connection {
    /// Reusable actor owner for one Connection core's native and mutable execution state.
    actor Runtime {
        /// Stable identity shared by public handles created for this core.
        nonisolated let id: ConnectionId
        /// Unique transitional authority assigned to this core's standalone handle.
        nonisolated let standaloneAuthority: ConnectionAuthority

        private let database: Database.Runtime
        private let nativeConnection: NativeConnection
        private var usability: ConnectionUsability = .usable
        private var catalogProofEligibility = CatalogProofEligibility.pristine
        private var retainedFailClosedCatalogUncertaintyTokens:
            Set<ObservationCatalogUncertaintyToken> = []
        private var poolLeaseState: ConnectionPoolLeaseStateMachine
        private var poolLeaseOwnership: ConnectionPoolLeaseOwnership = .scoped
        private var forcedPoolLeaseCleanupFailure: DatabaseError?
        private var poolLeaseDrainWaiter: CheckedContinuation<Void, Never>?
        private var poolLeaseClosingWaiters: [CheckedContinuation<Void, Never>] = []
        private var outerAdmissionState = ConnectionAdmissionStateMachine()
        private var outerWaiters: [OuterAdmissionWaiterId: CheckedContinuation<Void, Error>] = [:]
        private var queuedTransactionReservationWaiters:
            [(Int, CheckedContinuation<Void, Never>)] = []
        private var transactionState: TransactionReservationState?
        private var transactionOperationWaiters: [TransactionOperationId: CheckedContinuation<Void, Error>] = [:]
        private var transactionDrainWaiter: CheckedContinuation<Void, Never>?
        private var transactionOperationRegistrationTestHook:
            (@Sendable (TransactionOperationToken) async -> Void)?
        private var transactionBeginTestHook:
            (@Sendable (TransactionReservationId) async -> Void)?
        private var relationMetadataLoadCount = 0
        private var relationFactsBeforeInstallTestHook:
            (@Sendable (ObservationRelationFacts) async -> Void)?
        private var lifecycleStateMachine = TransactionLifecycleStateMachine()
        private var preparedStatements: [StatementId: PreparedStatementEntry] = [:]
        private var appenders: [AppenderId: AppenderEntry] = [:]

        /// Creates a standalone Connection or one idle Connection owned by the supplied Pool identity.
        init(
            database: Database.Runtime,
            nativeDatabase: NativeDatabase,
            poolID: ConnectionPoolID? = nil
        ) throws {
            let id = ConnectionId()
            self.id = id
            self.standaloneAuthority = .standalone(coreId: id)
            self.database = database
            self.nativeConnection = try nativeDatabase.connect()
            self.poolLeaseState = ConnectionPoolLeaseStateMachine(poolID: poolID)
        }

        /// Activates this idle core for one exact token and its checkout ownership.
        func activatePoolLease(
            _ token: ConnectionPoolLeaseToken,
            ownership: ConnectionPoolLeaseOwnership = .scoped
        ) throws {
            try poolLeaseState.activate(token, connectionID: id)
            poolLeaseOwnership = ownership
        }

        /// Returns the current Connection-side Pool ownership state for coordination and tests.
        func poolLeaseStateSnapshot() -> ConnectionPoolLeaseState {
            poolLeaseState.state
        }

        /// Returns whether this native core can still carry clean catalog proof in deterministic tests.
        func isCatalogCoreTaintedForTesting() -> Bool {
            if case .tainted = catalogProofEligibility {
                return true
            }
            return false
        }

        /// Returns the transaction's compact catalog-proof lifetime state for deterministic tests.
        func transactionCatalogProofStateForTesting(
            _ reservationId: TransactionReservationId
        ) -> TransactionCatalogProofStateForTesting? {
            guard let state = transactionState, state.id == reservationId else {
                return nil
            }
            return state.catalogProofStateForTesting
        }

        /// Returns the count of uncertainty tokens retained after fail-closed invariant recovery.
        func retainedFailClosedCatalogUncertaintyTokenCountForTesting() -> Int {
            retainedFailClosedCatalogUncertaintyTokens.count
        }

        /// Returns relation facts from a clean epoch or proves the fully-qualified relation on this core.
        func relationFacts(
            for key: ObservationRelationLookupKey,
            authority: ConnectionAuthority
        ) async -> ObservationRelationFacts? {
            guard transactionState == nil else {
                return nil
            }
            do {
                try await acquireOrdinaryLease(authority: authority)
            } catch {
                return nil
            }
            defer { releaseOrdinaryLease() }

            return await relationFactsUnderOrdinaryAdmission(for: key)
        }

        /// Returns relation facts while the caller already owns ordinary admission.
        private func relationFactsUnderOrdinaryAdmission(
            for key: ObservationRelationLookupKey
        ) async -> ObservationRelationFacts? {
            guard transactionState == nil,
                  catalogProofEligibility == .pristine,
                  let epoch = await database.observationCoordinator.captureCleanCatalogEpoch() else {
                return nil
            }

            if let cached = await database.observationCoordinator.cachedRelationFacts(
                for: key,
                expectedEpoch: epoch
            ) {
                return cached
            }

            guard await database.observationCoordinator.validateCurrent(epoch),
                  transactionState == nil,
                  catalogProofEligibility == .pristine else {
                return nil
            }

            relationMetadataLoadCount += 1
            return await loadRelationFacts(for: key, expectedEpoch: epoch)
        }

        /// Returns the number of metadata snapshot attempts for deterministic tests.
        func relationMetadataLoadCountForTesting() -> Int {
            relationMetadataLoadCount
        }

        /// Installs a one-shot pause after metadata COMMIT and before atomic cache installation.
        func installRelationFactsBeforeInstallTestHookForTesting(
            _ hook: (@Sendable (ObservationRelationFacts) async -> Void)?
        ) {
            relationFactsBeforeInstallTestHook = hook
        }

        private func loadRelationFacts(
            for key: ObservationRelationLookupKey,
            expectedEpoch: ObservationCatalogEpoch
        ) async -> ObservationRelationFacts? {
            let lifecycle: ObservationLifecycleSnapshots
            let databaseSnapshot: PreparedQuerySnapshot
            let tableSnapshot: PreparedQuerySnapshot
            let columnSnapshot: PreparedQuerySnapshot
            let triggerSnapshot: PreparedQuerySnapshot
            do {
                lifecycle = try ObservationLifecycleSnapshots()
                databaseSnapshot = try PreparedQuerySnapshot(Self.relationDatabasesQuery())
                tableSnapshot = try PreparedQuerySnapshot(Self.relationTablesQuery(for: key))
                columnSnapshot = try PreparedQuerySnapshot(Self.relationColumnsQuery(for: key))
                triggerSnapshot = try PreparedQuerySnapshot(Self.relationTriggersQuery(for: key))
            } catch {
                return nil
            }

            do {
                let begin = try prepareNativeStatement(lifecycle.begin, policy: .lifecycle)
                _ = try await executePreparedStatement(
                    begin,
                    materializeRows: false,
                    cancellationPolicy: .definitive
                )
            } catch {
                return nil
            }

            let facts: ObservationRelationFacts?
            do {
                let databases = try await executeMetadataRead(databaseSnapshot)
                let tables = try await executeMetadataRead(tableSnapshot)
                let columns = try await executeMetadataRead(columnSnapshot)
                let triggers = try await executeMetadataRead(triggerSnapshot)
                facts = relationFacts(
                    for: key,
                    epoch: expectedEpoch,
                    databases: databases,
                    tables: tables,
                    columns: columns,
                    triggers: triggers
                )
            } catch {
                do {
                    try await rollbackObservation(lifecycle.rollback, originalError: error)
                } catch {
                    return nil
                }
                return nil
            }

            do {
                let commit = try prepareNativeStatement(lifecycle.commit, policy: .lifecycle)
                _ = try await executePreparedStatement(
                    commit,
                    materializeRows: false,
                    cancellationPolicy: .definitive
                )
            } catch {
                enterFailClosed("Relation metadata READ ONLY COMMIT failed: \(lifecycleFailureMessage(error))")
                return nil
            }

            guard let facts else {
                return nil
            }
            if let hook = relationFactsBeforeInstallTestHook {
                relationFactsBeforeInstallTestHook = nil
                await hook(facts)
            }
            guard await database.observationCoordinator.installRelationFacts(
                facts,
                for: key,
                expectedEpoch: expectedEpoch
            ) else {
                return nil
            }
            return facts
        }

        private func executeMetadataRead(
            _ snapshot: PreparedQuerySnapshot
        ) async throws -> QueryResult {
            let statement = try prepareNativeStatement(snapshot, policy: .internalMetadataRead)
            return try await executePreparedStatement(
                statement,
                materializeRows: true,
                cancellationPolicy: .cooperative,
                requireReadOnlyResult: true,
                failClosedOnReadOnlyResultViolation: true,
                observationPublicationPolicy: .none
            )
        }

        private func relationFacts(
            for key: ObservationRelationLookupKey,
            epoch: ObservationCatalogEpoch,
            databases: QueryResult,
            tables: QueryResult,
            columns: QueryResult,
            triggers: QueryResult
        ) -> ObservationRelationFacts? {
            var nonInternalDatabases: [(name: String, oid: UInt64, type: String)] = []
            for row in databases.rows {
                guard let name = row.value("database_name", as: String.self),
                      let oid = metadataOid(row, column: "database_oid"),
                      let isInternal = row.value("internal", as: Bool.self),
                      let type = row.value("type", as: String.self) else {
                    return nil
                }
                if !isInternal {
                    nonInternalDatabases.append((name: name, oid: oid, type: type))
                }
            }
            guard nonInternalDatabases.count == 1,
                  let database = nonInternalDatabases.first,
                  database.name == key.catalog,
                  database.type == "duckdb" else {
                return nil
            }

            guard tables.rows.count == 1,
                  let table = tables.rows.first,
                  table.value("database_name", as: String.self) == key.catalog,
                  table.value("schema_name", as: String.self) == key.schema,
                  table.value("table_name", as: String.self) == key.table,
                  metadataOid(table, column: "database_oid") == database.oid,
                  let schemaOid = metadataOid(table, column: "schema_oid"),
                  let tableOid = metadataOid(table, column: "table_oid"),
                  table.value("internal", as: Bool.self) == false,
                  table.value("temporary", as: Bool.self) == false,
                  let hasPrimaryKey = table.value("has_primary_key", as: Bool.self),
                  let indexCount = metadataCount(table, column: "index_count"),
                  let columnCount = metadataCount(table, column: "column_count"),
                  columnCount > 0,
                  let checkConstraintCount = metadataCount(table, column: "check_constraint_count") else {
                return nil
            }

            var columnFacts: [String: ObservationRelationColumnFacts] = [:]
            var columnIndexes: Set<UInt64> = []
            var columnFactsAreComplete = true
            for row in columns.rows {
                guard row.value("database_name", as: String.self) == key.catalog,
                      row.value("schema_name", as: String.self) == key.schema,
                      row.value("table_name", as: String.self) == key.table,
                      metadataOid(row, column: "database_oid") == database.oid,
                      metadataOid(row, column: "schema_oid") == schemaOid,
                      metadataOid(row, column: "table_oid") == tableOid,
                      row.value("internal", as: Bool.self) == false else {
                    return nil
                }

                guard let name = row.value("column_name", as: String.self),
                      !name.isEmpty,
                      let type = row.value("data_type", as: String.self),
                      let rawIndex = row.value("column_index", as: Int32.self),
                      rawIndex > 0,
                      let columnIndex = UInt64(exactly: Int64(rawIndex)),
                      let isNullable = row.value("is_nullable", as: Bool.self),
                      let isGenerated = row.value("is_generated", as: Bool.self) else {
                    columnFactsAreComplete = false
                    continue
                }

                guard columnFacts[name] == nil,
                      columnIndexes.insert(columnIndex).inserted else {
                    columnFactsAreComplete = false
                    continue
                }
                columnFacts[name] = ObservationRelationColumnFacts(
                    columnName: name,
                    dataType: type,
                    hasDefault: row.value("column_default", as: String.self) != nil,
                    isGenerated: isGenerated,
                    generationExpression: row.value("generation_expression", as: String.self),
                    isNullable: isNullable,
                    columnIndex: columnIndex
                )
            }
            columnFactsAreComplete = columnFactsAreComplete
                && UInt64(exactly: columnFacts.count) == columnCount
                && UInt64(exactly: columnIndexes.count) == columnCount
                && columnIndexes.allSatisfy { $0 > 0 && $0 <= columnCount }

            var triggerNames: Set<String> = []
            for row in triggers.rows {
                guard row.value("database_name", as: String.self) == key.catalog,
                      row.value("schema_name", as: String.self) == key.schema,
                      row.value("table_name", as: String.self) == key.table,
                      metadataOid(row, column: "database_oid") == database.oid,
                      metadataOid(row, column: "schema_oid") == schemaOid,
                      let triggerName = row.value("trigger_name", as: String.self),
                      !triggerName.isEmpty,
                      triggerNames.insert(triggerName).inserted,
                      metadataOid(row, column: "trigger_oid") != nil,
                      row.value("temporary", as: Bool.self) != nil else {
                    return nil
                }
            }
            guard let triggerCount = UInt64(exactly: triggers.rows.count) else {
                return nil
            }

            return ObservationRelationFacts(
                identity: ObservationCertifiedRelationIdentity(
                    epoch: epoch,
                    databaseName: database.name,
                    schemaName: key.schema,
                    tableName: key.table,
                    databaseOid: database.oid,
                    schemaOid: schemaOid,
                    tableOid: tableOid
                ),
                columnsByName: columnFacts,
                catalogType: database.type,
                isInternal: false,
                isTemporary: false,
                isBaseTable: true,
                columnFactsAreComplete: columnFactsAreComplete,
                triggerCount: triggerCount,
                checkConstraintCount: checkConstraintCount,
                hasPrimaryKey: hasPrimaryKey,
                indexCount: indexCount
            )
        }

        private func metadataOid(_ row: ResultRow, column: String) -> UInt64? {
            guard let value = row.value(column, as: Int64.self), value >= 0 else {
                return nil
            }
            return UInt64(exactly: value)
        }

        private func metadataCount(_ row: ResultRow, column: String) -> UInt64? {
            metadataOid(row, column: column)
        }

        private static func relationDatabasesQuery() -> SQLRaw {
            """
            SELECT database_name, database_oid, internal, type
            FROM duckdb_databases()
            """
        }

        private static func relationTablesQuery(
            for key: ObservationRelationLookupKey
        ) -> SQLRaw {
            """
            SELECT database_name, database_oid, schema_name, schema_oid, table_name, table_oid,
                   internal, temporary, has_primary_key, index_count, column_count, check_constraint_count
            FROM duckdb_tables()
            WHERE database_name = \(bind: key.catalog)
              AND schema_name = \(bind: key.schema)
              AND table_name = \(bind: key.table)
            """
        }

        private static func relationColumnsQuery(
            for key: ObservationRelationLookupKey
        ) -> SQLRaw {
            """
            SELECT database_name, database_oid, schema_name, schema_oid, table_name, table_oid,
                   column_name, column_index, internal, column_default, is_nullable, data_type,
                   is_generated, generation_expression
            FROM duckdb_columns()
            WHERE database_name = \(bind: key.catalog)
              AND schema_name = \(bind: key.schema)
              AND table_name = \(bind: key.table)
            """
        }

        private static func relationTriggersQuery(
            for key: ObservationRelationLookupKey
        ) -> SQLRaw {
            """
            SELECT database_name, database_oid, schema_name, schema_oid, table_name,
                   trigger_name, trigger_oid, temporary
            FROM duckdb_triggers()
            WHERE database_name = \(bind: key.catalog)
              AND schema_name = \(bind: key.schema)
              AND table_name = \(bind: key.table)
            """
        }

        /// Injects one deterministic post-drain cleanup failure for retirement-path tests.
        func forceNextPoolLeaseCleanupFailure(_ error: DatabaseError) {
            forcedPoolLeaseCleanupFailure = error
        }

        /// Waits until this Connection's current Pool lease enters closing state.
        func waitForPoolLeaseClosing() async {
            if case .pooledClosing = poolLeaseState.state {
                return
            }

            await withCheckedContinuation { continuation in
                poolLeaseClosingWaiters.append(continuation)
            }
        }

        /// Permanently retires an idle Connection from its owning Pool.
        func retirePooledConnection(
            poolID: ConnectionPoolID
        ) throws {
            try poolLeaseState.retireIdle(poolID: poolID)

            guard outerAdmissionState.lease == nil,
                  transactionState == nil,
                  appenders.isEmpty,
                  preparedStatements.isEmpty else {
                throw DatabaseError.connectionUnusable(
                    "Pooled Connection still owns child resources at physical retirement."
                )
            }

            nativeConnection.disconnect()
        }

        /// Closes, drains, cleans, and returns one exact Pool lease to reusable or retired state.
        func returnPoolLease(
            _ token: ConnectionPoolLeaseToken
        ) async throws -> ConnectionPoolLeaseReturnOutcome {
            let manualTransactionWasNotFinalized = try beginPoolLeaseReturn(token)
            return try await finishPoolLeaseReturn(
                token,
                manualTransactionWasNotFinalized: manualTransactionWasNotFinalized
            )
        }

        /// Stops new user admission for a returned lease and reports an unfinalized flat transaction.
        func beginPoolLeaseReturn(
            _ token: ConnectionPoolLeaseToken
        ) throws -> Bool {
            try poolLeaseState.beginClosing(token)
            let closingWaiters = poolLeaseClosingWaiters
            poolLeaseClosingWaiters.removeAll()
            for waiter in closingWaiters {
                waiter.resume()
            }
            drainOuterWaitersForPoolClosing()
            return transactionState?.ownership == .manualHandle
                && transactionState?.terminalState == .active
        }

        /// Performs mandatory return cleanup after the lease has entered closing state.
        func finishPoolLeaseReturn(
            _ token: ConnectionPoolLeaseToken,
            manualTransactionWasNotFinalized: Bool
        ) async throws -> ConnectionPoolLeaseReturnOutcome {
            guard case .pooledClosing(let closingToken) = poolLeaseState.state,
                  closingToken == token else {
                throw ConnectionPoolLeaseInternalError.invalidTransition
            }

            var cleanupFailure: DatabaseError?

            if manualTransactionWasNotFinalized {
                cleanupFailure = await rollbackLeakedManualTransactionForPoolReturn()
            }

            await waitForPoolLeaseQuiescence()
            invalidatePreparedStatements(createdBy: token)

            if outerAdmissionState.lease != nil
                || transactionState != nil
                || !appenders.isEmpty {
                let message = "Pooled Connection did not reach a quiescent return state."
                enterFailClosed(message)
                if cleanupFailure == nil {
                    cleanupFailure = .connectionUnusable(message)
                }
            }

            if cleanupFailure == nil,
               let forcedFailure = forcedPoolLeaseCleanupFailure {
                forcedPoolLeaseCleanupFailure = nil
                cleanupFailure = forcedFailure
                enterFailClosed("Pooled Connection cleanup failure test seam was consumed.")
            }

            let reusable: Bool
            if cleanupFailure != nil {
                reusable = false
            } else {
                switch usability {
                case .usable:
                    reusable = catalogProofEligibility == .pristine
                case .unusable:
                    reusable = false
                }
            }

            try poolLeaseState.completeReturn(token, reusable: reusable)

            return ConnectionPoolLeaseReturnOutcome(
                disposition: reusable ? .reusable : .retired,
                manualTransactionWasNotFinalized: manualTransactionWasNotFinalized,
                cleanupFailure: cleanupFailure
            )
        }

        private func ensurePoolLeaseAdmission(
            _ authority: ConnectionAuthority
        ) throws {
            guard isAuthorityAuthorized(authority) else {
                throw DatabaseError.poolLeaseExpired
            }
        }

        private func isPoolLeaseAdmissionAuthorized(
            _ authority: ConnectionAuthority
        ) -> Bool {
            isAuthorityAuthorized(authority)
        }

        private func currentPoolLeaseTokenForResource(
            _ authority: ConnectionAuthority
        ) throws -> ConnectionPoolLeaseToken? {
            try ensurePoolLeaseAdmission(authority)
            return authority.poolLeaseToken
        }

        private func isAuthorityAuthorized(
            _ authority: ConnectionAuthority
        ) -> Bool {
            !poolLeaseState.isClosing
                && ownsLiveAuthority(authority)
                && authority.permitsCurrentScope
        }

        /// Matches an exact standalone or active/closing pooled owner, independently of task scope.
        private func ownsLiveAuthority(
            _ authority: ConnectionAuthority
        ) -> Bool {
            guard authority.coreId == id else {
                return false
            }

            switch (poolLeaseState.state, authority.generation) {
            case (.standalone, .standalone):
                return authority == standaloneAuthority
            case (.pooledActive(let activeToken), .pooled(let handleToken, let ownership)),
                 (.pooledClosing(let activeToken), .pooled(let handleToken, let ownership)):
                return activeToken == handleToken
                    && handleToken.connectionID == id
                    && ownership == poolLeaseOwnership
            case (.pooledIdle, _), (.pooledActive, _), (.pooledClosing, _), (.pooledRetired, _),
                 (.standalone, .pooled):
                return false
            }
        }

        nonisolated(nonsending) func query(
            _ query: any SQLable,
            authority: ConnectionAuthority
        ) async throws -> QueryResult {
            try await rejectLiveTransactionBodyMisuse(
                authority: authority,
                asTransaction: false
            )
            try await rejectLiveAppenderBodyMisuse(authority: authority)
            let snapshot = try PreparedQuerySnapshot(query)
            return try await executeOrdinaryQuery(snapshot, authority: authority)
        }

        @discardableResult
        nonisolated(nonsending) func execute(
            _ query: any SQLable,
            authority: ConnectionAuthority
        ) async throws -> UInt64 {
            try await rejectLiveTransactionBodyMisuse(
                authority: authority,
                asTransaction: false
            )
            try await rejectLiveAppenderBodyMisuse(authority: authority)
            let snapshot = try PreparedQuerySnapshot(query)
            return try await executeOrdinaryStatement(snapshot, authority: authority)
        }

        nonisolated(nonsending) func prepare(
            _ query: any SQLable,
            authority: ConnectionAuthority,
            connection: Connection
        ) async throws -> Statement {
            try await rejectLiveTransactionBodyMisuse(
                authority: authority,
                asTransaction: false
            )
            try await rejectLiveAppenderBodyMisuse(authority: authority)
            let snapshot = try StatementTemplateSnapshot(query)
            return try await installPreparedStatement(
                snapshot,
                authority: authority,
                connection: connection
            )
        }

        nonisolated(nonsending) func prepare(
            _ build: (Statement.Parameters) throws -> any SQLable,
            authority: ConnectionAuthority,
            connection: Connection
        ) async throws -> Statement {
            try await rejectLiveTransactionBodyMisuse(
                authority: authority,
                asTransaction: false
            )
            try await rejectLiveAppenderBodyMisuse(authority: authority)
            let parameters = Statement.Parameters()
            let query = try build(parameters)
            let snapshot = try StatementTemplateSnapshot(query, parameters: parameters)
            return try await installPreparedStatement(
                snapshot,
                authority: authority,
                connection: connection
            )
        }

        /// Builds and installs a reusable parameterized statement with shared marker accounting.
        nonisolated(nonsending) func prepare(
            authority: ConnectionAuthority,
            connection: Connection,
            @SQLBuilder _ build: (Statement.Parameters) throws -> SQLBuilder.Root
        ) async throws -> Statement {
            try await rejectLiveTransactionBodyMisuse(
                authority: authority,
                asTransaction: false
            )
            try await rejectLiveAppenderBodyMisuse(authority: authority)
            let parameters = Statement.Parameters()
            let query = try build(parameters)
            let snapshot = try StatementTemplateSnapshot(query, parameters: parameters)
            return try await installPreparedStatement(
                snapshot,
                authority: authority,
                connection: connection
            )
        }

        /// Executes `body` in a managed transaction with automatic terminal finalization.
        ///
        /// A normal body return commits; an error or cancellation rolls back. If an
        /// operation made the transaction rollback-only, finalization rolls it back and
        /// surfaces the stored reason. The supplied `DuckTransaction` is valid only for this
        /// managed lifecycle.
        nonisolated(nonsending) func transaction<Result>(
            authority: ConnectionAuthority,
            connection: Connection,
            _ body: (DuckTransaction) async throws -> Result
        ) async throws -> Result {
            try Task.checkCancellation()
            try await rejectLiveTransactionBodyMisuse(
                authority: authority,
                asTransaction: true
            )
            try await rejectLiveAppenderBodyMisuse(authority: authority)

            let lifecycle = try TransactionLifecycleSnapshots()
            let reservationId = try await acquireTransactionReservation(
                authority: authority,
                ownership: .managedClosure
            )

            switch await beginTransaction(
                reservationId,
                begin: lifecycle.begin,
                rollback: lifecycle.rollback
            ) {
            case .started:
                break
            case .cancelledBeforeStart:
                throw CancellationError()
            case .failed(let primary, let rollbackFailure):
                if let rollbackFailure {
                    throw TransactionRollbackError(
                        originalError: primary,
                        rollbackError: rollbackFailure
                    )
                }
                throw primary
            }

            let transaction = DuckTransaction(
                connection: connection,
                connectionAuthority: authority,
                reservationId: reservationId
            )
            let scopes = TransactionBodyContext.scopes + [
                TransactionBodyScope(
                    connectionAuthority: authority,
                    reservationId: reservationId
                )
            ]

            let result: Result
            do {
                result = try await TransactionBodyContext.$scopes.withValue(scopes) {
                    try Task.checkCancellation()
                    return try await body(transaction)
                }
            } catch {
                let originalError = error

                if let terminal = await transactionTerminalSnapshot(reservationId),
                   terminal.state != .active,
                   terminal.state != .finalizationStarted {
                    await endTransactionReservation(reservationId)
                    if let failure = terminal.failure {
                        try failure.throwStored()
                    }
                    throw originalError
                }

                _ = try? await beginTransactionFinalization(reservationId)
                if let rollbackFailure = await rollbackTransaction(
                    reservationId,
                    rollback: lifecycle.rollback
                ) {
                    throw TransactionRollbackError(
                        originalError: originalError,
                        rollbackError: rollbackFailure
                    )
                }
                throw originalError
            }

            if let terminal = await transactionTerminalSnapshot(reservationId),
               terminal.state != .active,
               terminal.state != .finalizationStarted {
                await endTransactionReservation(reservationId)
                if let failure = terminal.failure {
                    try failure.throwStored()
                }
                return result
            }

            let rollbackOnlyReason: TransactionRollbackOnlyReason?
            do {
                rollbackOnlyReason = try await beginTransactionFinalization(reservationId)
            } catch let finalizationFailure as DatabaseError {
                guard case .connectionUnusable = finalizationFailure,
                      await isTransactionReservationLive(reservationId) else {
                    throw finalizationFailure
                }

                let storedRollbackOnlyReason: TransactionRollbackOnlyReason?
                do {
                    storedRollbackOnlyReason = try await beginFailClosedTransactionTeardown(
                        reservationId
                    )
                } catch let teardownError as DatabaseError {
                    throw TransactionRollbackError(
                        originalError: finalizationFailure,
                        rollbackError: teardownError
                    )
                }

                let authoritativeError = storedRollbackOnlyReason?.errorValue ?? finalizationFailure
                if let rollbackFailure = await rollbackTransaction(
                    reservationId,
                    rollback: lifecycle.rollback
                ) {
                    throw TransactionRollbackError(
                        originalError: authoritativeError,
                        rollbackError: rollbackFailure
                    )
                }

                if let storedRollbackOnlyReason {
                    try storedRollbackOnlyReason.throwStoredReason()
                }
                throw finalizationFailure
            }

            if let rollbackOnlyReason {
                if let rollbackFailure = await rollbackTransaction(
                    reservationId,
                    rollback: lifecycle.rollback
                ) {
                    throw TransactionRollbackError(
                        originalError: rollbackOnlyReason.errorValue,
                        rollbackError: rollbackFailure
                    )
                }
                try rollbackOnlyReason.throwStoredReason()
            }

            switch await commitTransaction(
                reservationId,
                commit: lifecycle.commit,
                rollback: lifecycle.rollback
            ) {
            case .committed:
                return result
            case .cancelledBeforeStart:
                if let rollbackFailure = await rollbackTransaction(
                    reservationId,
                    rollback: lifecycle.rollback
                ) {
                    throw TransactionRollbackError(
                        originalError: CancellationError(),
                        rollbackError: rollbackFailure
                    )
                }
                throw CancellationError()
            case .failed(let primary, let rollbackFailure):
                if let rollbackFailure {
                    throw TransactionRollbackError(
                        originalError: primary,
                        rollbackError: rollbackFailure
                    )
                }
                throw primary
            }
        }

        /// Begins a one-shot flat transaction and reserves this `Connection` until
        /// terminal finalization.
        ///
        /// The caller owns the transaction lifetime and must finish it with `commit()`
        /// or `rollback()`; on compiler >= 6.4, `rollbackIfNeeded()` is available for
        /// best-effort asynchronous cleanup. While the reservation is active, ordinary
        /// direct operations on this `Connection` are rejected.
        nonisolated(nonsending) func transaction(
            authority: ConnectionAuthority,
            connection: Connection
        ) async throws -> DuckTransaction {
            try Task.checkCancellation()
            try await rejectLiveTransactionBodyMisuse(
                authority: authority,
                asTransaction: true
            )
            try await rejectLiveAppenderBodyMisuse(authority: authority)

            let lifecycle = try TransactionLifecycleSnapshots()
            let reservationId = try await acquireTransactionReservation(
                authority: authority,
                ownership: .manualHandle
            )

            switch await beginTransaction(
                reservationId,
                begin: lifecycle.begin,
                rollback: lifecycle.rollback
            ) {
            case .started:
                return DuckTransaction(
                    connection: connection,
                    connectionAuthority: authority,
                    reservationId: reservationId
                )
            case .cancelledBeforeStart:
                throw CancellationError()
            case .failed(let primary, let rollbackFailure):
                if let rollbackFailure {
                    throw TransactionRollbackError(
                        originalError: primary,
                        rollbackError: rollbackFailure
                    )
                }
                throw primary
            }
        }

        /// Rejects ordinary or nested transaction admission while this Connection has a live transaction.
        nonisolated func rejectLiveTransactionBodyMisuse(
            authority: ConnectionAuthority,
            asTransaction: Bool
        ) async throws {
            if let scope = TransactionBodyContext.scopes.reversed().first(where: {
                $0.connectionAuthority == authority
            }),
               await isTransactionReservationLive(scope.reservationId) {
                if asTransaction {
                    throw DatabaseError.transactionAlreadyActive
                }
                throw DatabaseError.transactionScopeViolation
            }

            if await isManualTransactionLive(authority: authority) {
                if asTransaction {
                    throw DatabaseError.transactionAlreadyActive
                }
                throw DatabaseError.transactionScopeViolation
            }
        }

        func isTransactionReservationLive(_ reservationId: TransactionReservationId) -> Bool {
            outerAdmissionState.isTransactionLive(reservationId)
        }

        /// Returns whether a flat transaction currently owns this Connection reservation.
        func isManualTransactionLive(
            authority: ConnectionAuthority
        ) -> Bool {
            guard transactionState?.connectionAuthority == authority else {
                return false
            }
            guard transactionState != nil else {
                return false
            }
            return transactionState?.ownership == .manualHandle
        }

        nonisolated func rejectLiveAppenderBodyMisuse(
            authority: ConnectionAuthority
        ) async throws {
            guard let scope = AppenderBodyContext.scopes.reversed().first(where: {
                $0.connectionAuthority == authority
            }) else {
                return
            }
            guard await isAppenderScopeLive(scope.appenderId) else {
                return
            }
            throw DatabaseError.appenderScopeViolation
        }

        func isAppenderScopeLive(_ id: AppenderId) -> Bool {
            appenders[id] != nil
        }

        private func observationRelationCandidate(
            for snapshot: PreparedQuerySnapshot
        ) async -> ObservationRelationCandidate? {
            guard case .complete(let semantics) = snapshot.preparationTrace,
                  semantics.preparedBindingCount == snapshot.bindings.count,
                  semantics.connectionContext == .preserving,
                  case .directSelect(let select) = semantics.statement else {
                return nil
            }

            switch select.projection {
            case .allColumns, .columns(_):
                break
            case .unavailable:
                return nil
            }
            let equalities: [SQLPreparationEquality]?
            switch select.predicate {
            case .none:
                equalities = nil
            case .andEqualities(let conjunction) where !conjunction.hasUnrepresentedEqualities:
                equalities = conjunction.equalities
            case .andEqualities(_), .unavailable:
                return nil
            }
            guard let key = ObservationRelationLookupKey(relationReference: select.relation),
                  let facts = await relationFactsUnderOrdinaryAdmission(for: key),
                  facts.readEligibility else {
                return nil
            }
            guard let equalities else {
                return ObservationRelationCandidate(identity: facts.identity)
            }
            let extraction = exactKeyDomains(
                for: equalities,
                relation: select.relation,
                bindings: snapshot.bindings,
                facts: facts
            )
            return relationCandidate(
                identity: facts.identity,
                valuesByColumn: extraction.valuesByColumn,
                exceededCap: extraction.exceededCap
            )
        }

        private func directMutationProof(
            preparationTrace: SQLPreparationTrace,
            bindingCount: Int
        ) -> (
            semantics: SQLPreparationSemantics,
            relation: SQLPreparationRelationReference,
            key: ObservationRelationLookupKey
        )? {
            guard case .complete(let semantics) = preparationTrace,
                  semantics.preparedBindingCount == bindingCount,
                  semantics.connectionContext == .preserving else {
                return nil
            }

            let relation: SQLPreparationRelationReference
            switch semantics.statement {
            case .directInsert(let insert):
                relation = insert.relation
            case .directUpdate(let update):
                relation = update.relation
            case .directDelete(let delete):
                relation = delete.relation
            case .directSelect(_), .unavailable:
                return nil
            }
            guard let key = ObservationRelationLookupKey(relationReference: relation) else {
                return nil
            }
            return (semantics, relation, key)
        }

        private func ordinaryMutationRelationCandidate(
            for snapshot: PreparedQuerySnapshot
        ) async -> ObservationRelationCandidate? {
            guard let proof = directMutationProof(
                preparationTrace: snapshot.preparationTrace,
                bindingCount: snapshot.bindings.count
            ),
                  let facts = await relationFactsUnderOrdinaryAdmission(for: proof.key) else {
                return nil
            }
            return mutationRelationCandidate(
                bindings: snapshot.bindings,
                proof: proof,
                facts: facts
            )
        }

        private func ordinaryStatementMutationRelationCandidate(
            preparationTrace: SQLPreparationTrace,
            bindingLayout: [StatementBindingSource],
            bindings: [Value]
        ) async -> ObservationRelationCandidate? {
            guard bindingLayout.count == bindings.count,
                  let proof = directMutationProof(
                    preparationTrace: preparationTrace,
                    bindingCount: bindings.count
                  ),
                  let facts = await relationFactsUnderOrdinaryAdmission(for: proof.key),
                  facts.mutationEffectEligibility,
                  dynamicStatementSlotsHaveExactTypes(
                    semantics: proof.semantics,
                    relation: proof.relation,
                    bindingLayout: bindingLayout,
                    bindings: bindings,
                    facts: facts
                  ) else {
                return nil
            }

            return mutationRelationCandidate(
                bindings: bindings,
                proof: proof,
                facts: facts
            )
        }

        private func dynamicStatementSlotsHaveExactTypes(
            semantics: SQLPreparationSemantics,
            relation: SQLPreparationRelationReference,
            bindingLayout: [StatementBindingSource],
            bindings: [Value],
            facts: ObservationRelationFacts
        ) -> Bool {
            var columnsByBindingIndex: [Int: [SQLPreparationColumnReference]] = [:]

            func record(_ bindingIndex: Int?, column: SQLPreparationColumnReference) {
                guard let bindingIndex else {
                    return
                }
                columnsByBindingIndex[bindingIndex, default: []].append(column)
            }

            switch semantics.statement {
            case .directInsert(let insert):
                for value in insert.values {
                    record(value.bindingIndex, column: value.column)
                }
            case .directUpdate(let update):
                for assignment in update.assignments {
                    record(assignment.bindingIndex, column: assignment.column)
                }
                if case .andEqualities(let conjunction) = update.predicate {
                    for equality in conjunction.equalities {
                        record(equality.bindingIndex, column: equality.column)
                    }
                }
            case .directDelete(let delete):
                if case .andEqualities(let conjunction) = delete.predicate {
                    for equality in conjunction.equalities {
                        record(equality.bindingIndex, column: equality.column)
                    }
                }
            case .directSelect(_), .unavailable:
                return false
            }

            for (slot, source) in bindingLayout.enumerated() {
                guard case .dynamic(_) = source else {
                    continue
                }
                guard bindings.indices.contains(slot),
                      let columns = columnsByBindingIndex[slot],
                      columns.count == 1,
                      let column = certifiedKeyColumn(
                        columns[0],
                        relation: relation,
                        facts: facts
                      ),
                      ObservationKeyScalar(
                        value: bindings[slot],
                        dataType: column.dataType
                      ) != nil else {
                    return false
                }
            }
            return true
        }

        private func transactionMutationRelationCandidate(
            for snapshot: PreparedQuerySnapshot,
            operationToken: TransactionOperationToken
        ) async -> ObservationRelationCandidate? {
            guard let state = activeTransactionState(for: operationToken),
                  !state.precisionIsGlobal,
                  let expectedEpoch = state.precisionCatalogEpochAtBegin else {
                return nil
            }
            guard catalogProofEligibility == .pristine else {
                markTransactionPrecisionGlobal(for: operationToken)
                return nil
            }
            guard let proof = directMutationProof(
                preparationTrace: snapshot.preparationTrace,
                bindingCount: snapshot.bindings.count
            ) else {
                return nil
            }

            guard await database.observationCoordinator.validateCurrent(expectedEpoch) else {
                markTransactionPrecisionGlobal(for: operationToken)
                return nil
            }
            guard transactionMutationProofRemainsCurrent(
                operationToken,
                expectedEpoch: expectedEpoch
            ) else {
                return nil
            }

            let facts = await database.observationCoordinator.cachedRelationFacts(
                for: proof.key,
                expectedEpoch: expectedEpoch
            )
            guard transactionMutationProofRemainsCurrent(
                operationToken,
                expectedEpoch: expectedEpoch
            ),
                  let facts,
                  facts.identity.epoch == expectedEpoch else {
                return nil
            }

            return mutationRelationCandidate(
                bindings: snapshot.bindings,
                proof: proof,
                facts: facts
            )
        }

        private func transactionStatementMutationRelationCandidate(
            preparationTrace: SQLPreparationTrace,
            bindingLayout: [StatementBindingSource],
            bindings: [Value],
            operationToken: TransactionOperationToken
        ) async -> ObservationRelationCandidate? {
            guard bindingLayout.count == bindings.count,
                  let state = activeTransactionState(for: operationToken),
                  !state.precisionIsGlobal,
                  let expectedEpoch = state.precisionCatalogEpochAtBegin else {
                return nil
            }
            guard catalogProofEligibility == .pristine else {
                markTransactionPrecisionGlobal(for: operationToken)
                return nil
            }
            guard let proof = directMutationProof(
                preparationTrace: preparationTrace,
                bindingCount: bindings.count
            ) else {
                return nil
            }

            guard await database.observationCoordinator.validateCurrent(expectedEpoch) else {
                markTransactionPrecisionGlobal(for: operationToken)
                return nil
            }
            guard transactionMutationProofRemainsCurrent(
                operationToken,
                expectedEpoch: expectedEpoch
            ) else {
                return nil
            }

            let facts = await database.observationCoordinator.cachedRelationFacts(
                for: proof.key,
                expectedEpoch: expectedEpoch
            )
            guard transactionMutationProofRemainsCurrent(
                operationToken,
                expectedEpoch: expectedEpoch
            ),
                  let facts,
                  facts.identity.epoch == expectedEpoch,
                  facts.mutationEffectEligibility,
                  dynamicStatementSlotsHaveExactTypes(
                    semantics: proof.semantics,
                    relation: proof.relation,
                    bindingLayout: bindingLayout,
                    bindings: bindings,
                    facts: facts
                  ) else {
                return nil
            }

            return mutationRelationCandidate(
                bindings: bindings,
                proof: proof,
                facts: facts
            )
        }

        private func mutationRelationCandidate(
            bindings: [Value],
            proof: (
                semantics: SQLPreparationSemantics,
                relation: SQLPreparationRelationReference,
                key: ObservationRelationLookupKey
            ),
            facts: ObservationRelationFacts
        ) -> ObservationRelationCandidate? {
            guard facts.mutationEffectEligibility else {
                return nil
            }

            switch proof.semantics.statement {
            case .directInsert(let insert):
                var valuesByColumn: [ObservationCertifiedKeyColumn: Set<ObservationKeyScalar>] = [:]
                var seenTargetColumnNames: Set<String> = []
                var seenCertifiedColumns: Set<ObservationCertifiedKeyColumn> = []
                for value in insert.values {
                    guard seenTargetColumnNames.insert(value.column.column).inserted else {
                        return ObservationRelationCandidate(identity: facts.identity)
                    }
                    guard let column = certifiedKeyColumn(
                        value.column,
                        relation: insert.relation,
                        facts: facts
                    ) else {
                        continue
                    }
                    guard seenCertifiedColumns.insert(column).inserted else {
                        return ObservationRelationCandidate(identity: facts.identity)
                    }
                    guard let bindingIndex = value.bindingIndex,
                          bindings.indices.contains(bindingIndex),
                          let exactValue = ObservationKeyScalar(
                            value: bindings[bindingIndex],
                            dataType: column.dataType
                          ) else {
                        continue
                    }
                    guard addKeyValue(exactValue, for: column, to: &valuesByColumn) else {
                        return ObservationRelationCandidate(identity: facts.identity)
                    }
                }
                return relationCandidate(
                    identity: facts.identity,
                    valuesByColumn: valuesByColumn,
                    exceededCap: false
                )

            case .directUpdate(let update):
                guard case .andEqualities(let conjunction) = update.predicate,
                      !conjunction.hasUnrepresentedEqualities else {
                    return ObservationRelationCandidate(identity: facts.identity)
                }
                let oldDomains = exactKeyDomains(
                    for: conjunction.equalities,
                    relation: update.relation,
                    bindings: bindings,
                    facts: facts
                )
                guard !oldDomains.exceededCap else {
                    return ObservationRelationCandidate(identity: facts.identity)
                }
                for assignment in update.assignments {
                    guard certifiedKeyColumn(
                        assignment.column,
                        relation: update.relation,
                        facts: facts
                    ) != nil else {
                        return ObservationRelationCandidate(identity: facts.identity)
                    }
                }
                var impactDomains = oldDomains.valuesByColumn
                for (column, oldValues) in oldDomains.valuesByColumn {
                    let assignments = update.assignments.filter {
                        $0.column.column == column.columnName
                    }
                    guard !assignments.isEmpty else {
                        continue
                    }
                    guard assignments.count == 1 else {
                        return ObservationRelationCandidate(identity: facts.identity)
                    }
                    guard let assignment = assignments.first,
                          certifiedKeyColumn(
                            assignment.column,
                            relation: update.relation,
                            facts: facts
                          ) == column,
                          let bindingIndex = assignment.bindingIndex,
                          bindings.indices.contains(bindingIndex),
                          let newValue = ObservationKeyScalar(
                            value: bindings[bindingIndex],
                            dataType: column.dataType
                          ) else {
                        impactDomains.removeValue(forKey: column)
                        continue
                    }
                    var values = oldValues
                    values.insert(newValue)
                    impactDomains[column] = values
                    guard ObservationKeyDomains(valuesByColumn: impactDomains) != nil else {
                        return ObservationRelationCandidate(identity: facts.identity)
                    }
                }
                return relationCandidate(
                    identity: facts.identity,
                    valuesByColumn: impactDomains,
                    exceededCap: false
                )

            case .directDelete(let delete):
                guard case .andEqualities(let conjunction) = delete.predicate,
                      !conjunction.hasUnrepresentedEqualities else {
                    return ObservationRelationCandidate(identity: facts.identity)
                }
                let extraction = exactKeyDomains(
                    for: conjunction.equalities,
                    relation: delete.relation,
                    bindings: bindings,
                    facts: facts
                )
                return relationCandidate(
                    identity: facts.identity,
                    valuesByColumn: extraction.valuesByColumn,
                    exceededCap: extraction.exceededCap
                )

            case .directSelect(_), .unavailable:
                return nil
            }
        }

        private func activeTransactionState(
            for operationToken: TransactionOperationToken
        ) -> TransactionReservationState? {
            guard let state = transactionState,
                  state.id == operationToken.reservationId,
                  state.operations[operationToken.operationId] == .nativeActive,
                  state.nativeActiveOperation == operationToken.operationId,
                  outerAdmissionState.lease == .transaction(operationToken.reservationId) else {
                return nil
            }
            return state
        }

        private func transactionMutationProofRemainsCurrent(
            _ operationToken: TransactionOperationToken,
            expectedEpoch: ObservationCatalogEpoch
        ) -> Bool {
            guard var state = activeTransactionState(for: operationToken) else {
                return false
            }
            guard state.precisionCatalogEpochAtBegin == expectedEpoch else {
                state.markPrecisionGlobal()
                transactionState = state
                return false
            }
            guard !state.precisionIsGlobal else {
                return false
            }
            guard catalogProofEligibility == .pristine else {
                state.markPrecisionGlobal()
                transactionState = state
                return false
            }
            return true
        }

        private func markTransactionPrecisionGlobal(
            for operationToken: TransactionOperationToken
        ) {
            guard var state = activeTransactionState(for: operationToken) else {
                return
            }
            state.markPrecisionGlobal()
            transactionState = state
        }

        /// Certifies one exact SQL column reference against its direct relation and D3 metadata.
        private func certifiedKeyColumn(
            _ reference: SQLPreparationColumnReference,
            relation: SQLPreparationRelationReference,
            facts: ObservationRelationFacts
        ) -> ObservationCertifiedKeyColumn? {
            guard facts.columnFactsAreComplete,
                  !reference.column.isEmpty,
                  reference.catalog.map({ $0 == relation.catalog }) ?? true,
                  reference.schema.map({ $0 == relation.schema }) ?? true,
                  reference.table.map({ $0 == relation.table }) ?? true,
                  let column = facts.columnsByName[reference.column],
                  column.columnName == reference.column else {
                return nil
            }
            return ObservationCertifiedKeyColumn(
                columnName: column.columnName,
                columnIndex: column.columnIndex,
                dataType: column.dataType
            )
        }

        /// Adds one exact value while preserving every frozen cap without truncation.
        private func addKeyValue(
            _ value: ObservationKeyScalar,
            for column: ObservationCertifiedKeyColumn,
            to valuesByColumn: inout [ObservationCertifiedKeyColumn: Set<ObservationKeyScalar>]
        ) -> Bool {
            if valuesByColumn[column] == nil,
               valuesByColumn.count >= ObservationKeyDomains.maximumRestrictedColumns {
                return false
            }
            var values = valuesByColumn[column] ?? []
            values.insert(value)
            guard values.count <= ObservationKeyDomains.maximumValuesPerColumn else {
                return false
            }
            valuesByColumn[column] = values
            let totalValues = valuesByColumn.values.reduce(into: 0) { total, domain in
                total += domain.count
            }
            return totalValues <= ObservationKeyDomains.maximumTotalValues
        }

        /// Extracts only exact supported values from the same-render equality bindings.
        private func exactKeyDomains(
            for equalities: [SQLPreparationEquality],
            relation: SQLPreparationRelationReference,
            bindings: [Value],
            facts: ObservationRelationFacts
        ) -> (
            valuesByColumn: [ObservationCertifiedKeyColumn: Set<ObservationKeyScalar>],
            exceededCap: Bool
        ) {
            var valuesByColumn: [ObservationCertifiedKeyColumn: Set<ObservationKeyScalar>] = [:]
            for equality in equalities {
                guard let column = certifiedKeyColumn(
                    equality.column,
                    relation: relation,
                    facts: facts
                ),
                      let bindingIndex = equality.bindingIndex,
                      bindings.indices.contains(bindingIndex),
                      let exactValue = ObservationKeyScalar(
                        value: bindings[bindingIndex],
                        dataType: column.dataType
                      ) else {
                    continue
                }
                guard addKeyValue(exactValue, for: column, to: &valuesByColumn) else {
                    return (valuesByColumn: [:], exceededCap: true)
                }
            }
            return (valuesByColumn: valuesByColumn, exceededCap: false)
        }

        /// Falls back to the D4 relation-whole form when no complete bounded domain survives.
        private func relationCandidate(
            identity: ObservationCertifiedRelationIdentity,
            valuesByColumn: [ObservationCertifiedKeyColumn: Set<ObservationKeyScalar>],
            exceededCap: Bool
        ) -> ObservationRelationCandidate {
            guard !exceededCap,
                  let keyDomains = ObservationKeyDomains(valuesByColumn: valuesByColumn) else {
                return ObservationRelationCandidate(identity: identity)
            }
            return ObservationRelationCandidate(identity: identity, keyDomains: keyDomains)
        }

        private func executeOrdinaryQuery(
            _ snapshot: PreparedQuerySnapshot,
            authority: ConnectionAuthority
        ) async throws -> QueryResult {
            try await acquireOrdinaryLease(authority: authority)
            defer { releaseOrdinaryLease() }
            return try await executeUserSnapshotWithCatalogUncertainty(
                snapshot,
                materializeRows: true,
                observationPublicationPolicy: .ordinary(nil)
            )
        }

        private func executeOrdinaryStatement(
            _ snapshot: PreparedQuerySnapshot,
            authority: ConnectionAuthority
        ) async throws -> UInt64 {
            try await acquireOrdinaryLease(authority: authority)
            defer { releaseOrdinaryLease() }
            return try await executeUserSnapshotWithCatalogUncertainty(
                snapshot,
                materializeRows: false,
                observationPublicationPolicy: .ordinary(nil)
            ).rowsChanged
        }

        private func installPreparedStatement(
            _ snapshot: StatementTemplateSnapshot,
            authority: ConnectionAuthority,
            connection: Connection
        ) async throws -> Statement {
            try await acquireOrdinaryLease(authority: authority)
            defer { releaseOrdinaryLease() }

            let uncertaintyToken = await beginCatalogUncertaintyIfNeeded(
                snapshot.preparationTrace
            )

            do {
                try Task.checkCancellation()
                try ensureUsable()
                let nativeStatement = try prepareNativeStatement(
                    sql: snapshot.sql,
                    policy: .user
                )

                guard nativeStatement.parameterCount == snapshot.bindingLayout.count else {
                    throw DatabaseError.invalidResult(
                        "Reusable statement binding layout count does not match DuckDB parameter count."
                    )
                }

                let id = StatementId()
                preparedStatements[id] = PreparedStatementEntry(
                    statement: nativeStatement,
                    bindingLayout: snapshot.bindingLayout,
                    dynamicArgumentCount: snapshot.dynamicArgumentCount,
                    preparationTrace: snapshot.preparationTrace,
                    authority: authority,
                    poolLeaseToken: try currentPoolLeaseTokenForResource(authority),
                    unusableMessage: nil
                )
                let installedStatement = Statement(
                    connection: connection,
                    connectionAuthority: authority,
                    id: id,
                    dynamicArgumentCount: snapshot.dynamicArgumentCount
                )
                await finishCatalogUncertainty(uncertaintyToken)
                return installedStatement
            } catch is CancellationError {
                await finishCatalogUncertainty(uncertaintyToken)
                throw CancellationError()
            } catch let error as NativeDuckDBError {
                await finishCatalogUncertainty(uncertaintyToken)
                throw mapNativeError(error)
            } catch {
                await finishCatalogUncertainty(uncertaintyToken)
                throw error
            }
        }

        func removePreparedStatement(
            _ id: StatementId,
            authority: ConnectionAuthority
        ) {
            guard preparedStatements[id]?.authority == authority else {
                return
            }
            preparedStatements.removeValue(forKey: id)
        }

        func preparedStatementBindingLayout(
            _ id: StatementId
        ) -> [StatementBindingSource]? {
            preparedStatements[id]?.bindingLayout
        }

        func preparedStatementDynamicArgumentCount(_ id: StatementId) -> Int? {
            preparedStatements[id]?.dynamicArgumentCount
        }

        /// Acquires ordinary admission and installs a fully initialized Appender scope.
        func acquireAndInstallAppenderScope(
            authority: ConnectionAuthority,
            _ target: AppenderTarget,
            selectedColumns: [String]? = nil
        ) async throws -> AppenderScopeStart {
            try await acquireOrdinaryLease(authority: authority)
            var transfersLeaseToLiveScope = false
            defer {
                if !transfersLeaseToLiveScope {
                    releaseOrdinaryLease()
                }
            }

            try Task.checkCancellation()
            try ensureUsable()

            let start = try installAppenderScope(
                authority: authority,
                target,
                mode: .ordinary,
                selectedColumns: selectedColumns
            )
            transfersLeaseToLiveScope = true
            return start
        }

        /// Installs a Transaction Appender scope for an already registered operation.
        func acquireAndInstallTransactionAppenderScope(
            authority: ConnectionAuthority,
            _ target: AppenderTarget,
            token: TransactionOperationToken,
            selectedColumns: [String]? = nil
        ) async throws -> AppenderScopeStart {
            try await acquireTransactionNativeAdmission(token)

            do {
                try Task.checkCancellation()
                try ensureUsable()
                try ensureRegisteredTransactionOperationAuthority(
                    authority,
                    token: token
                )
                return try installAppenderScope(
                    authority: authority,
                    target,
                    mode: .transaction(token.reservationId),
                    registeredTransactionOperationToken: token,
                    selectedColumns: selectedColumns
                )
            } catch is CancellationError {
                completeTransactionOperation(token, failure: .cancelled)
                throw CancellationError()
            } catch let error as DatabaseError {
                completeTransactionOperation(token, failure: .database(error))
                throw error
            } catch let error as NativeAppenderError {
                let mapped = mapNativeAppenderError(error)
                completeTransactionOperation(token, failure: .database(mapped))
                throw mapped
            } catch {
                let mapped = DatabaseError.appenderCreation(String(describing: error))
                completeTransactionOperation(token, failure: .database(mapped))
                throw mapped
            }
        }

        private func installAppenderScope(
            authority: ConnectionAuthority,
            _ target: AppenderTarget,
            mode: AppenderObservationMode,
            registeredTransactionOperationToken: TransactionOperationToken? = nil,
            selectedColumns: [String]?
        ) throws -> AppenderScopeStart {

            let nativeAppender: NativeAppender
            do {
                nativeAppender = try NativeAppender(
                    connection: nativeConnection,
                    catalog: target.catalog,
                    schema: target.schema,
                    table: target.table,
                    selectedColumns: selectedColumns
                )
            } catch let error as NativeAppenderError {
                throw mapNativeAppenderError(error)
            } catch {
                throw DatabaseError.appenderCreation(String(describing: error))
            }

            let id = AppenderId()
            appenders[id] = AppenderEntry(
                appender: nativeAppender,
                authority: authority,
                registeredTransactionOperationToken: registeredTransactionOperationToken,
                expectedArgumentCount: nativeAppender.columnCount,
                terminalFailure: nil,
                targetInvalidation: appenderTargetInvalidation(target),
                mode: mode,
                ordinaryRowsSinceFlush: 0
            )
            return AppenderScopeStart(
                id: id,
                expectedArgumentCount: nativeAppender.columnCount
            )
        }

        /// Uses Database-wide invalidation because Appender effects can include trigger writes.
        private func appenderTargetInvalidation(
            _: AppenderTarget
        ) -> ObservationInvalidation {
            .database
        }

        func appendAppenderRow(
            authority: ConnectionAuthority,
            _ id: AppenderId,
            bindings: [Value]
        ) async throws {
            if let token = appenders[id]?.registeredTransactionOperationToken {
                try ensureRegisteredTransactionOperationAuthority(
                    authority,
                    token: token
                )
            } else {
                try ensurePoolLeaseAdmission(authority)
            }
            try ensureUsable()

            guard var entry = appenders[id] else {
                throw DatabaseError.appenderEnded
            }
            guard entry.authority == authority else {
                throw DatabaseError.poolLeaseExpired
            }
            if let terminalFailure = entry.terminalFailure {
                try terminalFailure.throwStored()
            }
            guard bindings.count == entry.expectedArgumentCount else {
                throw DatabaseError.invalidResult(
                    "Appender argument count diverged from its registered table width."
                )
            }
            guard let nativeAppender = entry.appender else {
                throw DatabaseError.appenderEnded
            }

            try Task.checkCancellation()

            do {
                try nativeAppender.appendRow(bindings)
            } catch let error as NativeAppenderError {
                let primary = mapNativeAppenderError(error)
                if error.isPreflight {
                    throw primary
                }
                let discard = discardAppenderForScope(nativeAppender)
                entry.appender = nil

                let terminal: AppenderStoredFailure
                if let cleanup = discard.error {
                    terminal = .cleanup(original: primary, cleanup: cleanup)
                } else {
                    terminal = .database(primary)
                }
                entry.terminalFailure = terminal
                appenders[id] = entry

                if entry.mode == .ordinary {
                    await database.observationCoordinator.invalidate(
                        entry.targetInvalidation
                    )
                }
                try terminal.throwStored()
            } catch {
                let primary = DatabaseError.appenderRowCompletion(String(describing: error))
                let discard = discardAppenderForScope(nativeAppender)
                entry.appender = nil

                let terminal: AppenderStoredFailure
                if let cleanup = discard.error {
                    terminal = .cleanup(original: primary, cleanup: cleanup)
                } else {
                    terminal = .database(primary)
                }
                entry.terminalFailure = terminal
                appenders[id] = entry

                if entry.mode == .ordinary {
                    await database.observationCoordinator.invalidate(
                        entry.targetInvalidation
                    )
                }
                try terminal.throwStored()
            }

            switch entry.mode {
            case .transaction:
                appenders[id] = entry
                return
            case .ordinary:
                entry.ordinaryRowsSinceFlush += 1
                if entry.ordinaryRowsSinceFlush >= ordinaryAppenderAutoFlushRowCount {
                    entry.ordinaryRowsSinceFlush = 0
                    appenders[id] = entry
                    await database.observationCoordinator.invalidate(
                        entry.targetInvalidation
                    )
                } else {
                    appenders[id] = entry
                }
                return
            }
        }

        func abortAppenderScope(
            authority: ConnectionAuthority,
            _ id: AppenderId
        ) async -> AppenderAbortOutcome {
            guard ownsLiveAuthority(authority),
                  appenders[id]?.authority == authority else {
                return .terminal(.database(.poolLeaseExpired))
            }
            defer { releaseOrdinaryLease() }

            return await abortAppenderEntry(id)
        }

        func abortTransactionAppenderScope(
            authority: ConnectionAuthority,
            _ id: AppenderId,
            token: TransactionOperationToken,
            failure: TransactionRollbackOnlyReason
        ) async -> AppenderAbortOutcome {
            guard ownsLiveAuthority(authority),
                  transactionState?.connectionAuthority == authority,
                  transactionState?.id == token.reservationId,
                  appenders[id]?.authority == authority else {
                return .terminal(.database(.poolLeaseExpired))
            }
            let outcome = await abortAppenderEntry(id)
            let effectiveFailure: TransactionRollbackOnlyReason

            switch outcome {
            case .cleaned, .cleanup:
                effectiveFailure = failure
            case .terminal(let terminal):
                switch terminal {
                case .database(let error), .cleanup(let error, _):
                    effectiveFailure = .database(error)
                }
            }

            completeTransactionOperation(token, failure: effectiveFailure)
            return outcome
        }

        private func abortAppenderEntry(_ id: AppenderId) async -> AppenderAbortOutcome {

            guard let entry = appenders.removeValue(forKey: id) else {
                let cleanup = DatabaseError.appenderCleanup(
                    "Appender scope registry entry disappeared before abort cleanup."
                )
                enterFailClosed("Appender scope registry entry disappeared before abort cleanup.")
                return .cleanup(cleanup)
            }

            if let terminal = entry.terminalFailure {
                if let nativeAppender = entry.appender {
                    let discard = discardAppenderForScope(nativeAppender)
                    if discard.bufferedDataOutcomeAmbiguous, entry.mode == .ordinary {
                        await database.observationCoordinator.invalidate(
                            entry.targetInvalidation
                        )
                    }
                    if let cleanup = discard.error {
                        switch terminal {
                        case .database(let original):
                            return .terminal(.cleanup(original: original, cleanup: cleanup))
                        case .cleanup:
                            return .terminal(terminal)
                        }
                    }
                }
                return .terminal(terminal)
            }

            guard let nativeAppender = entry.appender else {
                let cleanup = DatabaseError.appenderCleanup(
                    "Live Appender scope lost its native owner before abort cleanup."
                )
                enterFailClosed("Live Appender scope lost its native owner before abort cleanup.")
                return .cleanup(cleanup)
            }

            let discard = discardAppenderForScope(nativeAppender)
            if discard.bufferedDataOutcomeAmbiguous, entry.mode == .ordinary {
                await database.observationCoordinator.invalidate(entry.targetInvalidation)
            }
            if let cleanup = discard.error {
                return .cleanup(cleanup)
            }
            return .cleaned
        }

        func finishAppenderScopeSuccess(
            authority: ConnectionAuthority,
            _ id: AppenderId
        ) async throws {
            guard ownsLiveAuthority(authority) else {
                throw DatabaseError.poolLeaseExpired
            }
            guard appenders[id]?.authority == authority else {
                throw DatabaseError.poolLeaseExpired
            }
            defer { releaseOrdinaryLease() }

            _ = try await finalizeAppenderEntry(id)
        }

        func finishTransactionAppenderScopeSuccess(
            authority: ConnectionAuthority,
            _ id: AppenderId,
            token: TransactionOperationToken
        ) async throws {
            guard ownsLiveAuthority(authority) else {
                throw DatabaseError.poolLeaseExpired
            }
            guard transactionState?.connectionAuthority == authority,
                  transactionState?.id == token.reservationId else {
                throw DatabaseError.transactionEnded
            }
            guard appenders[id]?.authority == authority else {
                throw DatabaseError.poolLeaseExpired
            }
            do {
                let success = try await finalizeAppenderEntry(id)
                guard case .transaction(let reservationId) = success.mode,
                      reservationId == token.reservationId else {
                    let message = "Transaction Appender observation mode lost its matching reservation."
                    enterFailClosed(message)
                    await database.observationCoordinator.invalidate(.database)
                    let error = DatabaseError.connectionUnusable(message)
                    completeTransactionOperation(token, failure: .database(error))
                    throw error
                }

                guard mergeTransactionObservation(
                    reservationId,
                    invalidation: success.targetInvalidation
                ) else {
                    await database.observationCoordinator.invalidate(.database)
                    let message = "Transaction Appender target impact lost its active reservation."
                    let error = DatabaseError.connectionUnusable(message)
                    completeTransactionOperation(token, failure: .database(error))
                    throw error
                }

                completeTransactionOperation(token, failure: nil)
            } catch is CancellationError {
                completeTransactionOperation(token, failure: .cancelled)
                throw CancellationError()
            } catch let error as AppenderCleanupError {
                let failure: TransactionRollbackOnlyReason
                if error.originalError is CancellationError {
                    failure = .cancelled
                } else if let databaseError = error.originalError as? DatabaseError {
                    failure = .database(databaseError)
                } else {
                    failure = .database(
                        .appenderTransactionAborted(String(describing: error.originalError))
                    )
                }
                completeTransactionOperation(token, failure: failure)
                throw error
            } catch let error as DatabaseError {
                completeTransactionOperation(token, failure: .database(error))
                throw error
            } catch {
                let mapped = DatabaseError.appenderTransactionAborted(String(describing: error))
                completeTransactionOperation(token, failure: .database(mapped))
                throw error
            }
        }

        private func finalizeAppenderEntry(
            _ id: AppenderId
        ) async throws -> AppenderFinalizationSuccess {

            guard let entry = appenders.removeValue(forKey: id) else {
                let message = "Appender scope registry entry disappeared before finalization."
                enterFailClosed(message)
                throw DatabaseError.appenderCleanup(message)
            }

            if let terminal = entry.terminalFailure {
                if let nativeAppender = entry.appender {
                    let discard = discardAppenderForScope(nativeAppender)
                    if discard.bufferedDataOutcomeAmbiguous, entry.mode == .ordinary {
                        await database.observationCoordinator.invalidate(
                            entry.targetInvalidation
                        )
                    }
                    if let cleanup = discard.error {
                        switch terminal {
                        case .database(let original):
                            throw AppenderCleanupError(
                                originalError: original,
                                cleanupError: cleanup
                            )
                        case .cleanup:
                            try terminal.throwStored()
                        }
                    }
                }
                try terminal.throwStored()
            }

            guard let nativeAppender = entry.appender else {
                let message = "Live Appender scope lost its native owner before finalization."
                enterFailClosed(message)
                throw DatabaseError.appenderCleanup(message)
            }

            do {
                try ensureUsable()
            } catch {
                let discard = discardAppenderForScope(nativeAppender)
                if discard.bufferedDataOutcomeAmbiguous, entry.mode == .ordinary {
                    await database.observationCoordinator.invalidate(
                        entry.targetInvalidation
                    )
                }
                if let cleanup = discard.error {
                    throw AppenderCleanupError(
                        originalError: error,
                        cleanupError: cleanup
                    )
                }
                throw error
            }

            do {
                try Task.checkCancellation()
            } catch {
                let cancellation = CancellationError()
                let discard = discardAppenderForScope(nativeAppender)
                if discard.bufferedDataOutcomeAmbiguous, entry.mode == .ordinary {
                    await database.observationCoordinator.invalidate(
                        entry.targetInvalidation
                    )
                }
                if let cleanup = discard.error {
                    throw AppenderCleanupError(
                        originalError: cancellation,
                        cleanupError: cleanup
                    )
                }
                throw cancellation
            }

            do {
                try nativeAppender.close()
            } catch let error as NativeAppenderError {
                let mapped = mapNativeAppenderError(error)
                switch entry.mode {
                case .transaction:
                    break
                case .ordinary:
                    switch error.stage {
                    case .finalization:
                        await database.observationCoordinator.invalidate(
                            entry.targetInvalidation
                        )
                    case .cleanup:
                        if entry.ordinaryRowsSinceFlush > 0 {
                            await database.observationCoordinator.invalidate(
                                entry.targetInvalidation
                            )
                        }
                    case .creation, .appendColumn, .rowCompletion:
                        await database.observationCoordinator.invalidate(
                            entry.targetInvalidation
                        )
                    }
                }
                throw mapped
            } catch {
                let primary = DatabaseError.appenderFinalization(String(describing: error))
                if entry.mode == .ordinary {
                    await database.observationCoordinator.invalidate(
                        entry.targetInvalidation
                    )
                }
                let discard = discardAppenderForScope(nativeAppender)
                if let cleanup = discard.error {
                    throw AppenderCleanupError(
                        originalError: primary,
                        cleanupError: cleanup
                    )
                }
                throw primary
            }

            let success = AppenderFinalizationSuccess(
                targetInvalidation: entry.targetInvalidation,
                mode: entry.mode
            )
            if case .ordinary = entry.mode, entry.ordinaryRowsSinceFlush > 0 {
                await database.observationCoordinator.invalidate(entry.targetInvalidation)
            }
            return success
        }

        private func discardAppenderForScope(
            _ nativeAppender: NativeAppender
        ) -> AppenderDiscardResult {
            do {
                try nativeAppender.discard()
                return AppenderDiscardResult(
                    error: nil,
                    bufferedDataOutcomeAmbiguous: false
                )
            } catch let error as NativeAppenderError {
                let cleanup = mapNativeAppenderError(error)
                if error.bufferedDataOutcomeAmbiguous {
                    enterFailClosed(
                        "Appender cleanup left buffered-data outcome ambiguous: \(error.message)"
                    )
                }
                return AppenderDiscardResult(
                    error: cleanup,
                    bufferedDataOutcomeAmbiguous: error.bufferedDataOutcomeAmbiguous
                )
            } catch {
                let message = "Unexpected Appender cleanup failure: \(String(describing: error))"
                enterFailClosed(message)
                return AppenderDiscardResult(
                    error: .appenderCleanup(message),
                    bufferedDataOutcomeAmbiguous: false
                )
            }
        }

        func executePreparedStatementQuery(
            authority: ConnectionAuthority,
            _ id: StatementId,
            dynamicBindings: [Value]
        ) async throws -> QueryResult {
            try await executeOrdinaryReusablePreparedStatement(
                authority: authority,
                id,
                dynamicBindings: dynamicBindings,
                materializeRows: true
            )
        }

        func executePreparedStatementMutation(
            authority: ConnectionAuthority,
            _ id: StatementId,
            dynamicBindings: [Value]
        ) async throws -> UInt64 {
            let result = try await executeOrdinaryReusablePreparedStatement(
                authority: authority,
                id,
                dynamicBindings: dynamicBindings,
                materializeRows: false
            )
            return result.rowsChanged
        }

        func executeTransactionPreparedStatementQuery(
            authority: ConnectionAuthority,
            _ id: StatementId,
            dynamicBindings: [Value],
            token: TransactionOperationToken
        ) async throws -> QueryResult {
            try await executeTransactionReusablePreparedStatement(
                authority: authority,
                id,
                dynamicBindings: dynamicBindings,
                token: token,
                materializeRows: true
            )
        }

        func executeTransactionPreparedStatementMutation(
            authority: ConnectionAuthority,
            _ id: StatementId,
            dynamicBindings: [Value],
            token: TransactionOperationToken
        ) async throws -> UInt64 {
            let result = try await executeTransactionReusablePreparedStatement(
                authority: authority,
                id,
                dynamicBindings: dynamicBindings,
                token: token,
                materializeRows: false
            )
            return result.rowsChanged
        }

        private func executeOrdinaryReusablePreparedStatement(
            authority: ConnectionAuthority,
            _ id: StatementId,
            dynamicBindings: [Value],
            materializeRows: Bool
        ) async throws -> QueryResult {
            try await acquireOrdinaryLease(authority: authority)
            defer { releaseOrdinaryLease() }
            return try await executeReusablePreparedStatementNative(
                id,
                authority: authority,
                dynamicBindings: dynamicBindings,
                materializeRows: materializeRows,
                observationPublicationPolicy: .ordinary(nil)
            )
        }

        private func executeTransactionReusablePreparedStatement(
            authority: ConnectionAuthority,
            _ id: StatementId,
            dynamicBindings: [Value],
            token: TransactionOperationToken,
            materializeRows: Bool
        ) async throws -> QueryResult {
            try ensureRegisteredTransactionOperationAuthority(
                authority,
                token: token
            )
            try await acquireTransactionNativeAdmission(token)

            do {
                let result = try await executeReusablePreparedStatementNative(
                    id,
                    authority: authority,
                    dynamicBindings: dynamicBindings,
                    materializeRows: materializeRows,
                    transactionOperationToken: token,
                    observationPublicationPolicy: .transaction(token.reservationId, nil)
                )
                completeTransactionOperation(token, failure: nil)
                return result
            } catch is CancellationError {
                completeTransactionOperation(token, failure: .cancelled)
                throw CancellationError()
            } catch let error as DatabaseError {
                completeTransactionOperation(token, failure: .database(error))
                throw error
            } catch {
                let mapped = DatabaseError.invalidResult(String(describing: error))
                completeTransactionOperation(token, failure: .database(mapped))
                throw mapped
            }
        }

        private func executeReusablePreparedStatementNative(
            _ id: StatementId,
            authority: ConnectionAuthority,
            dynamicBindings: [Value],
            materializeRows: Bool,
            transactionOperationToken: TransactionOperationToken? = nil,
            observationPublicationPolicy: NativeObservationPublicationPolicy = .none
        ) async throws -> QueryResult {
            do {
                try Task.checkCancellation()
                if let token = transactionOperationToken {
                    try ensureRegisteredTransactionOperationAuthority(
                        authority,
                        token: token
                    )
                } else {
                    try ensurePoolLeaseAdmission(authority)
                }
                try ensureUsable()

                guard var entry = preparedStatements[id] else {
                    throw DatabaseError.statementUnusable(
                        "Reusable statement is no longer registered on its originating Connection."
                    )
                }
                guard entry.authority == authority else {
                    throw DatabaseError.poolLeaseExpired
                }
                guard let statement = entry.statement else {
                    throw DatabaseError.statementUnusable(
                        entry.unusableMessage ?? "Reusable statement is no longer usable."
                    )
                }
                guard dynamicBindings.count == entry.dynamicArgumentCount else {
                    throw DatabaseError.invalidResult(
                        "Reusable statement dynamic argument count diverged from its registered template."
                    )
                }

                var concreteBindings: [Value] = []
                concreteBindings.reserveCapacity(entry.bindingLayout.count)
                for source in entry.bindingLayout {
                    switch source {
                    case .fixed(let value):
                        concreteBindings.append(value)
                    case .dynamic(let index):
                        guard dynamicBindings.indices.contains(index) else {
                            throw DatabaseError.invalidResult(
                                "Reusable statement binding layout referenced an unavailable dynamic argument."
                            )
                        }
                        concreteBindings.append(dynamicBindings[index])
                    }
                }

                var resolvedPublicationPolicy = observationPublicationPolicy
                if case .ordinary = observationPublicationPolicy {
                    let candidate: ObservationRelationCandidate?
                    if entry.bindingLayout.count == concreteBindings.count,
                       statement.parameterCount == concreteBindings.count {
                        candidate = await ordinaryStatementMutationRelationCandidate(
                            preparationTrace: entry.preparationTrace,
                            bindingLayout: entry.bindingLayout,
                            bindings: concreteBindings
                        )
                    } else {
                        candidate = nil
                    }
                    resolvedPublicationPolicy = .ordinary(candidate)
                }
                if case .transaction(let reservationId, _) = observationPublicationPolicy {
                    let candidate: ObservationRelationCandidate?
                    if entry.bindingLayout.count == concreteBindings.count,
                       statement.parameterCount == concreteBindings.count,
                       let operationToken = transactionOperationToken,
                       operationToken.reservationId == reservationId {
                        candidate = await transactionStatementMutationRelationCandidate(
                            preparationTrace: entry.preparationTrace,
                            bindingLayout: entry.bindingLayout,
                            bindings: concreteBindings,
                            operationToken: operationToken
                        )
                    } else {
                        candidate = nil
                    }
                    resolvedPublicationPolicy = .transaction(reservationId, candidate)
                }

                do {
                    try statement.clearBindings()
                } catch let error as NativeDuckDBError {
                    let message = error.message
                    entry.statement = nil
                    entry.unusableMessage = message
                    preparedStatements[id] = entry
                    throw DatabaseError.statementUnusable(message)
                }

                for (offset, binding) in concreteBindings.enumerated() {
                    try statement.bind(binding, at: offset + 1)
                }

                return try await executePreparedStatement(
                    statement,
                    materializeRows: materializeRows,
                    cancellationPolicy: .cooperative,
                    observationPublicationPolicy: resolvedPublicationPolicy
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as NativeDuckDBError {
                throw mapNativeError(error)
            }
        }

        /// Acquires an ordinary-operation lease without bypassing a live flat transaction.
        func acquireOrdinaryLease(
            authority: ConnectionAuthority
        ) async throws {
            try ensurePoolLeaseAdmission(authority)
            try ensureUsable()
            guard !isManualTransactionLive(authority: authority) else {
                throw DatabaseError.transactionScopeViolation
            }
            let waiterId = OuterAdmissionWaiterId()

            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                switch outerAdmissionState.requestOrdinary(waiterId: waiterId) {
                case .admitted:
                    continuation.resume()
                case .queued:
                    outerWaiters[waiterId] = continuation
                }
            }
        }

        /// Reserves this Connection for a managed or flat transaction.
        func acquireTransactionReservation(
            authority: ConnectionAuthority,
            ownership: TransactionOwnershipMode = .managedClosure
        ) async throws -> TransactionReservationId {
            try ensurePoolLeaseAdmission(authority)
            try ensureUsable()
            let reservationId = TransactionReservationId()
            let waiterId = OuterAdmissionWaiterId()

            do {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    do {
                        let decision = try outerAdmissionState.requestTransaction(
                            reservationId,
                            waiterId: waiterId
                        )
                        lifecycleStateMachine = TransactionLifecycleStateMachine()
                        transactionState = TransactionReservationState(
                            id: reservationId,
                            connectionAuthority: authority,
                            ownership: ownership
                        )

                        switch decision {
                        case .admitted:
                            continuation.resume()
                        case .queued:
                            outerWaiters[waiterId] = continuation
                            resumeQueuedTransactionReservationWaiters()
                        }
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
                return reservationId
            } catch {
                if transactionState?.id == reservationId {
                    transactionState = nil
                }
                let cancelledRequests = outerAdmissionState.cancelPendingTransaction(reservationId)
                for request in cancelledRequests {
                    guard let continuation = outerWaiters.removeValue(forKey: request.waiterId) else {
                        enterFailClosed("Transaction admission scheduler lost a cancelled continuation.")
                        continue
                    }
                    continuation.resume(throwing: error)
                }
                throw error
            }
        }

        /// Waits until the requested number of transaction reservations are queued for deterministic tests.
        func waitForQueuedTransactionReservationCountForTesting(_ expectedCount: Int) async {
            guard queuedTransactionReservationIdsForTesting.count < expectedCount else {
                return
            }
            await withCheckedContinuation { continuation in
                queuedTransactionReservationWaiters.append((expectedCount, continuation))
            }
        }

        /// Returns queued transaction reservation identities for deterministic admission-order tests.
        var queuedTransactionReservationIdsForTesting: [TransactionReservationId] {
            outerAdmissionState.queuedRequests.compactMap { request in
                guard case .transaction(_, let reservationId) = request else {
                    return nil
                }
                return reservationId
            }
        }

        /// Installs a one-shot pause after catalog capture and before native BEGIN for deterministic tests.
        func installTransactionBeginTestHookForTesting(
            _ hook: (@Sendable (TransactionReservationId) async -> Void)?
        ) {
            transactionBeginTestHook = hook
        }

        /// Executes one trusted lifecycle statement without updating transaction state for ambiguity tests.
        func executeLifecycleStatementForTesting(_ snapshot: PreparedQuerySnapshot) async throws {
            let statement = try prepareNativeStatement(snapshot, policy: .lifecycle)
            _ = try await executePreparedStatement(
                statement,
                materializeRows: false,
                cancellationPolicy: .definitive
            )
        }

        private func resumeQueuedTransactionReservationWaiters() {
            let queuedCount = queuedTransactionReservationIdsForTesting.count
            let ready = queuedTransactionReservationWaiters.filter { $0.0 <= queuedCount }
            queuedTransactionReservationWaiters.removeAll { $0.0 <= queuedCount }
            for (_, continuation) in ready {
                continuation.resume()
            }
        }

        private func drainOuterWaitersForPoolClosing() {
            let queuedRequests = outerAdmissionState.drainQueuedRequests()

            for request in queuedRequests {
                if case .transaction(_, let reservationId) = request,
                   outerAdmissionState.lease != .transaction(reservationId) {
                    if transactionState?.id == reservationId {
                        transactionState = nil
                        lifecycleStateMachine = TransactionLifecycleStateMachine()
                    }
                    outerAdmissionState.endTransaction(reservationId)
                }

                guard let continuation = outerWaiters.removeValue(forKey: request.waiterId) else {
                    enterFailClosed(
                        "Connection admission scheduler lost a queued continuation during pooled return."
                    )
                    continue
                }
                continuation.resume(throwing: DatabaseError.poolLeaseExpired)
            }

            if !outerWaiters.isEmpty {
                enterFailClosed(
                    "Connection admission scheduler retained an unknown waiter during pooled return."
                )
            }

            resumePoolLeaseDrainWaiterIfQuiescent()
        }

        private func waitForPoolLeaseQuiescence() async {
            guard outerAdmissionState.lease != nil else {
                return
            }

            await withCheckedContinuation { continuation in
                guard outerAdmissionState.lease != nil else {
                    continuation.resume()
                    return
                }
                guard poolLeaseDrainWaiter == nil else {
                    enterFailClosed("Pooled Connection installed more than one return drain waiter.")
                    continuation.resume()
                    return
                }
                poolLeaseDrainWaiter = continuation
            }
        }

        private func resumePoolLeaseDrainWaiterIfQuiescent() {
            guard poolLeaseState.isClosing,
                  outerAdmissionState.lease == nil,
                  let waiter = poolLeaseDrainWaiter else {
                return
            }
            poolLeaseDrainWaiter = nil
            waiter.resume()
        }

        private func invalidatePreparedStatements(
            createdBy token: ConnectionPoolLeaseToken
        ) {
            let ids = preparedStatements.compactMap { id, entry in
                entry.poolLeaseToken == token ? id : nil
            }
            for id in ids {
                preparedStatements.removeValue(forKey: id)
            }
        }

        private func rollbackLeakedManualTransactionForPoolReturn() async -> DatabaseError? {
            guard let state = transactionState,
                  state.ownership == .manualHandle,
                  state.terminalState == .active else {
                return nil
            }

            do {
                let lifecycle = try TransactionLifecycleSnapshots()
                _ = try await beginManualTransactionFinalization(state.id)
                return await rollbackTransaction(
                    state.id,
                    rollback: lifecycle.rollback
                )
            } catch let error as DatabaseError {
                return error
            } catch {
                return .transactionRollback(lifecycleFailureMessage(error))
            }
        }

        func releaseOrdinaryLease() {
            guard outerAdmissionState.lease == .ordinary else {
                return
            }
            outerAdmissionState.releaseOrdinary()
            if poolLeaseState.isClosing {
                resumePoolLeaseDrainWaiterIfQuiescent()
                return
            }
            admitNextOuterWaiter()
        }

        private func admitNextOuterWaiter() {
            guard case .usable = usability else {
                drainOuterWaitersForFailClosedConnection()
                return
            }

            while let request = outerAdmissionState.admitNextQueuedRequest() {
                guard let continuation = outerWaiters.removeValue(forKey: request.waiterId) else {
                    enterFailClosed("Connection admission scheduler lost a queued continuation.")
                    return
                }

                switch request {
                case .ordinary:
                    continuation.resume()
                    return
                case .transaction(_, let reservationId):
                    guard transactionState?.id == reservationId,
                          outerAdmissionState.lease == .transaction(reservationId) else {
                        if transactionState?.id == reservationId {
                            transactionState = nil
                        }
                        outerAdmissionState.endTransaction(reservationId)
                        continuation.resume(throwing: DatabaseError.transactionEnded)
                        continue
                    }
                    continuation.resume()
                    return
                }
            }
        }

        /// Registers new transaction work while this exact lease still accepts active admission.
        func registerTransactionOperation(
            authority: ConnectionAuthority,
            _ reservationId: TransactionReservationId
        ) async throws -> TransactionOperationToken {
            try ensurePoolLeaseAdmission(authority)
            try ensureUsable()
            guard var state = transactionState,
                  state.id == reservationId,
                  state.connectionAuthority == authority else {
                throw DatabaseError.transactionEnded
            }

            let token = try state.registerOperation()
            transactionState = state

            let testHook = transactionOperationRegistrationTestHook
            transactionOperationRegistrationTestHook = nil
            if let testHook {
                await testHook(token)
            }

            return token
        }

        /// Installs a one-shot registration probe for deterministic transaction-drain tests.
        func installTransactionOperationRegistrationTestHook(
            _ hook: @escaping @Sendable (TransactionOperationToken) async -> Void
        ) {
            transactionOperationRegistrationTestHook = hook
        }

        /// Verifies the exact Connection authority that owns a transaction reservation.
        private func ensureTransactionAuthority(
            _ authority: ConnectionAuthority,
            reservationId: TransactionReservationId
        ) throws {
            try ensurePoolLeaseAdmission(authority)
            guard let state = transactionState,
                  state.id == reservationId,
                  state.connectionAuthority == authority else {
                throw DatabaseError.transactionEnded
            }
        }

        /// Authorizes only an operation already registered under this exact transaction and lease.
        private func ensureRegisteredTransactionOperationAuthority(
            _ authority: ConnectionAuthority,
            token: TransactionOperationToken
        ) throws {
            guard ownsLiveAuthority(authority), authority.permitsCurrentScope else {
                throw DatabaseError.poolLeaseExpired
            }
            guard let state = transactionState,
                  state.id == token.reservationId,
                  state.connectionAuthority == authority,
                  state.operations[token.operationId] != nil else {
                throw DatabaseError.transactionEnded
            }
        }

        func resolveTransactionPreparationFailure(
            authority: ConnectionAuthority,
            _ token: TransactionOperationToken,
            error: DatabaseError
        ) throws {
            try ensureRegisteredTransactionOperationAuthority(authority, token: token)
            try ensureUsable()
            guard var state = transactionState,
                  state.id == token.reservationId,
                  state.connectionAuthority == authority else {
                throw DatabaseError.transactionEnded
            }

            do {
                let transition = try state.resolvePreparationFailure(token, error: error)
                transactionState = state
                if let transition {
                    resumeTransactionOperationWaiters(
                        transition.queuedOperationIds,
                        with: transition.reason
                    )
                }
            } catch {
                transactionState = state
                throw error
            }
        }

        func executeTransactionQuery(
            authority: ConnectionAuthority,
            _ snapshot: PreparedQuerySnapshot,
            token: TransactionOperationToken
        ) async throws -> QueryResult {
            try ensureRegisteredTransactionOperationAuthority(authority, token: token)
            try await acquireTransactionNativeAdmission(token)

            do {
                try await classifyTransactionSnapshot(
                    snapshot,
                    operationToken: token
                )
                let candidate = await transactionMutationRelationCandidate(
                    for: snapshot,
                    operationToken: token
                )
                let result = try await executeUserSnapshot(
                    snapshot,
                    materializeRows: true,
                    observationPublicationPolicy: .transaction(token.reservationId, candidate)
                )
                completeTransactionOperation(token, failure: nil)
                return result
            } catch is CancellationError {
                completeTransactionOperation(token, failure: .cancelled)
                throw CancellationError()
            } catch let error as DatabaseError {
                completeTransactionOperation(token, failure: .database(error))
                throw error
            } catch {
                let mapped = DatabaseError.invalidResult(String(describing: error))
                completeTransactionOperation(token, failure: .database(mapped))
                throw mapped
            }
        }

        func executeTransactionStatement(
            authority: ConnectionAuthority,
            _ snapshot: PreparedQuerySnapshot,
            token: TransactionOperationToken
        ) async throws -> UInt64 {
            try ensureRegisteredTransactionOperationAuthority(authority, token: token)
            try await acquireTransactionNativeAdmission(token)

            do {
                try await classifyTransactionSnapshot(
                    snapshot,
                    operationToken: token
                )
                let candidate = await transactionMutationRelationCandidate(
                    for: snapshot,
                    operationToken: token
                )
                let result = try await executeUserSnapshot(
                    snapshot,
                    materializeRows: false,
                    observationPublicationPolicy: .transaction(token.reservationId, candidate)
                )
                completeTransactionOperation(token, failure: nil)
                return result.rowsChanged
            } catch is CancellationError {
                completeTransactionOperation(token, failure: .cancelled)
                throw CancellationError()
            } catch let error as DatabaseError {
                completeTransactionOperation(token, failure: .database(error))
                throw error
            } catch {
                let mapped = DatabaseError.invalidResult(String(describing: error))
                completeTransactionOperation(token, failure: .database(mapped))
                throw mapped
            }
        }

        func acquireTransactionNativeAdmission(
            _ token: TransactionOperationToken
        ) async throws {
            try ensureUsable()
            guard let activeState = transactionState,
                  activeState.id == token.reservationId else {
                throw DatabaseError.transactionEnded
            }
            try ensureRegisteredTransactionOperationAuthority(
                activeState.connectionAuthority,
                token: token
            )

            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard var state = transactionState,
                      state.id == token.reservationId,
                      state.connectionAuthority == activeState.connectionAuthority else {
                    continuation.resume(throwing: DatabaseError.transactionEnded)
                    return
                }

                do {
                    let decision = try state.requestNativeAdmission(token)
                    transactionState = state

                    switch decision {
                    case .admitted:
                        continuation.resume()
                    case .queued:
                        transactionOperationWaiters[token.operationId] = continuation
                    }
                } catch {
                    transactionState = state
                    continuation.resume(throwing: error)
                }
            }
        }

        private func classifyTransactionSnapshot(
            _ snapshot: PreparedQuerySnapshot,
            operationToken: TransactionOperationToken
        ) async throws {
            guard var state = transactionState,
                  state.id == operationToken.reservationId,
                  state.operations[operationToken.operationId] == .nativeActive,
                  state.nativeActiveOperation == operationToken.operationId,
                  outerAdmissionState.lease == .transaction(operationToken.reservationId) else {
                throw DatabaseError.transactionEnded
            }

            guard !beginsPreservingConnectionContext(snapshot.preparationTrace) else {
                if catalogProofEligibility == .tainted {
                    state.markPrecisionGlobal()
                    transactionState = state
                }
                return
            }

            catalogProofEligibility = .tainted
            state.markPrecisionGlobal()
            if state.heldCatalogUncertaintyToken != nil {
                transactionState = state
                return
            }
            transactionState = state

            let uncertaintyToken = await database.observationCoordinator.enterCatalogUncertainty()
            guard var currentState = transactionState,
                  currentState.id == operationToken.reservationId,
                  currentState.operations[operationToken.operationId] == .nativeActive,
                  currentState.nativeActiveOperation == operationToken.operationId,
                  outerAdmissionState.lease == .transaction(operationToken.reservationId) else {
                retainedFailClosedCatalogUncertaintyTokens.insert(uncertaintyToken)
                enterFailClosed(
                    "Transaction reservation was lost after entering catalog uncertainty."
                )
                throw DatabaseError.connectionUnusable(
                    "Transaction reservation was lost after entering catalog uncertainty."
                )
            }

            guard currentState.holdCatalogUncertaintyToken(uncertaintyToken) else {
                retainedFailClosedCatalogUncertaintyTokens.insert(uncertaintyToken)
                transactionState = currentState
                enterFailClosed(
                    "Transaction acquired more than one catalog uncertainty owner."
                )
                throw DatabaseError.connectionUnusable(
                    "Transaction acquired more than one catalog uncertainty owner."
                )
            }
            transactionState = currentState
        }

        func completeTransactionOperation(
            _ token: TransactionOperationToken,
            failure: TransactionRollbackOnlyReason?
        ) {
            guard var state = transactionState, state.id == token.reservationId,
                  let transition = state.completeNativeOperation(token, failure: failure) else {
                return
            }

            transactionState = state

            if let rollbackTransition = transition.rollbackOnlyTransition {
                guard resumeTransactionOperationWaiters(
                    rollbackTransition.queuedOperationIds,
                    with: rollbackTransition.reason
                ) else {
                    resumeTransactionDrainWaiter()
                    return
                }
            }

            if let inconsistencyOperationId = transition.schedulerInconsistencyOperationId {
                let message = "Transaction operation scheduler state became inconsistent."
                transactionOperationWaiters.removeValue(forKey: inconsistencyOperationId)?.resume(
                    throwing: DatabaseError.connectionUnusable(message)
                )
                enterFailClosed(message)
                resumeTransactionDrainWaiter()
                return
            }

            if let nextOperationId = transition.nextNativeOperationId {
                guard let waiter = transactionOperationWaiters.removeValue(forKey: nextOperationId) else {
                    enterFailClosed("Transaction operation scheduler lost a queued continuation.")
                    resumeTransactionDrainWaiter()
                    return
                }
                waiter.resume()
            }

            if transition.shouldResumeFinalizationDrain {
                resumeTransactionDrainWaiter()
            }
        }

        /// Starts normal transaction finalization and drains queued transaction operations.
        func beginTransactionFinalization(
            _ reservationId: TransactionReservationId
        ) async throws -> TransactionRollbackOnlyReason? {
            try ensureUsable()
            guard var state = transactionState, state.id == reservationId else {
                throw DatabaseError.transactionEnded
            }
            guard !state.isClosing else {
                throw DatabaseError.transactionEnded
            }

            let transition = state.beginFinalization()
            transactionState = state
            resumeTransactionOperationWaitersAsEnded(transition.queuedOperationIds)

            if transition.waitsForNativeActiveOperation {
                await withCheckedContinuation { continuation in
                    transactionDrainWaiter = continuation
                }
            }

            return transactionState?.rollbackOnlyReason ?? transition.rollbackOnlyReason
        }

        /// Returns the retained terminal state for a transaction reservation, when present.
        func transactionTerminalSnapshot(
            _ reservationId: TransactionReservationId
        ) -> TransactionTerminalSnapshot? {
            guard let state = transactionState, state.id == reservationId else {
                return nil
            }
            return TransactionTerminalSnapshot(
                state: state.terminalState,
                failure: state.manualFinalizerFailure
            )
        }

        /// Starts transaction teardown after the Connection has entered irreversible fail-closed state.
        func beginFailClosedTransactionTeardown(
            _ reservationId: TransactionReservationId
        ) async throws -> TransactionRollbackOnlyReason? {
            guard transactionState?.id == reservationId,
                  outerAdmissionState.lease == .transaction(reservationId),
                  case .unusable(let message) = usability else {
                throw DatabaseError.transactionRollback(
                    "Fail-closed transaction teardown lost the active transaction reservation."
                )
            }

            guard var state = transactionState, state.id == reservationId else {
                throw DatabaseError.transactionRollback(
                    "Fail-closed transaction teardown lost the active transaction reservation."
                )
            }

            let transition = state.beginFinalization()
            transactionState = state
            for operationId in transition.queuedOperationIds {
                transactionOperationWaiters.removeValue(forKey: operationId)?.resume(
                    throwing: DatabaseError.connectionUnusable(message)
                )
            }

            if transition.waitsForNativeActiveOperation {
                await withCheckedContinuation { continuation in
                    transactionDrainWaiter = continuation
                }
            }

            return transactionState?.rollbackOnlyReason ?? transition.rollbackOnlyReason
        }

        func beginTransaction(
            _ reservationId: TransactionReservationId,
            begin: PreparedQuerySnapshot,
            rollback: PreparedQuerySnapshot
        ) async -> TransactionBeginOutcome {
            do {
                try ensureUsable()
                guard transactionState?.id == reservationId,
                      outerAdmissionState.lease == .transaction(reservationId) else {
                    return .failed(primary: .transactionEnded, rollbackFailure: nil)
                }

                try await captureTransactionCatalogEpochAfterAdmission(reservationId)

                let beginTestHook = transactionBeginTestHook
                transactionBeginTestHook = nil
                if let beginTestHook {
                    await beginTestHook(reservationId)
                }
                guard transactionState?.id == reservationId,
                      outerAdmissionState.lease == .transaction(reservationId) else {
                    throw DatabaseError.transactionEnded
                }

                guard lifecycleStateMachine.beginStart(isCancelled: Task.isCancelled) else {
                    endTransactionReservation(reservationId)
                    return .cancelledBeforeStart
                }

                let statement = try prepareNativeStatement(begin, policy: .lifecycle)
                _ = try await executePreparedStatement(
                    statement,
                    materializeRows: false,
                    cancellationPolicy: .definitive
                )

                guard var state = transactionState, state.id == reservationId else {
                    return .failed(primary: .transactionEnded, rollbackFailure: nil)
                }
                state.openBody()
                transactionState = state
                return .started
            } catch {
                let primary = DatabaseError.transactionBegin(lifecycleFailureMessage(error))
                let rollbackFailure = await rollbackTransaction(
                    reservationId,
                    rollback: rollback
                )
                return .failed(primary: primary, rollbackFailure: rollbackFailure)
            }
        }

        private func captureTransactionCatalogEpochAfterAdmission(
            _ reservationId: TransactionReservationId
        ) async throws {
            guard var state = transactionState,
                  state.id == reservationId,
                  outerAdmissionState.lease == .transaction(reservationId) else {
                throw DatabaseError.transactionEnded
            }

            state.capturePrecisionCatalogEpoch(nil)
            transactionState = state
            guard catalogProofEligibility == .pristine else {
                return
            }

            let epoch = await database.observationCoordinator.captureCleanCatalogEpoch()
            guard var currentState = transactionState,
                  currentState.id == reservationId,
                  outerAdmissionState.lease == .transaction(reservationId) else {
                enterFailClosed(
                    "Transaction reservation was lost while capturing its catalog epoch."
                )
                throw DatabaseError.connectionUnusable(
                    "Transaction reservation was lost while capturing its catalog epoch."
                )
            }

            if catalogProofEligibility == .pristine {
                currentState.capturePrecisionCatalogEpoch(epoch)
            } else {
                currentState.capturePrecisionCatalogEpoch(nil)
            }
            transactionState = currentState
        }

        /// Attempts native COMMIT and applies the transaction lifecycle failure policy.
        func commitTransaction(
            _ reservationId: TransactionReservationId,
            commit: PreparedQuerySnapshot,
            rollback: PreparedQuerySnapshot,
            retainTerminalState: Bool = false
        ) async -> TransactionCommitOutcome {
            do {
                try ensureUsable()
                guard transactionState?.id == reservationId,
                      outerAdmissionState.lease == .transaction(reservationId) else {
                    return .failed(primary: .transactionEnded, rollbackFailure: nil)
                }

                guard lifecycleStateMachine.commitStart(isCancelled: Task.isCancelled) else {
                    return .cancelledBeforeStart
                }

                do {
                    let statement = try prepareNativeStatement(commit, policy: .lifecycle)
                    _ = try await executePreparedStatement(
                        statement,
                        materializeRows: false,
                        cancellationPolicy: .definitive
                    ) {
                        lifecycleStateMachine.commitSchedulingAttempted()
                    }
                    let publicationOwnership = takeTransactionTerminalPublicationOwnership(
                        reservationId
                    )
                    if retainTerminalState {
                        completeTransactionFinalization(
                            reservationId,
                            state: .committed,
                            failure: nil
                        )
                    } else {
                        endTransactionReservation(reservationId)
                    }
                    await publishTransactionTerminalOwnership(publicationOwnership)
                    return .committed
                } catch {
                    let message = lifecycleFailureMessage(error)
                    let primary = DatabaseError.transactionCommit(message)

                    switch lifecycleStateMachine.commitFailurePolicy {
                    case .rollbackCleanup:
                        let rollbackFailure = await rollbackTransaction(
                            reservationId,
                            rollback: rollback,
                            retainTerminalState: retainTerminalState,
                            originalError: .database(primary),
                            successFailure: .database(primary)
                        )
                        return .failed(primary: primary, rollbackFailure: rollbackFailure)
                    case .failClosed:
                        enterFailClosed(
                            "COMMIT outcome became ambiguous after native scheduling: \(message)"
                        )
                        let publicationOwnership = takeTransactionTerminalPublicationOwnership(
                            reservationId,
                            invalidation: .database
                        )
                        completeTransactionFinalization(
                            reservationId,
                            state: .finalizationFailed,
                            failure: .database(primary)
                        )
                        if !retainTerminalState {
                            endTransactionReservation(reservationId)
                        }
                        await publishTransactionTerminalOwnership(publicationOwnership)
                        return .failed(primary: primary, rollbackFailure: nil)
                    }
                }
            } catch let error as DatabaseError {
                if retainTerminalState,
                   transactionState?.heldCatalogUncertaintyToken == nil {
                    completeTransactionFinalization(
                        reservationId,
                        state: .finalizationFailed,
                        failure: .database(error)
                    )
                }
                return .failed(primary: error, rollbackFailure: nil)
            } catch {
                let primary = DatabaseError.transactionCommit(lifecycleFailureMessage(error))
                if retainTerminalState,
                   transactionState?.heldCatalogUncertaintyToken == nil {
                    completeTransactionFinalization(
                        reservationId,
                        state: .finalizationFailed,
                        failure: .database(primary)
                    )
                }
                return .failed(
                    primary: primary,
                    rollbackFailure: nil
                )
            }
        }

        /// Performs definitive native ROLLBACK cleanup and terminalizes the reservation.
        func rollbackTransaction(
            _ reservationId: TransactionReservationId,
            rollback: PreparedQuerySnapshot,
            retainTerminalState: Bool = false,
            originalError: TransactionRollbackOnlyReason? = nil,
            successFailure: TransactionManualFinalizerFailure? = nil
        ) async -> DatabaseError? {
            guard transactionState?.id == reservationId,
                  outerAdmissionState.lease == .transaction(reservationId) else {
                return .transactionRollback("Transaction reservation ended before rollback cleanup.")
            }

            lifecycleStateMachine.rollbackStarted()

            do {
                let statement = try prepareNativeStatement(rollback, policy: .lifecycle)
                _ = try await executePreparedStatement(
                    statement,
                    materializeRows: false,
                    cancellationPolicy: .definitive
                )
                let publicationOwnership = takeTransactionTerminalPublicationOwnership(
                    reservationId
                )
                if retainTerminalState {
                    completeTransactionFinalization(
                        reservationId,
                        state: .rolledBack,
                        failure: successFailure
                    )
                } else {
                    endTransactionReservation(reservationId)
                }
                await publishTransactionTerminalOwnership(publicationOwnership)
                return nil
            } catch {
                let rollbackError = DatabaseError.transactionRollback(lifecycleFailureMessage(error))
                enterFailClosed("Transaction rollback failed: \(lifecycleFailureMessage(error))")
                let publicationOwnership = takeTransactionTerminalPublicationOwnership(
                    reservationId,
                    invalidation: .database
                )
                if retainTerminalState {
                    let failure: TransactionManualFinalizerFailure
                    if let originalError {
                        failure = .rollback(
                            original: originalError,
                            rollbackError: rollbackError
                        )
                    } else {
                        failure = .database(rollbackError)
                    }
                    completeTransactionFinalization(
                        reservationId,
                        state: .finalizationFailed,
                        failure: failure
                    )
                } else {
                    endTransactionReservation(reservationId)
                }
                await publishTransactionTerminalOwnership(publicationOwnership)
                return rollbackError
            }
        }

        private func completeTransactionFinalization(
            _ reservationId: TransactionReservationId,
            state terminalState: TransactionReservationTerminalState,
            failure: TransactionManualFinalizerFailure?
        ) {
            guard var state = transactionState, state.id == reservationId else {
                return
            }
            guard state.heldCatalogUncertaintyToken == nil else {
                enterFailClosed(
                    "Retained terminal transaction state still owns catalog uncertainty."
                )
                return
            }
            state.completeFinalization(terminalState, failure: failure)
            transactionState = state
        }

        private func retainsManagedTransactionState(
            _ reservationId: TransactionReservationId
        ) -> Bool {
            transactionState?.id == reservationId
                && transactionState?.ownership == .managedClosure
        }

        /// Finalizes a public transaction handle, rolling back instead of committing fail-closed state.
        func commitManualTransaction(
            authority: ConnectionAuthority,
            _ reservationId: TransactionReservationId
        ) async throws {
            try ensureTransactionAuthority(authority, reservationId: reservationId)
            let lifecycle = try TransactionLifecycleSnapshots()
            let admission = try await beginManualTransactionFinalization(reservationId)
            let rollbackOnlyReason = admission.rollbackOnlyReason
            let retainTerminalState = admission.retainsTerminalState

            if let failClosedError = admission.failClosedError {
                let authoritativeReason = rollbackOnlyReason ?? .database(failClosedError)
                let failure = finalizerFailure(for: authoritativeReason)
                if let rollbackFailure = await rollbackTransaction(
                    reservationId,
                    rollback: lifecycle.rollback,
                    retainTerminalState: retainTerminalState,
                    originalError: authoritativeReason,
                    successFailure: failure
                ) {
                    throw TransactionRollbackError(
                        originalError: authoritativeReason.errorValue,
                        rollbackError: rollbackFailure
                    )
                }
                try failure.throwStored()
            }

            if let rollbackOnlyReason {
                let storedFailure = finalizerFailure(for: rollbackOnlyReason)

                if let rollbackFailure = await rollbackTransaction(
                    reservationId,
                    rollback: lifecycle.rollback,
                    retainTerminalState: retainTerminalState,
                    originalError: rollbackOnlyReason,
                    successFailure: storedFailure
                ) {
                    throw TransactionRollbackError(
                        originalError: rollbackOnlyReason.errorValue,
                        rollbackError: rollbackFailure
                    )
                }
                try storedFailure.throwStored()
            }

            switch await commitTransaction(
                reservationId,
                commit: lifecycle.commit,
                rollback: lifecycle.rollback,
                retainTerminalState: retainTerminalState
            ) {
            case .committed:
                return
            case .cancelledBeforeStart:
                let rollbackFailure = await rollbackTransaction(
                    reservationId,
                    rollback: lifecycle.rollback,
                    retainTerminalState: retainTerminalState,
                    originalError: .cancelled,
                    successFailure: .cancelled
                )
                if let rollbackFailure {
                    throw TransactionRollbackError(
                        originalError: CancellationError(),
                        rollbackError: rollbackFailure
                    )
                }
                throw CancellationError()
            case .failed(let primary, let rollbackFailure):
                if let rollbackFailure {
                    throw TransactionRollbackError(
                        originalError: primary,
                        rollbackError: rollbackFailure
                    )
                }
                throw primary
            }
        }

        /// Rolls back a public transaction handle and preserves fail-closed truth after cleanup.
        func rollbackManualTransaction(
            authority: ConnectionAuthority,
            _ reservationId: TransactionReservationId
        ) async throws {
            try ensureTransactionAuthority(authority, reservationId: reservationId)
            let lifecycle = try TransactionLifecycleSnapshots()
            let admission = try await beginManualTransactionFinalization(reservationId)
            let retainTerminalState = admission.retainsTerminalState

            if let failClosedError = admission.failClosedError {
                let authoritativeReason = admission.rollbackOnlyReason ?? .database(failClosedError)
                let failure = finalizerFailure(for: authoritativeReason)
                if let rollbackFailure = await rollbackTransaction(
                    reservationId,
                    rollback: lifecycle.rollback,
                    retainTerminalState: retainTerminalState,
                    originalError: authoritativeReason,
                    successFailure: failure
                ) {
                    throw TransactionRollbackError(
                        originalError: authoritativeReason.errorValue,
                        rollbackError: rollbackFailure
                    )
                }
                try failure.throwStored()
            }

            if let rollbackFailure = await rollbackTransaction(
                reservationId,
                rollback: lifecycle.rollback,
                retainTerminalState: retainTerminalState
            ) {
                throw rollbackFailure
            }
        }

        #if compiler(>=6.4)
        /// Rolls back an active transaction during asynchronous cleanup without throwing publicly.
        func rollbackManualTransactionIfNeeded(
            authority: ConnectionAuthority,
            _ reservationId: TransactionReservationId
        ) async {
            guard isPoolLeaseAdmissionAuthorized(authority),
                  let snapshot = transactionTerminalSnapshot(reservationId),
                  snapshot.state == .active else {
                return
            }

            do {
                try await rollbackManualTransaction(authority: authority, reservationId)
            } catch {
                // This API is intentionally nonthrowing. rollbackManualTransaction has
                // already entered the Connection's fail-closed state on native failure.
            }
        }
        #endif

        /// Admits manual finalization through normal or fail-closed teardown for the matching active reservation.
        private func beginManualTransactionFinalization(
            _ reservationId: TransactionReservationId
        ) async throws -> ManualFinalizationAdmission {
            do {
                let rollbackOnlyReason = try await beginTransactionFinalization(reservationId)
                return ManualFinalizationAdmission(
                    rollbackOnlyReason: rollbackOnlyReason,
                    retainsTerminalState: retainsManagedTransactionState(reservationId),
                    failClosedError: nil
                )
            } catch let error as DatabaseError {
                guard case .connectionUnusable = error,
                      isTransactionReservationLive(reservationId),
                      transactionTerminalSnapshot(reservationId)?.state == .active else {
                    throw error
                }

                let rollbackOnlyReason = try await beginFailClosedTransactionTeardown(reservationId)
                return ManualFinalizationAdmission(
                    rollbackOnlyReason: rollbackOnlyReason,
                    retainsTerminalState: retainsManagedTransactionState(reservationId),
                    failClosedError: error
                )
            }
        }

        /// Converts rollback-only truth into retained manual-finalizer error storage.
        private func finalizerFailure(
            for reason: TransactionRollbackOnlyReason
        ) -> TransactionManualFinalizerFailure {
            switch reason {
            case .database(let error):
                return .database(error)
            case .cancelled:
                return .cancelled
            }
        }

        /// Merges transaction impact or fail-closes conservatively if its reservation is lost.
        @discardableResult
        private func mergeTransactionObservation(
            _ reservationId: TransactionReservationId,
            invalidation: ObservationInvalidation
        ) -> Bool {
            guard invalidation != .none else {
                return true
            }
            guard var state = activeTransactionReservationState(reservationId) else {
                enterFailClosed("Transaction observation impact lost its active reservation.")
                return false
            }
            state.mergeObservationInvalidation(invalidation)
            transactionState = state
            return true
        }

        private func activeTransactionReservationState(
            _ reservationId: TransactionReservationId
        ) -> TransactionReservationState? {
            guard let state = transactionState,
                  state.id == reservationId,
                  outerAdmissionState.isTransactionLive(reservationId),
                  outerAdmissionState.lease == .transaction(reservationId) else {
                return nil
            }
            return state
        }

        private func accumulateTransactionMutation(
            _ reservationId: TransactionReservationId,
            candidate: ObservationRelationCandidate?
        ) async -> Bool {
            guard var state = activeTransactionReservationState(reservationId) else {
                enterFailClosed("Transaction mutation truth boundary lost its active reservation.")
                return false
            }

            guard let candidate,
                  !state.precisionIsGlobal,
                  let expectedEpoch = state.precisionCatalogEpochAtBegin,
                  candidate.expectedEpoch == expectedEpoch,
                  candidate.identity.epoch == expectedEpoch else {
                state.mergeObservationInvalidation(.database)
                transactionState = state
                return true
            }

            let isEpochCurrent = await database.observationCoordinator.validateCurrent(expectedEpoch)
            guard var currentState = activeTransactionReservationState(reservationId) else {
                enterFailClosed(
                    "Transaction mutation truth boundary lost its reservation during epoch validation."
                )
                return false
            }
            guard currentState.precisionCatalogEpochAtBegin == expectedEpoch,
                  !currentState.precisionIsGlobal,
                  isEpochCurrent else {
                currentState.mergeObservationInvalidation(.database)
                transactionState = currentState
                return true
            }

            let invalidation: ObservationInvalidation
            if let keyDomains = candidate.keyDomains {
                invalidation = .certifiedKeyDomains(candidate.identity, keyDomains)
            } else {
                invalidation = .certifiedRelation(candidate.identity)
            }
            currentState.mergeObservationInvalidation(invalidation)
            transactionState = currentState
            return true
        }

        private func takeTransactionTerminalPublicationOwnership(
            _ reservationId: TransactionReservationId,
            invalidation override: ObservationInvalidation? = nil
        ) -> TransactionTerminalPublicationOwnership {
            guard var state = transactionState, state.id == reservationId else {
                enterFailClosed(
                    "Transaction terminal publication lost its reservation owner."
                )
                return TransactionTerminalPublicationOwnership(
                    invalidation: override ?? .database,
                    uncertaintyToken: nil
                )
            }

            let ownership = state.takeTerminalPublicationOwnership()
            transactionState = state
            guard let override else {
                return ownership
            }
            return TransactionTerminalPublicationOwnership(
                invalidation: override,
                uncertaintyToken: ownership.uncertaintyToken
            )
        }

        /// Publishes one captured transaction invalidation after definitive finalization.
        private func publishTransactionObservation(
            _ invalidation: ObservationInvalidation
        ) async {
            switch invalidation {
            case .none:
                return
            case .database, .tables(_):
                await database.observationCoordinator.invalidate(.database)
            case .certifiedRelation(let identity):
                await database.observationCoordinator.publishOrdinaryMutation(
                    candidate: ObservationRelationCandidate(identity: identity)
                )
            case .certifiedKeyDomains(let identity, let keyDomains):
                await database.observationCoordinator.publishOrdinaryMutation(
                    candidate: ObservationRelationCandidate(
                        identity: identity,
                        keyDomains: keyDomains
                    )
                )
            }
        }

        private func publishTransactionTerminalOwnership(
            _ ownership: TransactionTerminalPublicationOwnership
        ) async {
            await publishTransactionObservation(ownership.invalidation)
            await finishCatalogUncertainty(ownership.uncertaintyToken)
        }

        private func beginsPreservingConnectionContext(
            _ preparationTrace: SQLPreparationTrace
        ) -> Bool {
            guard case .complete(let semantics) = preparationTrace else {
                return false
            }
            return semantics.connectionContext == .preserving
        }

        private func beginCatalogUncertaintyIfNeeded(
            _ preparationTrace: SQLPreparationTrace
        ) async -> ObservationCatalogUncertaintyToken? {
            guard !beginsPreservingConnectionContext(preparationTrace) else {
                return nil
            }

            catalogProofEligibility = .tainted
            return await database.observationCoordinator.enterCatalogUncertainty()
        }

        private func finishCatalogUncertainty(
            _ token: ObservationCatalogUncertaintyToken?
        ) async {
            guard let token else {
                return
            }
            let didRelease = await database.observationCoordinator.releaseCatalogUncertainty(token)
            if !didRelease {
                enterFailClosed(
                    "Connection failed to release its exact catalog uncertainty token."
                )
            }
        }

        private func executeUserSnapshotWithCatalogUncertainty(
            _ snapshot: PreparedQuerySnapshot,
            materializeRows: Bool,
            observationPublicationPolicy: NativeObservationPublicationPolicy
        ) async throws -> QueryResult {
            var publicationPolicy = observationPublicationPolicy
            if case .ordinary(_) = observationPublicationPolicy {
                publicationPolicy = .ordinary(
                    await ordinaryMutationRelationCandidate(for: snapshot)
                )
            }
            let uncertaintyToken = await beginCatalogUncertaintyIfNeeded(
                snapshot.preparationTrace
            )
            do {
                let result = try await executeUserSnapshot(
                    snapshot,
                    materializeRows: materializeRows,
                    observationPublicationPolicy: publicationPolicy
                )
                await finishCatalogUncertainty(uncertaintyToken)
                return result
            } catch {
                await finishCatalogUncertainty(uncertaintyToken)
                throw error
            }
        }

        private func executeUserSnapshot(
            _ snapshot: PreparedQuerySnapshot,
            materializeRows: Bool,
            observationPublicationPolicy: NativeObservationPublicationPolicy = .none
        ) async throws -> QueryResult {
            do {
                try Task.checkCancellation()
                let statement = try prepareNativeStatement(snapshot, policy: .user)
                return try await executePreparedStatement(
                    statement,
                    materializeRows: materializeRows,
                    cancellationPolicy: .cooperative,
                    observationPublicationPolicy: observationPublicationPolicy
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as NativeDuckDBError {
                throw mapNativeError(error)
            }
        }

        private func prepareNativeStatement(
            _ snapshot: PreparedQuerySnapshot,
            policy: NativeStatementPolicy
        ) throws -> NativePreparedStatement {
            let statement = try prepareNativeStatement(sql: snapshot.sql, policy: policy)

            for (offset, binding) in snapshot.bindings.enumerated() {
                try statement.bind(binding, at: offset + 1)
            }

            return statement
        }

        private func prepareNativeStatement(
            sql: String,
            policy: NativeStatementPolicy
        ) throws -> NativePreparedStatement {
            let statement = try nativeConnection.prepare(sql)

            switch policy {
            case .user:
                guard !statement.isTransactionStatement else {
                    throw DatabaseError.transactionControlNotAllowed
                }
            case .lifecycle:
                guard statement.isTransactionStatement else {
                    throw DatabaseError.invalidResult(
                        "Internal transaction lifecycle statement was not classified as a DuckDB transaction statement."
                    )
                }
            case .internalMetadataRead:
                guard !statement.isTransactionStatement else {
                    enterFailClosed(
                        "Internal metadata SELECT was classified as a transaction-control statement."
                    )
                    throw DatabaseError.invalidResult(
                        "Internal metadata SELECT was classified as a transaction-control statement."
                    )
                }
                guard statement.isReadOnly else {
                    enterFailClosed("Internal metadata SELECT was not classified as read-only.")
                    throw DatabaseError.invalidResult(
                        "Internal metadata SELECT was not classified as read-only."
                    )
                }
            }

            return statement
        }

        private func executePreparedStatement(
            _ statement: NativePreparedStatement,
            materializeRows: Bool,
            cancellationPolicy: NativeCancellationPolicy,
            beforePending: () -> Void = {},
            requireReadOnlyResult: Bool = false,
            failClosedOnReadOnlyResultViolation: Bool = false,
            observationPublicationPolicy: NativeObservationPublicationPolicy = .none,
            observationExecutionSubscriptionID: ObservationSubscriptionID? = nil
        ) async throws -> QueryResult {
            if cancellationPolicy == .cooperative {
                try Task.checkCancellation()
            }

            beforePending()
            var pendingAttempted = false
            var successfulResultReadOnly: Bool?
            var didPublish = false

            do {
                pendingAttempted = true
                let pending = try statement.pending()

                executionLoop: while true {
                    if cancellationPolicy == .cooperative {
                        try interruptAndThrowIfCancelled()
                    }

                    let state: NativePendingState
                    do {
                        state = try pending.executeTask()
                    } catch {
                        if cancellationPolicy == .cooperative, Task.isCancelled {
                            nativeConnection.interrupt()
                            throw CancellationError()
                        }
                        throw error
                    }

                    switch state {
                    case .ready:
                        break executionLoop
                    case .notReady:
                        await Task.yield()
                    }
                }

                if cancellationPolicy == .cooperative {
                    try interruptAndThrowIfCancelled()
                }
                let result = try pending.execute()
                successfulResultReadOnly = result.isReadOnly
                if let observationExecutionSubscriptionID {
                    await database.observationCoordinator.recordObservationExecutionForTesting(
                        subscriptionID: observationExecutionSubscriptionID
                    )
                }
                if successfulResultReadOnly == false {
                    switch observationPublicationPolicy {
                    case .none:
                        break
                    case .ordinary(let candidate):
                        guard !didPublish else { break }
                        didPublish = true
                        await database.observationCoordinator.publishOrdinaryMutation(
                            candidate: candidate
                        )
                    case .transaction(let reservationId, let candidate):
                        let didAccumulate = await accumulateTransactionMutation(
                            reservationId,
                            candidate: candidate
                        )
                        if !didAccumulate {
                            await database.observationCoordinator.invalidate(.database)
                        }
                    }
                }
                if requireReadOnlyResult, !result.isReadOnly {
                    if failClosedOnReadOnlyResultViolation {
                        enterFailClosed("Internal metadata SELECT returned a non-read-only native result.")
                    }
                    throw DatabaseError.invalidResult(
                        "Observation query returned a successful non-read-only native result."
                    )
                }
                if cancellationPolicy == .cooperative {
                    try Task.checkCancellation()
                }

                guard materializeRows else {
                    return QueryResult(columns: [], resultColumns: [], rows: [], rowsChanged: result.rowsChanged)
                }

                let resultColumns = try result.resultColumns()
                let columns = resultColumns.map(\.name)
                var rows: [ResultRow] = []

                while true {
                    if cancellationPolicy == .cooperative {
                        try Task.checkCancellation()
                    }
                    guard let chunkRows = try result.materializeNextChunk(resultColumns: resultColumns) else {
                        break
                    }
                    rows.append(contentsOf: chunkRows)
                    await Task.yield()
                }

                if cancellationPolicy == .cooperative {
                    try Task.checkCancellation()
                }
                return QueryResult(
                    columns: columns,
                    resultColumns: resultColumns,
                    rows: rows,
                    rowsChanged: result.rowsChanged
                )
            } catch {
                if pendingAttempted,
                   successfulResultReadOnly == nil {
                    switch observationPublicationPolicy {
                    case .none:
                        break
                    case .ordinary(_):
                        guard !didPublish else { break }
                        didPublish = true
                        await database.observationCoordinator.publishOrdinaryMutation(
                            candidate: nil
                        )
                    case .transaction(let reservationId, _):
                        if !mergeTransactionObservation(
                            reservationId,
                            invalidation: .database
                        ) {
                            await database.observationCoordinator.invalidate(.database)
                        }
                    }
                }
                throw error
            }
        }

        /// Executes one observation refresh in an isolated native READ ONLY transaction.
        func refreshObservation(
            authority: ConnectionAuthority,
            subscriptionID: ObservationSubscriptionID? = nil,
            _ snapshot: PreparedQuerySnapshot
        ) async throws -> ObservationRefresh {
            try Task.checkCancellation()
            try await acquireOrdinaryLease(authority: authority)
            defer { releaseOrdinaryLease() }

            let relationCandidate = await observationRelationCandidate(for: snapshot)

            let lifecycle = try ObservationLifecycleSnapshots()
            do {
                let begin = try prepareNativeStatement(lifecycle.begin, policy: .lifecycle)
                _ = try await executePreparedStatement(
                    begin,
                    materializeRows: false,
                    cancellationPolicy: .definitive
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw DatabaseError.transactionBegin(lifecycleFailureMessage(error))
            }

            let uncertaintyToken = await beginCatalogUncertaintyIfNeeded(
                snapshot.preparationTrace
            )
            let refresh: ObservationRefresh
            do {
                let statement = try prepareNativeStatement(snapshot, policy: .user)
                guard statement.isReadOnly else {
                    throw DatabaseError.observationRequiresReadOnlyQuery
                }

                let result = try await executePreparedStatement(
                    statement,
                    materializeRows: true,
                    cancellationPolicy: .cooperative,
                    requireReadOnlyResult: true,
                    observationExecutionSubscriptionID: subscriptionID
                )
                try Task.checkCancellation()
                refresh = ObservationRefresh(
                    result: result,
                    relationCandidate: relationCandidate
                )
            } catch is CancellationError {
                do {
                    try await rollbackObservation(
                        lifecycle.rollback,
                        originalError: CancellationError()
                    )
                } catch {
                    if let uncertaintyToken {
                        retainedFailClosedCatalogUncertaintyTokens.insert(uncertaintyToken)
                    }
                    throw error
                }
                await finishCatalogUncertainty(uncertaintyToken)
                throw CancellationError()
            } catch {
                let primary = mapObservationError(error)
                do {
                    try await rollbackObservation(
                        lifecycle.rollback,
                        originalError: primary
                    )
                } catch {
                    if let uncertaintyToken {
                        retainedFailClosedCatalogUncertaintyTokens.insert(uncertaintyToken)
                    }
                    throw error
                }
                await finishCatalogUncertainty(uncertaintyToken)
                throw primary
            }

            do {
                let commit = try prepareNativeStatement(lifecycle.commit, policy: .lifecycle)
                _ = try await executePreparedStatement(
                    commit,
                    materializeRows: false,
                    cancellationPolicy: .definitive
                )
            } catch {
                let message = lifecycleFailureMessage(error)
                if let uncertaintyToken {
                    retainedFailClosedCatalogUncertaintyTokens.insert(uncertaintyToken)
                }
                enterFailClosed("Observation READ ONLY COMMIT failed: \(message)")
                throw DatabaseError.transactionCommit(message)
            }

            await finishCatalogUncertainty(uncertaintyToken)
            return refresh
        }

        private func rollbackObservation(
            _ snapshot: PreparedQuerySnapshot,
            originalError: any Error
        ) async throws {
            do {
                let rollback = try prepareNativeStatement(snapshot, policy: .lifecycle)
                _ = try await executePreparedStatement(
                    rollback,
                    materializeRows: false,
                    cancellationPolicy: .definitive
                )
            } catch {
                let rollbackError = DatabaseError.transactionRollback(lifecycleFailureMessage(error))
                enterFailClosed("Observation rollback failed: \(lifecycleFailureMessage(error))")
                throw TransactionRollbackError(
                    originalError: originalError,
                    rollbackError: rollbackError
                )
            }
        }

        private func mapObservationError(_ error: any Error) -> DatabaseError {
            if let error = error as? DatabaseError {
                return error
            }
            if let error = error as? NativeDuckDBError {
                return mapNativeError(error)
            }
            return .invalidResult(String(describing: error))
        }

        @discardableResult
        private func resumeTransactionOperationWaiters(
            _ operationIds: [TransactionOperationId],
            with reason: TransactionRollbackOnlyReason
        ) -> Bool {
            for operationId in operationIds {
                guard let continuation = transactionOperationWaiters.removeValue(forKey: operationId) else {
                    enterFailClosed("Transaction operation scheduler lost a rollback-only continuation.")
                    return false
                }
                resume(continuation, with: reason)
            }
            return true
        }

        private func resumeTransactionOperationWaitersAsEnded(
            _ operationIds: [TransactionOperationId]
        ) {
            for operationId in operationIds {
                guard let continuation = transactionOperationWaiters.removeValue(forKey: operationId) else {
                    enterFailClosed("Transaction operation scheduler lost a finalization continuation.")
                    continue
                }
                continuation.resume(throwing: DatabaseError.transactionEnded)
            }
        }

        private func resume(
            _ continuation: CheckedContinuation<Void, Error>,
            with reason: TransactionRollbackOnlyReason
        ) {
            switch reason {
            case .database(let error):
                continuation.resume(throwing: error)
            case .cancelled:
                continuation.resume(throwing: CancellationError())
            }
        }

        private func resumeTransactionDrainWaiter() {
            guard let waiter = transactionDrainWaiter else {
                return
            }
            transactionDrainWaiter = nil
            waiter.resume()
        }

        /// Ends one reservation, retaining any unexpected live token and fail-closing its Connection.
        func endTransactionReservation(_ reservationId: TransactionReservationId) {
            guard transactionState?.id == reservationId else {
                return
            }

            if var state = transactionState,
               let uncertaintyToken = state.takeCatalogUncertaintyToken() {
                transactionState = state
                retainedFailClosedCatalogUncertaintyTokens.insert(uncertaintyToken)
                enterFailClosed(
                    "Transaction reservation ended with a live catalog uncertainty token."
                )
                transactionState = state
            }

            let strandedOperationWaiters = transactionOperationWaiters.values
            transactionOperationWaiters.removeAll()
            for waiter in strandedOperationWaiters {
                waiter.resume(throwing: DatabaseError.transactionEnded)
            }

            transactionState = nil
            transactionDrainWaiter = nil
            outerAdmissionState.endTransaction(reservationId)

            if poolLeaseState.isClosing {
                resumePoolLeaseDrainWaiterIfQuiescent()
            } else if case .usable = usability {
                admitNextOuterWaiter()
            }
        }

        private func ensureUsable() throws {
            if case .unusable(let message) = usability {
                throw DatabaseError.connectionUnusable(message)
            }
        }

        func enterFailClosed(_ message: String) {
            if case .unusable = usability {
                return
            }

            usability = .unusable(message)

            let operationWaiters = transactionOperationWaiters.values
            transactionOperationWaiters.removeAll()
            for waiter in operationWaiters {
                waiter.resume(throwing: DatabaseError.connectionUnusable(message))
            }

            drainOuterWaitersForFailClosedConnection()
        }

        private func drainOuterWaitersForFailClosedConnection() {
            guard case .unusable(let message) = usability else {
                return
            }

            let queuedRequests = outerAdmissionState.drainQueuedRequests()
            for request in queuedRequests {
                outerWaiters.removeValue(forKey: request.waiterId)?.resume(
                    throwing: DatabaseError.connectionUnusable(message)
                )
            }

            let unexpectedWaiters = outerWaiters.values
            outerWaiters.removeAll()
            for waiter in unexpectedWaiters {
                waiter.resume(throwing: DatabaseError.connectionUnusable(message))
            }
        }

        private func interruptAndThrowIfCancelled() throws {
            guard Task.isCancelled else {
                return
            }

            nativeConnection.interrupt()
            throw CancellationError()
        }

        private func mapNativeAppenderError(_ error: NativeAppenderError) -> DatabaseError {
            switch error.stage {
            case .creation:
                return .appenderCreation(error.message)
            case .appendColumn(let column):
                return .appenderAppend(column: column, message: error.message)
            case .rowCompletion:
                return .appenderRowCompletion(error.message)
            case .finalization:
                return .appenderFinalization(error.message)
            case .cleanup:
                return .appenderCleanup(error.message)
            }
        }

        private func mapNativeError(_ error: NativeDuckDBError) -> DatabaseError {
            switch error.operation {
            case .databaseOpen:
                return .databaseOpen(error.message)
            case .connectionOpen:
                return .connectionOpen(error.message)
            case .preparation:
                return .preparation(error.message)
            case .binding:
                guard let index = error.parameterIndex else {
                    return .invalidResult("Native binding error omitted its parameter index: \(error.message)")
                }
                return .binding(index: index, message: error.message)
            case .pendingCreation, .execution:
                return .execution(error.message)
            case .unsupportedResultType:
                return .unsupportedResultType(error.message)
            case .invalidResult:
                return .invalidResult(error.message)
            }
        }

        private func lifecycleFailureMessage(_ error: any Error) -> String {
            if let nativeError = error as? NativeDuckDBError {
                return nativeError.message
            }

            if let databaseError = error as? DatabaseError {
                switch databaseError {
                case .databaseOpen(let message),
                     .connectionOpen(let message),
                     .preparation(let message),
                     .execution(let message),
                     .unsupportedBindingType(let message),
                     .unsupportedResultType(let message),
                     .invalidResult(let message),
                     .invalidQuery(let message),
                     .transactionBegin(let message),
                     .transactionCommit(let message),
                     .transactionRollback(let message),
                     .connectionUnusable(let message),
                     .invalidStatementTemplate(let message),
                     .statementUnusable(let message),
                     .appenderCreation(let message),
                     .appenderRowCompletion(let message),
                     .appenderFinalization(let message),
                     .appenderCleanup(let message),
                     .appenderTransactionAborted(let message),
                     .invalidPoolConfiguration(let message):
                    return message
                case .binding(_, let message):
                    return message
                case .transactionAlreadyActive:
                    return "A transaction is already active on this Connection."
                case .transactionScopeViolation:
                    return "Ordinary Connection execution is not allowed inside its active transaction body."
                case .transactionEnded:
                    return "The transaction reservation has ended."
                case .transactionControlNotAllowed:
                    return "User transaction-control execution is not allowed."
                case .observationRequiresReadOnlyQuery:
                    return "The observed query is not read-only."
                case .statementArgumentCount(let expected, let actual):
                    return "Reusable statement expected \(expected) dynamic arguments but received \(actual)."
                case .statementConnectionMismatch:
                    return "Reusable statement and transaction belong to different Connections."
                case .appenderScopeViolation:
                    return "Ordinary same-Connection execution is not allowed inside its active Appender body."
                case .appenderEnded:
                    return "The Appender scope has ended."
                case .appenderArgumentCount(let expected, let actual):
                    return "Appender expected \(expected) row values but received \(actual)."
                case .appenderAppend(_, let message):
                    return message
                case .poolConfigurationConflict(let existing, let requested):
                    return "Requested pool capacity \(requested) conflicts with the configured capacity of \(existing)."
                case .poolMinimumConfigurationConflict(let existing, let requested):
                    return "Requested pool minimum \(requested) conflicts with the configured minimum of \(existing)."
                case .poolClosed:
                    return "The Pool no longer accepts checkout because shutdown has started."
                case .poolReentrantCheckout:
                    return "The current task already owns an exact live lease from this Pool."
                case .poolShutdownFromLease:
                    return "Shutdown was requested from inside this Pool's exact live lease."
                case .poolLeaseExpired:
                    return "A pooled resource was used without its exact current Connection lease."
                case .connectionReleaseScopeViolation:
                    return "This Connection cannot be released from the current scope."
                case .poolTransactionNotFinalized:
                    return "A scoped Connection body returned while a flat transaction remained active."
                }
            }

            return String(describing: error)
        }

    }

}
