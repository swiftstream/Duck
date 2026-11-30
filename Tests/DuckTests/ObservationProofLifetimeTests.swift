@testable import Duck
import Foundation
import SQL
import Testing

private actor ProofLifetimeGate {
    private var reachedWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var hasReached = false

    func pause() async {
        hasReached = true
        let waiters = reachedWaiters
        reachedWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        await withCheckedContinuation { continuation in
            releaseContinuation = continuation
        }
    }

    func waitUntilReached() async {
        guard !hasReached else {
            return
        }
        await withCheckedContinuation { continuation in
            reachedWaiters.append(continuation)
        }
    }

    func resume() {
        let continuation = releaseContinuation
        releaseContinuation = nil
        continuation?.resume()
    }
}

private func installDatabasePublicationCapture(
    on coordinator: ObservationCoordinator
) async throws -> ObservationRegistration {
    await coordinator.installTestControl(ObservationRefreshTestControl())
    let registration = await coordinator.register(initial: .tables([]))
    guard await coordinator.armDatabasePublicationCaptureForTesting() else {
        await coordinator.unregister(registration.id)
        throw DatabaseError.invalidResult("Could not arm the deterministic database publication capture.")
    }
    return registration
}

private func databasePublicationMatchCount(
    on coordinator: ObservationCoordinator
) async -> Int? {
    await coordinator.takeDatabasePublicationCaptureForTesting()
}

@Suite("ObservationProofLifetimeTests")
struct ObservationProofLifetimeTests {
@Test("Catalog epoch uncertainty uses exact tokens and never publishes by itself")
func catalogEpochAndUncertaintyTokenLifetimes() async {
    let coordinator = ObservationCoordinator()
    let baseline = await coordinator.catalogProofStateForTesting
    #expect(baseline.currentEpoch.rawValue == 0)
    #expect(baseline.activeUncertaintyCount == 0)
    #expect(baseline.isEpochProofUsable)

    let captured = await coordinator.captureCleanCatalogEpoch()
    #expect(captured == baseline.currentEpoch)

    let control = ObservationRefreshTestControl()
    await coordinator.installTestControl(control)
    #expect(await coordinator.armDatabasePublicationCaptureForTesting())

    let token = await coordinator.enterCatalogUncertainty()
    let during = await coordinator.catalogProofStateForTesting
    #expect(during.currentEpoch.rawValue == baseline.currentEpoch.rawValue + 1)
    #expect(during.activeUncertaintyCount == 1)
    #expect(await coordinator.captureCleanCatalogEpoch() == nil)
    #expect(await coordinator.validateCurrent(token.enteredAt) == false)

    #expect(await coordinator.releaseCatalogUncertainty(token))
    let released = await coordinator.catalogProofStateForTesting
    #expect(released.currentEpoch == during.currentEpoch)
    #expect(released.activeUncertaintyCount == 0)
    #expect(await coordinator.captureCleanCatalogEpoch() == during.currentEpoch)
    #expect(await coordinator.validateCurrent(during.currentEpoch))
    #expect(await databasePublicationMatchCount(on: coordinator) == nil)

    await coordinator.invalidate(.database)
    #expect(await databasePublicationMatchCount(on: coordinator) == 0)
}

@Test("Foreign and repeated uncertainty releases cannot restore clean proof")
func uncertaintyTokenIdentityFailuresStayFailClosed() async {
    let coordinator = ObservationCoordinator()
    let token = await coordinator.enterCatalogUncertainty()
    let foreign = ObservationCatalogUncertaintyToken(enteredAt: token.enteredAt)

    #expect(await coordinator.releaseCatalogUncertainty(foreign) == false)
    var state = await coordinator.catalogProofStateForTesting
    #expect(state.activeUncertaintyCount == 1)
    #expect(!state.isEpochProofUsable)
    #expect(await coordinator.captureCleanCatalogEpoch() == nil)

    #expect(await coordinator.releaseCatalogUncertainty(token))
    #expect(await coordinator.releaseCatalogUncertainty(token) == false)
    state = await coordinator.catalogProofStateForTesting
    #expect(state.activeUncertaintyCount == 0)
    #expect(!state.isEpochProofUsable)
    #expect(await coordinator.captureCleanCatalogEpoch() == nil)
}

@Test("Catalog epoch overflow fails closed without wrapping")
func catalogEpochOverflowDoesNotWrap() async {
    let coordinator = ObservationCoordinator()
    await coordinator.setCatalogEpochForTesting(ObservationCatalogEpoch(rawValue: .max))
    let token = await coordinator.enterCatalogUncertainty()
    var state = await coordinator.catalogProofStateForTesting
    #expect(state.currentEpoch.rawValue == .max)
    #expect(state.activeUncertaintyCount == 1)
    #expect(!state.isEpochProofUsable)
    #expect(await coordinator.captureCleanCatalogEpoch() == nil)

    #expect(await coordinator.releaseCatalogUncertainty(token))
    state = await coordinator.catalogProofStateForTesting
    #expect(state.currentEpoch.rawValue == .max)
    #expect(state.activeUncertaintyCount == 0)
    #expect(!state.isEpochProofUsable)
}

@Test("Unknown raw SQL taints a core while a preserving JOIN keeps a fresh core pristine")
func contextClassificationUsesOnlyTheSameRenderTrace() async throws {
    let database = try Database.Runtime()
    let rawConnection = try database.connect()
    let rawResult = try await rawConnection.query(SQL.raw("SELECT 1 AS proof_value"))
    #expect(rawResult.rows.first?["proof_value"] == .int32(1))
    #expect(await rawConnection.runtime.isCatalogCoreTaintedForTesting())

    let afterRaw = await database.observationCoordinator.catalogProofStateForTesting
    #expect(afterRaw.activeUncertaintyCount == 0)
    #expect(afterRaw.currentEpoch.rawValue == 1)

    _ = try await rawConnection.query(SQL.select(Fn.cast(Int32(2), .integer) => "value"))
    #expect(await rawConnection.runtime.isCatalogCoreTaintedForTesting())

    let setupConnection = try database.connect()
    let users = DB.Table("proof_lifetime_join_users")
    let profiles = DB.Table("proof_lifetime_join_profiles")
    try await setupConnection.execute(
        SQL.create.table[any: users].tableDefinitions(NewColumn("id", .integer))
    )
    try await setupConnection.execute(
        SQL.create.table[any: profiles].tableDefinitions(
            NewColumn("user_id", .integer)
        )
    )

    let joinConnection = try database.connect()
    let join = SQL.select(users.column("id"))
        .from(users)
        .join(.inner, profiles, on: users.column("id") == profiles.column("user_id"))
    let joinSnapshot = try PreparedQuerySnapshot(join)
    guard case .complete(let semantics) = joinSnapshot.preparationTrace else {
        Issue.record("Expected the canonical SQL-owned JOIN to carry complete context semantics.")
        return
    }
    #expect(semantics.connectionContext == .preserving)
    #expect(semantics.statement == .unavailable)

    let joinResult = try await joinConnection.query(join)
    #expect(joinResult.rows.isEmpty)
    #expect(await joinConnection.runtime.isCatalogCoreTaintedForTesting() == false)

    let statementConnection = try database.connect()
    _ = try await statementConnection.prepare(join)
    #expect(await statementConnection.runtime.isCatalogCoreTaintedForTesting() == false)
}

@Test("Unknown Statement template and QueryObservation refresh SQL are classified before prepare")
func statementAndObservationRefreshClassification() async throws {
    let database = try Database.Runtime()
    let statementConnection = try database.connect()
    let statement = try await statementConnection.prepare(SQL.raw("SELECT 7 AS value"))
    #expect(await statementConnection.runtime.isCatalogCoreTaintedForTesting())
    #expect(await database.observationCoordinator.catalogProofStateForTesting.activeUncertaintyCount == 0)
    #expect(try await statement.query().rows.first?["value"] == .int32(7))

    let refreshConnection = try database.connect()
    let snapshot = try PreparedQuerySnapshot(SQL.raw("SELECT 42 AS value"))
    let refresh = try await refreshConnection.runtime.refreshObservation(
        authority: refreshConnection.authority,
        snapshot
    )
    #expect(refresh.result.rows.first?["value"] == .int32(42))
    #expect(await refreshConnection.runtime.isCatalogCoreTaintedForTesting())
    #expect(await database.observationCoordinator.catalogProofStateForTesting.activeUncertaintyCount == 0)
    _ = try await refreshConnection.query(SQL.select(Fn.cast(Int32(1), .integer) => "value"))
}

@Test("Ordinary uncertainty remains active through global publication")
func ordinaryUncertaintyCoversPublicationBoundary() async throws {
    let database = try Database.Runtime()
    let connection = try database.connect()
    let coordinator = database.observationCoordinator
    let registration = try await installDatabasePublicationCapture(on: coordinator)
    let gate = ProofLifetimeGate()
    await coordinator.installInvalidationTestHookForTesting { invalidation in
        guard invalidation == .database else {
            return
        }
        await gate.pause()
    }

    let operation = Task {
        try await connection.execute(SQL.raw("CREATE TABLE proof_lifetime_ordinary (id INTEGER)"))
    }
    await gate.waitUntilReached()
    let publishing = await coordinator.catalogProofStateForTesting
    #expect(publishing.activeUncertaintyCount == 1)
    #expect(await connection.runtime.isCatalogCoreTaintedForTesting())

    await gate.resume()
    _ = try await operation.value
    #expect(await databasePublicationMatchCount(on: coordinator) == 1)
    #expect(await coordinator.catalogProofStateForTesting.activeUncertaintyCount == 0)
    await coordinator.unregister(registration.id)
}

@Test("A healthy tainted pooled core retires before its queued replacement")
func taintedPoolCoreRetiresBeforeQueuedCheckout() async throws {
    let witness = NativeConnectionLifecycleWitness()
    let database = try Database.Runtime(
        identifier: .memory(),
        nativeConnectionLifecycleWitness: witness
    )
    let pool = try database.pool(maximumConnections: 1)
    let first = try await pool.connectManual()
    let firstId = first.id
    let result = try await first.query(SQL.raw("SELECT 1 AS value"))
    #expect(result.rows.first?["value"] == .int32(1))
    #expect(await first.runtime.isCatalogCoreTaintedForTesting())

    let queuedReplacement = Task {
        try await pool.connectManual()
    }
    await pool.waitForQueuedCheckoutWaiter()
    try await first.release()

    let replacement = try await queuedReplacement.value
    #expect(replacement.id != firstId)
    #expect(await replacement.runtime.isCatalogCoreTaintedForTesting() == false)
    let disconnectsBeforeReplacementWasDelivered = witness.snapshot().filter {
        if case .disconnected = $0 { true } else { false }
    }
    #expect(disconnectsBeforeReplacementWasDelivered.count == 1)

    try await replacement.release()
    try await pool.shutdown()
}

@Test("Queued transaction captures the then-current clean epoch only after admission")
func queuedTransactionCapturesEpochAfterAdmission() async throws {
    let database = try Database.Runtime()
    let connection = try database.connect()
    try await connection.runtime.acquireOrdinaryLease(authority: connection.authority)

    let beginGate = ProofLifetimeGate()
    await connection.runtime.installTransactionBeginTestHookForTesting { _ in
        await beginGate.pause()
    }
    let rollback = try PreparedQuerySnapshot(SQL.rollback)
    let begin = try PreparedQuerySnapshot(SQL.begin)
    let queuedReservation = Task {
        try await connection.runtime.acquireTransactionReservation(
            authority: connection.authority,
            ownership: .manualHandle
        )
    }
    await connection.runtime.waitForQueuedTransactionReservationCountForTesting(1)
    let reservationId = try #require(
        await connection.runtime.queuedTransactionReservationIdsForTesting.first
    )
    let queuedState = try #require(
        await connection.runtime.transactionCatalogProofStateForTesting(reservationId)
    )
    #expect(queuedState.catalogEpochAtBegin == nil)
    #expect(queuedState.isGlobal)

    let epochAdvance = await database.observationCoordinator.enterCatalogUncertainty()
    #expect(await database.observationCoordinator.releaseCatalogUncertainty(epochAdvance))
    let thenCurrentEpoch = try #require(
        await database.observationCoordinator.captureCleanCatalogEpoch()
    )

    await connection.runtime.releaseOrdinaryLease()
    let acquiredReservationId = try await queuedReservation.value
    #expect(acquiredReservationId == reservationId)

    let beginTask = Task {
        await connection.runtime.beginTransaction(
            acquiredReservationId,
            begin: begin,
            rollback: rollback
        )
    }
    await beginGate.waitUntilReached()
    let captured = try #require(
        await connection.runtime.transactionCatalogProofStateForTesting(reservationId)
    )
    #expect(captured.catalogEpochAtBegin == thenCurrentEpoch)
    #expect(!captured.isGlobal)
    await beginGate.resume()

    guard case .started = await beginTask.value else {
        Issue.record("Expected native BEGIN to start after catalog capture.")
        return
    }
    _ = try await connection.runtime.beginTransactionFinalization(reservationId)
    #expect(await connection.runtime.rollbackTransaction(reservationId, rollback: rollback) == nil)
}

@Test("Tainted core transaction starts global and holds one token through COMMIT publication")
func transactionHoldsOneUncertaintyThroughCommitPublication() async throws {
    let database = try Database.Runtime()
    let connection = try database.connect()
    _ = try await connection.query(SQL.raw("SELECT 1"))

    let transaction = try await connection.transaction()
    let reservationId = transaction.reservationId
    var proof = try #require(
        await connection.runtime.transactionCatalogProofStateForTesting(reservationId)
    )
    #expect(proof.catalogEpochAtBegin == nil)
    #expect(proof.isGlobal)

    try await transaction.execute(SQL.raw("CREATE TABLE proof_lifetime_tx_commit_a (id INTEGER)"))
    proof = try #require(
        await connection.runtime.transactionCatalogProofStateForTesting(reservationId)
    )
    #expect(proof.holdsUncertaintyToken)
    #expect(proof.isGlobal)
    #expect(await database.observationCoordinator.catalogProofStateForTesting.activeUncertaintyCount == 1)

    try await transaction.execute(SQL.raw("CREATE TABLE proof_lifetime_tx_commit_b (id INTEGER)"))
    #expect(await database.observationCoordinator.catalogProofStateForTesting.activeUncertaintyCount == 1)

    let coordinator = database.observationCoordinator
    let registration = try await installDatabasePublicationCapture(on: coordinator)
    let gate = ProofLifetimeGate()
    await coordinator.installInvalidationTestHookForTesting { invalidation in
        guard invalidation == .database else {
            return
        }
        await gate.pause()
    }
    let commit = Task { try await transaction.commit() }
    await gate.waitUntilReached()
    #expect(await coordinator.catalogProofStateForTesting.activeUncertaintyCount == 1)
    await gate.resume()
    try await commit.value

    #expect(await databasePublicationMatchCount(on: coordinator) == 1)
    #expect(await coordinator.catalogProofStateForTesting.activeUncertaintyCount == 0)
    #expect(await connection.runtime.isTransactionReservationLive(reservationId) == false)
    await coordinator.unregister(registration.id)
}

@Test("ROLLBACK keeps transaction uncertainty through its global publication")
func transactionUncertaintyCoversRollbackPublication() async throws {
    let database = try Database.Runtime()
    let connection = try database.connect()
    let transaction = try await connection.transaction()
    let reservationId = transaction.reservationId
    try await transaction.execute(SQL.raw("CREATE TABLE proof_lifetime_tx_rollback (id INTEGER)"))

    let coordinator = database.observationCoordinator
    let registration = try await installDatabasePublicationCapture(on: coordinator)
    let gate = ProofLifetimeGate()
    await coordinator.installInvalidationTestHookForTesting { invalidation in
        guard invalidation == .database else {
            return
        }
        await gate.pause()
    }
    let rollback = Task { try await transaction.rollback() }
    await gate.waitUntilReached()
    #expect(await coordinator.catalogProofStateForTesting.activeUncertaintyCount == 1)
    await gate.resume()
    try await rollback.value

    #expect(await databasePublicationMatchCount(on: coordinator) == 1)
    #expect(await coordinator.catalogProofStateForTesting.activeUncertaintyCount == 0)
    #expect(await connection.runtime.isTransactionReservationLive(reservationId) == false)
    await coordinator.unregister(registration.id)
}

@Test("COMMIT rollback cleanup remains the sole terminal token owner")
func commitRollbackCleanupOwnsTerminalUncertainty() async throws {
    let database = try Database.Runtime()
    let connection = try database.connect()
    let transaction = try await connection.transaction()
    let reservationId = transaction.reservationId
    try await transaction.execute(SQL.raw("CREATE TABLE proof_lifetime_tx_cleanup (id INTEGER)"))
    _ = try await connection.runtime.beginTransactionFinalization(reservationId)

    let invalidCommit = try PreparedQuerySnapshot(
        SQL.select(Fn.cast(Int32(1), .integer) => "value")
    )
    let rollback = try PreparedQuerySnapshot(SQL.rollback)
    let coordinator = database.observationCoordinator
    let registration = try await installDatabasePublicationCapture(on: coordinator)
    let gate = ProofLifetimeGate()
    await coordinator.installInvalidationTestHookForTesting { invalidation in
        guard invalidation == .database else {
            return
        }
        await gate.pause()
    }

    let commit = Task {
        await connection.runtime.commitTransaction(
            reservationId,
            commit: invalidCommit,
            rollback: rollback,
            retainTerminalState: true
        )
    }
    await gate.waitUntilReached()
    #expect(await coordinator.catalogProofStateForTesting.activeUncertaintyCount == 1)
    await gate.resume()
    guard case .failed(let primary, let rollbackFailure) = await commit.value else {
        Issue.record("Expected COMMIT setup failure followed by rollback cleanup.")
        return
    }
    #expect(rollbackFailure == nil)
    guard case .transactionCommit = primary else {
        Issue.record("Expected transactionCommit after rollback cleanup, got \(primary).")
        return
    }

    let terminalState = try #require(
        await connection.runtime.transactionCatalogProofStateForTesting(reservationId)
    )
    #expect(terminalState.terminalState == .rolledBack)
    #expect(!terminalState.holdsUncertaintyToken)
    #expect(await databasePublicationMatchCount(on: coordinator) == 1)
    #expect(await coordinator.catalogProofStateForTesting.activeUncertaintyCount == 0)
    await connection.runtime.endTransactionReservation(reservationId)
    await coordinator.unregister(registration.id)
}

@Test("ROLLBACK failure publishes database truth before releasing held uncertainty")
func rollbackFailureTransfersAndReleasesTerminalUncertainty() async throws {
    let database = try Database.Runtime()
    let connection = try database.connect()
    let transaction = try await connection.transaction()
    let reservationId = transaction.reservationId
    try await transaction.execute(SQL.raw("CREATE TABLE proof_lifetime_tx_rollback_failure (id INTEGER)"))
    _ = try await connection.runtime.beginTransactionFinalization(reservationId)

    let invalidRollback = try PreparedQuerySnapshot(
        SQL.select(Fn.cast(Int32(1), .integer) => "value")
    )
    let coordinator = database.observationCoordinator
    let registration = try await installDatabasePublicationCapture(on: coordinator)
    let gate = ProofLifetimeGate()
    await coordinator.installInvalidationTestHookForTesting { invalidation in
        guard invalidation == .database else {
            return
        }
        await gate.pause()
    }
    let rollback = Task {
        await connection.runtime.rollbackTransaction(
            reservationId,
            rollback: invalidRollback,
            retainTerminalState: true
        )
    }
    await gate.waitUntilReached()
    #expect(await coordinator.catalogProofStateForTesting.activeUncertaintyCount == 1)
    await gate.resume()
    #expect(await rollback.value != nil)

    let terminalState = try #require(
        await connection.runtime.transactionCatalogProofStateForTesting(reservationId)
    )
    #expect(terminalState.terminalState == .finalizationFailed)
    #expect(!terminalState.holdsUncertaintyToken)
    #expect(await databasePublicationMatchCount(on: coordinator) == 1)
    #expect(await coordinator.catalogProofStateForTesting.activeUncertaintyCount == 0)
    await connection.runtime.endTransactionReservation(reservationId)
    await coordinator.unregister(registration.id)
}

@Test("Scheduled ambiguous COMMIT fail-close transfers the transaction token")
func ambiguousCommitTransfersTerminalUncertainty() async throws {
    let database = try Database.Runtime()
    let connection = try database.connect()
    let transaction = try await connection.transaction()
    let reservationId = transaction.reservationId
    try await transaction.execute(SQL.raw("CREATE TABLE proof_lifetime_tx_ambiguous (id INTEGER)"))

    let rollback = try PreparedQuerySnapshot(SQL.rollback)
    let commit = try PreparedQuerySnapshot(SQL.commit)
    try await connection.runtime.executeLifecycleStatementForTesting(rollback)
    _ = try await connection.runtime.beginTransactionFinalization(reservationId)

    let coordinator = database.observationCoordinator
    let registration = try await installDatabasePublicationCapture(on: coordinator)
    let gate = ProofLifetimeGate()
    await coordinator.installInvalidationTestHookForTesting { invalidation in
        guard invalidation == .database else {
            return
        }
        await gate.pause()
    }
    let commitTask = Task {
        await connection.runtime.commitTransaction(
            reservationId,
            commit: commit,
            rollback: rollback,
            retainTerminalState: true
        )
    }
    await gate.waitUntilReached()
    #expect(await coordinator.catalogProofStateForTesting.activeUncertaintyCount == 1)
    await gate.resume()
    guard case .failed(_, let rollbackFailure) = await commitTask.value else {
        Issue.record("Expected scheduled COMMIT to fail after the native transaction was rolled back.")
        return
    }
    #expect(rollbackFailure == nil)

    let terminalState = try #require(
        await connection.runtime.transactionCatalogProofStateForTesting(reservationId)
    )
    #expect(terminalState.terminalState == .finalizationFailed)
    #expect(!terminalState.holdsUncertaintyToken)
    #expect(await databasePublicationMatchCount(on: coordinator) == 1)
    #expect(await coordinator.catalogProofStateForTesting.activeUncertaintyCount == 0)
    await connection.runtime.endTransactionReservation(reservationId)
    await coordinator.unregister(registration.id)
}

@Test("Managed retained terminal state owns no token after publication")
func managedRetainedTerminalStateHasNoUncertaintyOwner() async throws {
    let database = try Database.Runtime()
    let connection = try database.connect()
    var reservationId: TransactionReservationId?

    try await connection.transaction { transaction in
        reservationId = transaction.reservationId
        try await transaction.execute(SQL.raw("CREATE TABLE proof_lifetime_tx_retained (id INTEGER)"))
        try await transaction.commit()

        let terminalState = try #require(
            await connection.runtime.transactionCatalogProofStateForTesting(
                transaction.reservationId
            )
        )
        #expect(terminalState.terminalState == .committed)
        #expect(!terminalState.holdsUncertaintyToken)
        #expect(await database.observationCoordinator.catalogProofStateForTesting.activeUncertaintyCount == 0)
    }

    let retainedId = try #require(reservationId)
    #expect(await connection.runtime.isTransactionReservationLive(retainedId) == false)
    #expect(await database.observationCoordinator.catalogProofStateForTesting.activeUncertaintyCount == 0)
}

@Test("Ending a reservation cannot silently discard its live uncertainty token")
func endingReservationRetainsUncertaintyAndFailsClosed() async throws {
    let database = try Database.Runtime()
    let connection = try database.connect()
    let transaction = try await connection.transaction()
    let reservationId = transaction.reservationId
    try await transaction.execute(SQL.raw("CREATE TABLE proof_lifetime_tx_end_guard (id INTEGER)"))
    #expect(await database.observationCoordinator.catalogProofStateForTesting.activeUncertaintyCount == 1)

    await connection.runtime.endTransactionReservation(reservationId)
    #expect(await connection.runtime.isTransactionReservationLive(reservationId) == false)
    #expect(await connection.runtime.retainedFailClosedCatalogUncertaintyTokenCountForTesting() == 1)
    #expect(await database.observationCoordinator.catalogProofStateForTesting.activeUncertaintyCount == 1)
    #expect(await database.observationCoordinator.captureCleanCatalogEpoch() == nil)
}

@Test("Appender remains a separate structured route and does not taint its core")
func appenderDoesNotEnterCatalogUncertainty() async throws {
    let database = try Database.Runtime()
    let setup = try database.connect()
    let table = DB.Table("proof_lifetime_appender")
    try await setup.execute(
        SQL.create.table[any: table].tableDefinitions(NewColumn("value", .integer))
    )

    let connection = try database.connect()
    let before = await database.observationCoordinator.catalogProofStateForTesting
    try await connection.appender(to: table) { appender in
        try await appender.append(Int32(1))
    }
    #expect(await connection.runtime.isCatalogCoreTaintedForTesting() == false)
    let after = await database.observationCoordinator.catalogProofStateForTesting
    #expect(after.currentEpoch == before.currentEpoch)
    #expect(after.activeUncertaintyCount == 0)
}

@Test("Prepare failures release ordinary, Statement-template, and refresh uncertainty")
func prepareFailuresReleaseLocalCatalogUncertainty() async throws {
    let database = try Database.Runtime()
    let coordinator = database.observationCoordinator
    let registration = try await installDatabasePublicationCapture(on: coordinator)

    let ordinaryConnection = try database.connect()
    do {
        _ = try await ordinaryConnection.execute(SQL.raw("SELECT FROM"))
        Issue.record("Expected malformed raw SQL to fail during native prepare.")
    } catch let error as DatabaseError {
        guard case .preparation = error else {
            Issue.record("Expected preparation failure, got \(error).")
            return
        }
    }
    #expect(await ordinaryConnection.runtime.isCatalogCoreTaintedForTesting())
    #expect(await coordinator.catalogProofStateForTesting.activeUncertaintyCount == 0)

    let statementConnection = try database.connect()
    do {
        _ = try await statementConnection.prepare(SQL.raw("SELECT FROM"))
        Issue.record("Expected malformed Statement template SQL to fail during native prepare.")
    } catch let error as DatabaseError {
        guard case .preparation = error else {
            Issue.record("Expected Statement preparation failure, got \(error).")
            return
        }
    }
    #expect(await statementConnection.runtime.isCatalogCoreTaintedForTesting())
    #expect(await coordinator.catalogProofStateForTesting.activeUncertaintyCount == 0)

    let refreshConnection = try database.connect()
    let snapshot = try PreparedQuerySnapshot(SQL.raw("SELECT FROM"))
    do {
        _ = try await refreshConnection.runtime.refreshObservation(
            authority: refreshConnection.authority,
            snapshot
        )
        Issue.record("Expected malformed refresh SQL to fail and roll back its READ ONLY transaction.")
    } catch let error as DatabaseError {
        guard case .preparation = error else {
            Issue.record("Expected refresh preparation failure, got \(error).")
            return
        }
    }
    #expect(await refreshConnection.runtime.isCatalogCoreTaintedForTesting())
    #expect(await coordinator.catalogProofStateForTesting.activeUncertaintyCount == 0)
    #expect(await databasePublicationMatchCount(on: coordinator) == nil)
    await coordinator.unregister(registration.id)
}
}
