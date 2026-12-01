import Foundation
import SQL

struct ConnectionId: Hashable, Sendable {
    let rawValue: UUID

    init() {
        rawValue = UUID()
    }
}

struct TransactionReservationId: Hashable, Sendable {
    let rawValue: UUID

    init() {
        rawValue = UUID()
    }
}

struct TransactionOperationId: Hashable, Sendable {
    let rawValue: UUID

    init() {
        rawValue = UUID()
    }
}

struct TransactionOperationToken: Hashable, Sendable {
    let reservationId: TransactionReservationId
    let operationId: TransactionOperationId
}

struct OuterAdmissionWaiterId: Hashable, Sendable {
    let rawValue: UUID

    init() {
        rawValue = UUID()
    }
}

struct TransactionBodyScope: Sendable {
    /// Exact Connection handle authority whose body is active.
    let connectionAuthority: ConnectionAuthority
    /// Transaction reservation active for that handle.
    let reservationId: TransactionReservationId
}

enum TransactionBodyContext {
    @TaskLocal static var scopes: [TransactionBodyScope] = []
}

/// Identifies whether a reservation is retained by a managed body or a flat handle.
enum TransactionOwnershipMode: Equatable, Sendable {
    case managedClosure
    case manualHandle
}

enum TransactionRollbackOnlyReason: Equatable, Sendable {
    case database(DatabaseError)
    case cancelled

    func throwStoredReason() throws -> Never {
        switch self {
        case .database(let error):
            throw error
        case .cancelled:
            throw CancellationError()
        }
    }

    var errorValue: any Error {
        switch self {
        case .database(let error):
            return error
        case .cancelled:
            return CancellationError()
        }
    }
}

/// Closed Sendable storage for a manual finalizer failure that must retain dynamic error identity.
enum TransactionManualFinalizerFailure: Equatable, Sendable {
    case database(DatabaseError)
    case cancelled
    case rollback(
        original: TransactionRollbackOnlyReason,
        rollbackError: DatabaseError
    )

    /// Reconstructs the authoritative dynamic error represented by this stored failure.
    var errorValue: any Error {
        switch self {
        case .database(let error):
            return error
        case .cancelled:
            return CancellationError()
        case .rollback(let original, let rollbackError):
            return TransactionRollbackError(
                originalError: original.errorValue,
                rollbackError: rollbackError
            )
        }
    }

    /// Throws the reconstructed authoritative finalizer failure.
    func throwStored() throws {
        throw errorValue
    }
}

/// One-way lifecycle states for a transaction reservation.
enum TransactionReservationTerminalState: Equatable, Sendable {
    case active
    case finalizationStarted
    case committed
    case rolledBack
    case finalizationFailed
}

/// A read-only view of terminal state used by the managed outer wrapper.
struct TransactionTerminalSnapshot: Sendable {
    /// The one-way reservation terminal state observed by the managed wrapper.
    let state: TransactionReservationTerminalState
    /// The retained manual-finalizer failure, when cleanup failed or preserved prior truth.
    let failure: TransactionManualFinalizerFailure?
}

/// Transfers accumulated Observation truth and its uncertainty owner through publication.
struct TransactionTerminalPublicationOwnership: Sendable {
    /// The invalidation that must be published for the terminal outcome.
    let invalidation: ObservationInvalidation
    /// The exact catalog uncertainty owner held until publication completes.
    let uncertaintyToken: ObservationCatalogUncertaintyToken?
}

/// Captures only transaction proof lifetime state for deterministic internal tests.
struct TransactionCatalogProofStateForTesting: Sendable {
    /// The clean catalog epoch captured after transaction admission, when available.
    let catalogEpochAtBegin: ObservationCatalogEpoch?
    /// Whether later proof in this transaction must remain global.
    let isGlobal: Bool
    /// Whether the active transaction owns its one uncertainty token.
    let holdsUncertaintyToken: Bool
    /// The accumulated invalidation still owned by the active transaction.
    let observationInvalidation: ObservationInvalidation
    /// The transaction reservation's current terminal state.
    let terminalState: TransactionReservationTerminalState
}

enum ConnectionAdmissionLease: Equatable, Sendable {
    case ordinary
    case transaction(TransactionReservationId)
}

enum ConnectionAdmissionRequest: Equatable, Sendable {
    case ordinary(OuterAdmissionWaiterId)
    case transaction(OuterAdmissionWaiterId, TransactionReservationId)

    var waiterId: OuterAdmissionWaiterId {
        switch self {
        case .ordinary(let waiterId), .transaction(let waiterId, _):
            return waiterId
        }
    }
}

enum ConnectionAdmissionDecision: Equatable, Sendable {
    case admitted
    case queued
}

struct ConnectionAdmissionStateMachine: Equatable, Sendable {
    private(set) var lease: ConnectionAdmissionLease?
    private(set) var queuedRequests: [ConnectionAdmissionRequest] = []
    private(set) var transactionReservationId: TransactionReservationId?

    mutating func requestOrdinary(
        waiterId: OuterAdmissionWaiterId
    ) -> ConnectionAdmissionDecision {
        guard lease != nil else {
            lease = .ordinary
            return .admitted
        }

        queuedRequests.append(.ordinary(waiterId))
        return .queued
    }

    mutating func requestTransaction(
        _ reservationId: TransactionReservationId,
        waiterId: OuterAdmissionWaiterId
    ) throws -> ConnectionAdmissionDecision {
        guard transactionReservationId == nil else {
            throw DatabaseError.transactionAlreadyActive
        }

        transactionReservationId = reservationId
        guard lease != nil else {
            lease = .transaction(reservationId)
            return .admitted
        }

        queuedRequests.append(.transaction(waiterId, reservationId))
        return .queued
    }

    func isTransactionLive(_ reservationId: TransactionReservationId) -> Bool {
        transactionReservationId == reservationId
    }

    mutating func releaseOrdinary() {
        guard lease == .ordinary else {
            return
        }
        lease = nil
    }

    mutating func endTransaction(_ reservationId: TransactionReservationId) {
        guard transactionReservationId == reservationId else {
            return
        }

        transactionReservationId = nil
        if lease == .transaction(reservationId) {
            lease = nil
        }
    }

    mutating func cancelPendingTransaction(
        _ reservationId: TransactionReservationId
    ) -> [ConnectionAdmissionRequest] {
        guard transactionReservationId == reservationId else {
            return []
        }

        transactionReservationId = nil
        let cancelledRequests = queuedRequests.filter { request in
            if case .transaction(_, let queuedReservationId) = request {
                return queuedReservationId == reservationId
            }
            return false
        }
        queuedRequests.removeAll { request in
            if case .transaction(_, let queuedReservationId) = request {
                return queuedReservationId == reservationId
            }
            return false
        }
        return cancelledRequests
    }

    mutating func admitNextQueuedRequest() -> ConnectionAdmissionRequest? {
        guard lease == nil, !queuedRequests.isEmpty else {
            return nil
        }

        let request = queuedRequests.removeFirst()
        switch request {
        case .ordinary:
            lease = .ordinary
        case .transaction(_, let reservationId):
            if transactionReservationId == reservationId {
                lease = .transaction(reservationId)
            }
        }
        return request
    }

    mutating func drainQueuedRequests() -> [ConnectionAdmissionRequest] {
        let requests = queuedRequests
        queuedRequests.removeAll()
        return requests
    }
}

enum TransactionOperationState: Equatable, Sendable {
    case registered
    case queued
    case nativeActive
    case rollbackOnlyTerminal
}

enum TransactionOperationAdmissionDecision: Equatable, Sendable {
    case admitted
    case queued
}

struct TransactionRollbackOnlyTransition: Equatable, Sendable {
    let reason: TransactionRollbackOnlyReason
    let queuedOperationIds: [TransactionOperationId]
}

struct TransactionOperationCompletionTransition: Equatable, Sendable {
    let rollbackOnlyTransition: TransactionRollbackOnlyTransition?
    let nextNativeOperationId: TransactionOperationId?
    let schedulerInconsistencyOperationId: TransactionOperationId?
    let shouldResumeFinalizationDrain: Bool
}

struct TransactionFinalizationTransition: Equatable, Sendable {
    let queuedOperationIds: [TransactionOperationId]
    let waitsForNativeActiveOperation: Bool
    let rollbackOnlyReason: TransactionRollbackOnlyReason?
}

/// Owns admission, operation scheduling, rollback-only truth, and terminal state for one reservation.
struct TransactionReservationState: Equatable, Sendable {
    let id: TransactionReservationId
    /// Exact Connection handle authority that owns this reservation.
    let connectionAuthority: ConnectionAuthority
    /// Determines whether terminal state is retained for the managed body or released immediately.
    let ownership: TransactionOwnershipMode
    private(set) var bodyIsOpen = false
    private(set) var isClosing = false
    private(set) var rollbackOnlyReason: TransactionRollbackOnlyReason?
    /// The terminal lifecycle state retained for managed finalizer inspection.
    private(set) var terminalState: TransactionReservationTerminalState = .active
    /// The authoritative failure retained for managed finalizer inspection.
    private(set) var manualFinalizerFailure: TransactionManualFinalizerFailure?
    /// The monotonic Observation invalidation accumulated by transaction operations.
    private(set) var observationInvalidation: ObservationInvalidation = .none
    /// The clean runtime catalog epoch captured after actual outer admission.
    private(set) var precisionCatalogEpochAtBegin: ObservationCatalogEpoch?
    /// Whether proof in this transaction must remain conservative and global.
    private(set) var precisionIsGlobal = true
    /// The sole uncertainty token owned by this active transaction, if any.
    private(set) var heldCatalogUncertaintyToken: ObservationCatalogUncertaintyToken?
    private(set) var operations: [TransactionOperationId: TransactionOperationState] = [:]
    private(set) var queuedOperationIds: [TransactionOperationId] = []
    private(set) var nativeActiveOperation: TransactionOperationId?

    /// Creates an active reservation with its ownership contract.
    init(
        id: TransactionReservationId,
        connectionAuthority: ConnectionAuthority,
        ownership: TransactionOwnershipMode = .managedClosure
    ) {
        self.id = id
        self.connectionAuthority = connectionAuthority
        self.ownership = ownership
    }

    mutating func openBody() {
        bodyIsOpen = true
    }

    mutating func registerOperation() throws -> TransactionOperationToken {
        guard bodyIsOpen, !isClosing else {
            throw DatabaseError.transactionEnded
        }

        if let rollbackOnlyReason {
            try rollbackOnlyReason.throwStoredReason()
        }

        let operationId = TransactionOperationId()
        operations[operationId] = .registered
        return TransactionOperationToken(
            reservationId: id,
            operationId: operationId
        )
    }

    mutating func resolvePreparationFailure(
        _ token: TransactionOperationToken,
        error: DatabaseError
    ) throws -> TransactionRollbackOnlyTransition? {
        guard token.reservationId == id, !isClosing else {
            throw DatabaseError.transactionEnded
        }

        guard let operationState = operations[token.operationId] else {
            throw DatabaseError.transactionEnded
        }

        switch operationState {
        case .rollbackOnlyTerminal:
            operations.removeValue(forKey: token.operationId)
            if let rollbackOnlyReason {
                try rollbackOnlyReason.throwStoredReason()
            }
            throw DatabaseError.transactionEnded
        case .registered:
            return recordRollbackOnly(
                .database(error),
                removingOperation: token.operationId
            )
        case .queued, .nativeActive:
            throw DatabaseError.transactionEnded
        }
    }

    mutating func requestNativeAdmission(
        _ token: TransactionOperationToken
    ) throws -> TransactionOperationAdmissionDecision {
        guard token.reservationId == id, !isClosing else {
            throw DatabaseError.transactionEnded
        }

        guard let operationState = operations[token.operationId] else {
            throw DatabaseError.transactionEnded
        }

        if operationState == .rollbackOnlyTerminal {
            operations.removeValue(forKey: token.operationId)
            if let rollbackOnlyReason {
                try rollbackOnlyReason.throwStoredReason()
            }
            throw DatabaseError.transactionEnded
        }

        guard operationState == .registered else {
            throw DatabaseError.transactionEnded
        }

        if let rollbackOnlyReason {
            operations.removeValue(forKey: token.operationId)
            try rollbackOnlyReason.throwStoredReason()
        }

        guard nativeActiveOperation != nil else {
            operations[token.operationId] = .nativeActive
            nativeActiveOperation = token.operationId
            return .admitted
        }

        operations[token.operationId] = .queued
        queuedOperationIds.append(token.operationId)
        return .queued
    }

    mutating func completeNativeOperation(
        _ token: TransactionOperationToken,
        failure: TransactionRollbackOnlyReason?
    ) -> TransactionOperationCompletionTransition? {
        guard token.reservationId == id,
              operations[token.operationId] == .nativeActive,
              nativeActiveOperation == token.operationId else {
            return nil
        }

        operations.removeValue(forKey: token.operationId)
        nativeActiveOperation = nil

        var rollbackTransition: TransactionRollbackOnlyTransition?
        if let failure {
            rollbackTransition = recordRollbackOnly(failure, removingOperation: nil)
        }

        if isClosing {
            return TransactionOperationCompletionTransition(
                rollbackOnlyTransition: rollbackTransition,
                nextNativeOperationId: nil,
                schedulerInconsistencyOperationId: nil,
                shouldResumeFinalizationDrain: true
            )
        }

        guard rollbackOnlyReason == nil else {
            return TransactionOperationCompletionTransition(
                rollbackOnlyTransition: rollbackTransition,
                nextNativeOperationId: nil,
                schedulerInconsistencyOperationId: nil,
                shouldResumeFinalizationDrain: false
            )
        }

        while !queuedOperationIds.isEmpty {
            let candidateId = queuedOperationIds.removeFirst()
            guard operations[candidateId] == .queued else {
                return TransactionOperationCompletionTransition(
                    rollbackOnlyTransition: rollbackTransition,
                    nextNativeOperationId: nil,
                    schedulerInconsistencyOperationId: candidateId,
                    shouldResumeFinalizationDrain: false
                )
            }

            operations[candidateId] = .nativeActive
            nativeActiveOperation = candidateId
            return TransactionOperationCompletionTransition(
                rollbackOnlyTransition: rollbackTransition,
                nextNativeOperationId: candidateId,
                schedulerInconsistencyOperationId: nil,
                shouldResumeFinalizationDrain: false
            )
        }

        return TransactionOperationCompletionTransition(
            rollbackOnlyTransition: rollbackTransition,
            nextNativeOperationId: nil,
            schedulerInconsistencyOperationId: nil,
            shouldResumeFinalizationDrain: false
        )
    }

    /// Moves the reservation into finalization and returns operations that must be drained.
    mutating func beginFinalization() -> TransactionFinalizationTransition {
        var queuedToEnd: [TransactionOperationId] = []

        if !isClosing {
            isClosing = true
            bodyIsOpen = false
            terminalState = .finalizationStarted

            queuedToEnd = queuedOperationIds
            queuedOperationIds.removeAll()
            for operationId in queuedToEnd {
                operations.removeValue(forKey: operationId)
            }

            let nonActiveOperationIds = operations.compactMap { operationId, operationState in
                operationState == .nativeActive ? nil : operationId
            }
            for operationId in nonActiveOperationIds {
                operations.removeValue(forKey: operationId)
            }
        }

        return TransactionFinalizationTransition(
            queuedOperationIds: queuedToEnd,
            waitsForNativeActiveOperation: nativeActiveOperation != nil,
            rollbackOnlyReason: rollbackOnlyReason
        )
    }

    /// Records terminal state and retained failure after finalization has started.
    mutating func completeFinalization(
        _ state: TransactionReservationTerminalState,
        failure: TransactionManualFinalizerFailure?
    ) {
        guard isClosing, terminalState == .finalizationStarted else {
            return
        }
        terminalState = state
        manualFinalizerFailure = failure
    }

    /// Merges a transaction operation's known or conservative database impact.
    mutating func mergeObservationInvalidation(_ invalidation: ObservationInvalidation) {
        guard invalidation != .none else {
            return
        }

        guard !precisionIsGlobal else {
            observationInvalidation = .database
            return
        }

        let merged: ObservationInvalidation
        switch (observationInvalidation, invalidation) {
        case (.none, let impact), (let impact, .none):
            merged = impact
        case (.database, _), (_, .database):
            merged = .database
        case (.tables, .tables):
            merged = .database
        case (.tables, .certifiedRelation),
             (.certifiedRelation, .tables),
             (.tables, .certifiedKeyDomains),
             (.certifiedKeyDomains, .tables):
            merged = .database
        case (.certifiedRelation(let left), .certifiedRelation(let right)):
            merged = left == right ? .certifiedRelation(left) : .database
        case (
            .certifiedKeyDomains(let leftIdentity, let leftDomains),
            .certifiedKeyDomains(let rightIdentity, let rightDomains)
        ):
            guard leftIdentity == rightIdentity else {
                merged = .database
                break
            }

            var sharedValuesByColumn: [ObservationCertifiedKeyColumn: Set<ObservationKeyScalar>] = [:]
            for (column, leftValues) in leftDomains.valuesByColumn {
                guard let rightValues = rightDomains.valuesByColumn[column] else {
                    continue
                }
                sharedValuesByColumn[column] = leftValues.union(rightValues)
            }

            if let domains = ObservationKeyDomains(valuesByColumn: sharedValuesByColumn) {
                merged = .certifiedKeyDomains(leftIdentity, domains)
            } else {
                merged = .certifiedRelation(leftIdentity)
            }
        case (.certifiedRelation(let identity), .certifiedKeyDomains(let otherIdentity, _)),
             (.certifiedKeyDomains(let otherIdentity, _), .certifiedRelation(let identity)):
            merged = identity == otherIdentity ? .certifiedRelation(identity) : .database
        }

        observationInvalidation = merged
        if merged == .database {
            precisionIsGlobal = true
        }
    }

    /// Records the clean epoch captured before native BEGIN, or keeps precision global when absent.
    mutating func capturePrecisionCatalogEpoch(_ epoch: ObservationCatalogEpoch?) {
        precisionCatalogEpochAtBegin = epoch
        precisionIsGlobal = epoch == nil
    }

    /// Permanently widens this transaction's proof to global scope.
    mutating func markPrecisionGlobal() {
        precisionIsGlobal = true
        if observationInvalidation != .none {
            observationInvalidation = .database
        }
    }

    /// Stores the sole held uncertainty token, returning false if another owner is already present.
    @discardableResult
    mutating func holdCatalogUncertaintyToken(
        _ token: ObservationCatalogUncertaintyToken
    ) -> Bool {
        guard heldCatalogUncertaintyToken == nil else {
            return false
        }
        heldCatalogUncertaintyToken = token
        markPrecisionGlobal()
        return true
    }

    /// Takes and clears the held token so terminal publication has one local owner.
    mutating func takeCatalogUncertaintyToken() -> ObservationCatalogUncertaintyToken? {
        defer { heldCatalogUncertaintyToken = nil }
        return heldCatalogUncertaintyToken
    }

    /// Transfers accumulated invalidation and its sole token out of live reservation state.
    mutating func takeTerminalPublicationOwnership() -> TransactionTerminalPublicationOwnership {
        let ownership = TransactionTerminalPublicationOwnership(
            invalidation: observationInvalidation,
            uncertaintyToken: takeCatalogUncertaintyToken()
        )
        observationInvalidation = .none
        return ownership
    }

    /// Returns compact proof lifetime state for deterministic internal tests.
    var catalogProofStateForTesting: TransactionCatalogProofStateForTesting {
        TransactionCatalogProofStateForTesting(
            catalogEpochAtBegin: precisionCatalogEpochAtBegin,
            isGlobal: precisionIsGlobal,
            holdsUncertaintyToken: heldCatalogUncertaintyToken != nil,
            observationInvalidation: observationInvalidation,
            terminalState: terminalState
        )
    }

    mutating func recordRollbackOnly(
        _ reason: TransactionRollbackOnlyReason,
        removingOperation operationId: TransactionOperationId?
    ) -> TransactionRollbackOnlyTransition {
        if rollbackOnlyReason == nil {
            rollbackOnlyReason = reason
        }
        let storedReason = rollbackOnlyReason ?? reason

        if let operationId {
            operations.removeValue(forKey: operationId)
        }

        let queued = queuedOperationIds
        queuedOperationIds.removeAll()
        for queuedOperationId in queued {
            operations.removeValue(forKey: queuedOperationId)
        }

        let rollbackTerminalIds: [TransactionOperationId] = operations.compactMap {
            candidateId, operationState -> TransactionOperationId? in
            guard candidateId != nativeActiveOperation else {
                return nil
            }
            return operationState == .registered || operationState == .queued ? candidateId : nil
        }
        for candidateId in rollbackTerminalIds {
            operations[candidateId] = .rollbackOnlyTerminal
        }

        return TransactionRollbackOnlyTransition(
            reason: storedReason,
            queuedOperationIds: queued
        )
    }
}

enum TransactionLifecycleStage: Equatable, Sendable {
    case idle
    case beginStarted
    case commitSetup
    case commitSchedulingAttempted
    case rollbackStarted
}

enum TransactionCommitFailurePolicy: Equatable, Sendable {
    case rollbackCleanup
    case failClosed
}

struct TransactionLifecycleStateMachine: Equatable, Sendable {
    private(set) var stage: TransactionLifecycleStage = .idle

    mutating func beginStart(isCancelled: Bool) -> Bool {
        guard !isCancelled else {
            return false
        }
        stage = .beginStarted
        return true
    }

    mutating func commitStart(isCancelled: Bool) -> Bool {
        guard !isCancelled else {
            return false
        }
        stage = .commitSetup
        return true
    }

    mutating func commitSchedulingAttempted() {
        stage = .commitSchedulingAttempted
    }

    mutating func rollbackStarted() {
        stage = .rollbackStarted
    }

    var commitFailurePolicy: TransactionCommitFailurePolicy {
        switch stage {
        case .commitSchedulingAttempted:
            return .failClosed
        case .idle, .beginStarted, .commitSetup, .rollbackStarted:
            return .rollbackCleanup
        }
    }
}

public struct TransactionRollbackError: Error {
    public let originalError: any Error
    public let rollbackError: DatabaseError

    init(originalError: any Error, rollbackError: DatabaseError) {
        self.originalError = originalError
        self.rollbackError = rollbackError
    }
}

public struct DuckTransaction: Sendable {
    let connection: Connection
    /// Exact Connection handle authority that owns this transaction reservation.
    let connectionAuthority: ConnectionAuthority
    /// Internal reservation identity used to route transaction operations.
    let reservationId: TransactionReservationId

    /// Creates a transaction handle bound to one runtime reservation and Connection authority.
    init(
        connection: Connection,
        connectionAuthority: ConnectionAuthority,
        reservationId: TransactionReservationId
    ) {
        self.connection = connection
        self.connectionAuthority = connectionAuthority
        self.reservationId = reservationId
    }

    public nonisolated(nonsending) func query(
        _ query: any SQLable
    ) async throws -> QueryResult {
        try await connection.rejectLiveAppenderBodyMisuse(authority: connectionAuthority)
        let token = try await connection.registerTransactionOperation(
            reservationId,
            authority: connectionAuthority
        )
        let snapshot: PreparedQuerySnapshot

        do {
            snapshot = try PreparedQuerySnapshot(query)
        } catch let error as DatabaseError {
            try await connection.resolveTransactionPreparationFailure(
                token,
                error: error,
                authority: connectionAuthority
            )
            throw error
        } catch {
            let descriptor = DatabaseError.invalidResult(String(describing: error))
            try await connection.resolveTransactionPreparationFailure(
                token,
                error: descriptor,
                authority: connectionAuthority
            )
            throw error
        }

        return try await connection.executeTransactionQuery(
            snapshot,
            token: token,
            authority: connectionAuthority
        )
    }

    /// Builds and executes a query through this transaction's existing query path.
    public nonisolated(nonsending) func query(
        @SQLBuilder _ build: () -> SQLBuilder.Root
    ) async throws -> QueryResult {
        try await query(build())
    }

    @discardableResult
    public nonisolated(nonsending) func execute(
        _ query: any SQLable
    ) async throws -> UInt64 {
        try await connection.rejectLiveAppenderBodyMisuse(authority: connectionAuthority)
        let token = try await connection.registerTransactionOperation(
            reservationId,
            authority: connectionAuthority
        )
        let snapshot: PreparedQuerySnapshot

        do {
            snapshot = try PreparedQuerySnapshot(query)
        } catch let error as DatabaseError {
            try await connection.resolveTransactionPreparationFailure(
                token,
                error: error,
                authority: connectionAuthority
            )
            throw error
        } catch {
            let descriptor = DatabaseError.invalidResult(String(describing: error))
            try await connection.resolveTransactionPreparationFailure(
                token,
                error: descriptor,
                authority: connectionAuthority
            )
            throw error
        }

        return try await connection.executeTransactionStatement(
            snapshot,
            token: token,
            authority: connectionAuthority
        )
    }

    /// Builds and executes a statement, returning the affected row count within this transaction.
    @discardableResult
    public nonisolated(nonsending) func execute(
        @SQLBuilder _ build: () -> SQLBuilder.Root
    ) async throws -> UInt64 {
        try await execute(build())
    }

    /// Terminally commits this one-shot transaction, or rolls it back and throws
    /// the stored reason when it is already rollback-only.
    ///
    /// A successful return means native COMMIT completed definitively. If COMMIT
    /// fails after native scheduling has begun, the durable outcome is ambiguous;
    /// the `Connection` becomes unusable/fail-closed and no compensating retry or
    /// rollback is attempted.
    public nonisolated(nonsending) func commit() async throws {
        try await connection.commitManualTransaction(
            reservationId,
            authority: connectionAuthority
        )
    }

    /// Terminally rolls back this transaction handle.
    ///
    /// A successful return means native ROLLBACK completed. A flat transaction
    /// releases its `Connection` reservation immediately; a transaction supplied by
    /// managed `Connection.transaction(_:)` retains the outer reservation until that
    /// body exits. A rollback failure is surfaced and leaves the `Connection`
    /// unusable/fail-closed.
    public nonisolated(nonsending) func rollback() async throws {
        try await connection.rollbackManualTransaction(
            reservationId,
            authority: connectionAuthority
        )
    }

    #if compiler(>=6.4)
    /// Best-effort nonthrowing rollback for an active transaction during
    /// asynchronous cleanup.
    ///
    /// Surrounding task cancellation does not suppress the rollback attempt. Native
    /// cleanup failure is not rethrown; the `Connection` remains unusable/fail-closed.
    /// A transaction that is already terminal or ended is a no-op.
    public nonisolated(nonsending) func rollbackIfNeeded() async {
        await connection.rollbackManualTransactionIfNeeded(
            reservationId,
            authority: connectionAuthority
        )
    }
    #endif
}
