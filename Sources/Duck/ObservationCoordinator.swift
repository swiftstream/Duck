import Foundation

/// Identifies one internal query-observation subscription.
struct ObservationSubscriptionID: Hashable, Sendable {
    private let rawValue: UUID

    /// Creates a new unique subscription identity.
    init() {
        rawValue = UUID()
    }
}

/// Identifies one monotonically increasing runtime catalog state.
struct ObservationCatalogEpoch: Hashable, Sendable {
    /// The checked, non-wrapping epoch value.
    let rawValue: UInt64

    /// Creates a catalog epoch value.
    init(rawValue: UInt64) {
        self.rawValue = rawValue
    }
}

/// Owns one exact runtime catalog-uncertainty scope.
struct ObservationCatalogUncertaintyToken: Hashable, Sendable {
    /// A unique identity for this uncertainty scope.
    let id: UUID
    /// The catalog epoch advanced when this scope was entered.
    let enteredAt: ObservationCatalogEpoch

    /// Creates a catalog-uncertainty token at the epoch advanced by its coordinator.
    init(enteredAt: ObservationCatalogEpoch) {
        id = UUID()
        self.enteredAt = enteredAt
    }
}

/// Captures compact catalog-proof state for deterministic internal tests.
struct ObservationCatalogProofStateForTesting: Sendable {
    /// The current catalog epoch, including when proof has been permanently disabled.
    let currentEpoch: ObservationCatalogEpoch
    /// The count of exact active uncertainty-token identities.
    let activeUncertaintyCount: Int
    /// Whether this runtime may still capture and validate clean catalog epochs.
    let isEpochProofUsable: Bool
}

/// Carries the bounded invalidation stream for one internal observation subscription.
struct ObservationRegistration: Sendable {
    /// The identity used to update or unregister the subscription.
    let id: ObservationSubscriptionID
    /// Emits a latest-only rerun signal whenever the dependency is invalidated.
    let invalidations: AsyncStream<Void>
}

/// Identifies one deterministic point in a repeated observation refresh cycle.
enum ObservationRefreshCheckpointPhase: Hashable, Sendable {
    /// The READ ONLY refresh succeeded while its scoped Pool lease is still active.
    case afterRefreshBeforeLeaseReturn
    /// The scoped Pool call returned successfully while coordinator coverage is still Database-wide.
    case afterLeaseReturnBeforeNarrowing
}

/// Describes one repeated refresh at a deterministic test checkpoint.
struct ObservationRefreshCheckpoint: Sendable {
    /// The checkpoint reached by the refresh worker.
    let phase: ObservationRefreshCheckpointPhase
    /// The observation registration being refreshed.
    let subscriptionID: ObservationSubscriptionID
    /// The result and optional certified relation candidate produced by the READ ONLY refresh.
    let refresh: ObservationRefresh
}

/// Identifies the selected invalidation form captured by a deterministic route witness.
enum ObservationPublicationKindForTesting: Equatable, Sendable {
    case certifiedRelation
    case certifiedKeyDomains
    case legacyTables
    case database
}

/// Records one real publication's final invalidation form and matched subscriptions.
struct ObservationPublicationRouteWitness: Equatable, Sendable {
    /// The invalidation selected at the publication truth boundary.
    let kind: ObservationPublicationKindForTesting
    /// The active subscriptions matched when the selected invalidation was delivered.
    let matchingRouteCount: Int
}

/// Inert, internal synchronization and event reporting for Observation tests.
actor ObservationRefreshTestControl {
    private let stream: AsyncStream<ObservationRefreshCheckpoint>
    private let continuation: AsyncStream<ObservationRefreshCheckpoint>.Continuation
    private var pausesRemaining: [ObservationRefreshCheckpointPhase: Int] = [:]
    private var pausedContinuations: [CheckedContinuation<Void, Never>] = []

    /// Creates a bounded event stream for one deterministic Observation test.
    init() {
        let (stream, continuation) = AsyncStream<ObservationRefreshCheckpoint>.makeStream(
            of: ObservationRefreshCheckpoint.self,
            bufferingPolicy: .bufferingNewest(32)
        )
        self.stream = stream
        self.continuation = continuation
    }

    /// Returns the test events emitted by this control.
    func events() -> AsyncStream<ObservationRefreshCheckpoint> {
        stream
    }

    /// Pauses the next `count` checkpoints at the selected phase.
    func pauseNext(
        _ phase: ObservationRefreshCheckpointPhase,
        count: Int = 1
    ) {
        guard count > 0 else {
            return
        }
        pausesRemaining[phase, default: 0] += count
    }

    /// Publishes one checkpoint and pauses it when requested by the test.
    func reach(_ checkpoint: ObservationRefreshCheckpoint) async {
        continuation.yield(checkpoint)
        guard let remaining = pausesRemaining[checkpoint.phase], remaining > 0 else {
            return
        }
        if remaining == 1 {
            pausesRemaining.removeValue(forKey: checkpoint.phase)
        } else {
            pausesRemaining[checkpoint.phase] = remaining - 1
        }
        await withCheckedContinuation { continuation in
            pausedContinuations.append(continuation)
        }
    }

    /// Resumes every checkpoint currently paused by this test.
    func resumeAll() {
        let continuations = pausedContinuations
        pausedContinuations.removeAll()
        for continuation in continuations {
            continuation.resume()
        }
    }
}

/// Represents a safely normalized DuckDB table identity.
struct ObservationTableName: Hashable, Sendable {
    private let components: [String]

    /// Creates a table identity only from one to three trivially safe binder components.
    init?(binderName: String) {
        let rawComponents = binderName.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(rawComponents.count) else {
            return nil
        }
        self.init(components: rawComponents.map(String.init))
    }

    /// Creates a table identity from one to three already-separated safe ASCII identifier components.
    ///
    /// Components are never re-split or re-parsed: dots, quotes, spaces, and other
    /// non-identifier bytes inside a supplied component are rejected rather than treated as separators.
    /// After that safe-ASCII validation, accepted components are stored with DuckDB-compatible
    /// ASCII case folding (`A...Z` to `a...z`) so Hashable/Equatable identity is case-canonical.
    init?(components: [String]) {
        guard (1...3).contains(components.count) else {
            return nil
        }

        var normalizedComponents: [String] = []
        normalizedComponents.reserveCapacity(components.count)
        for component in components {
            guard Self.isSafeComponent(component) else {
                return nil
            }
            normalizedComponents.append(Self.canonicalizingASCII(caseOf: component))
        }
        self.components = normalizedComponents
    }

    private static func isSafeComponent(_ component: String) -> Bool {
        guard let first = component.utf8.first, isASCIIIdentifierStart(first) else {
            return false
        }
        return component.utf8.dropFirst().allSatisfy(isASCIIIdentifierContinuation)
    }

    /// Folds only ASCII `A...Z` to `a...z` after the component has already passed safe-ASCII validation.
    private static func canonicalizingASCII(caseOf component: String) -> String {
        var bytes = Array(component.utf8)
        for index in bytes.indices where bytes[index] >= 65 && bytes[index] <= 90 {
            bytes[index] += 32
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func isASCIIIdentifierStart(_ byte: UInt8) -> Bool {
        (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122) || byte == 95
    }

    private static func isASCIIIdentifierContinuation(_ byte: UInt8) -> Bool {
        isASCIIIdentifierStart(byte) || (byte >= 48 && byte <= 57) || byte == 36
    }
}

/// Describes the tables or database touched by a query dependency.
enum ObservationDependency: Equatable, Sendable {
    case database
    case tables(Set<ObservationTableName>)
    case certifiedRelation(ObservationCertifiedRelationIdentity)
    case certifiedKeyDomains(
        ObservationCertifiedRelationIdentity,
        ObservationKeyDomains
    )

    /// Analyzes DuckDB binder table names without executing the analysis SQL.
    static func analyze(sql: String, on nativeConnection: NativeConnection) -> Self {
        guard let tableNames = nativeConnection.tableNames(in: sql, qualified: true) else {
            return .database
        }

        var normalizedNames: Set<ObservationTableName> = []
        normalizedNames.reserveCapacity(tableNames.count)
        for tableName in tableNames {
            guard let normalizedName = ObservationTableName(binderName: tableName) else {
                return .database
            }
            normalizedNames.insert(normalizedName)
        }
        return .tables(normalizedNames)
    }

    /// Reports whether an invalidation intersects this dependency under the frozen matching rules.
    func matches(_ invalidation: ObservationInvalidation) -> Bool {
        switch invalidation {
        case .none:
            return false
        case .database:
            return true
        case .tables(let invalidatedTables):
            switch self {
            case .database:
                return true
            case .tables(let dependencyTables):
                return !invalidatedTables.isDisjoint(with: dependencyTables)
            case .certifiedRelation, .certifiedKeyDomains:
                return true
            }
        case .certifiedRelation(let invalidatedIdentity):
            switch self {
            case .database, .tables:
                return true
            case .certifiedRelation(let dependencyIdentity):
                return dependencyIdentity.epoch != invalidatedIdentity.epoch
                    || dependencyIdentity == invalidatedIdentity
            case .certifiedKeyDomains(let dependencyIdentity, _):
                return dependencyIdentity.epoch != invalidatedIdentity.epoch
                    || dependencyIdentity == invalidatedIdentity
            }
        case .certifiedKeyDomains(let invalidatedIdentity, let invalidatedDomains):
            switch self {
            case .database, .tables:
                return true
            case .certifiedRelation(let dependencyIdentity):
                return dependencyIdentity.epoch != invalidatedIdentity.epoch
                    || dependencyIdentity == invalidatedIdentity
            case .certifiedKeyDomains(let dependencyIdentity, let dependencyDomains):
                guard dependencyIdentity.epoch == invalidatedIdentity.epoch else {
                    return true
                }
                guard dependencyIdentity == invalidatedIdentity else {
                    return false
                }
                return !dependencyDomains.isDisjoint(from: invalidatedDomains)
            }
        }
    }
}

/// Describes the accumulated database or table invalidation to deliver.
enum ObservationInvalidation: Equatable, Sendable {
    case none
    case tables(Set<ObservationTableName>)
    case certifiedRelation(ObservationCertifiedRelationIdentity)
    case certifiedKeyDomains(
        ObservationCertifiedRelationIdentity,
        ObservationKeyDomains
    )
    case database

    /// Merges two invalidations while preserving database-wide dominance.
    func merged(with other: Self) -> Self {
        switch (self, other) {
        case (.none, let value), (let value, .none):
            return value
        case (.database, _), (_, .database):
            return .database
        case (.tables(let left), .tables(let right)):
            return .tables(left.union(right))
        case (.certifiedRelation(let left), .certifiedRelation(let right)):
            return left == right ? self : .database
        case (
            .certifiedKeyDomains(let leftIdentity, let leftDomains),
            .certifiedKeyDomains(let rightIdentity, let rightDomains)
        ):
            guard leftIdentity == rightIdentity else {
                return .database
            }
            return leftDomains == rightDomains
                ? self
                : .certifiedRelation(leftIdentity)
        case (.certifiedRelation(let identity), .certifiedKeyDomains(let otherIdentity, _)),
             (.certifiedKeyDomains(let otherIdentity, _), .certifiedRelation(let identity)):
            return identity == otherIdentity ? .certifiedRelation(identity) : .database
        case (.tables, .certifiedRelation), (.certifiedRelation, .tables):
            return .database
        case (.tables, .certifiedKeyDomains), (.certifiedKeyDomains, .tables):
            return .database
        }
    }
}

/// Owns internal observation registrations and bounded invalidation delivery for one database.
actor ObservationCoordinator {
    /// The fixed upper bound for cached relation proofs in one clean catalog epoch.
    static let relationFactsCacheCapacity = 16

    private struct Subscription {
        var dependency: ObservationDependency
        let continuation: AsyncStream<Void>.Continuation
    }

    private var subscriptions: [ObservationSubscriptionID: Subscription] = [:]
    private var subscriptionCountWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var testControl: ObservationRefreshTestControl?
    private var databasePublicationCaptureArmedForTesting = false
    private var capturedDatabasePublicationMatchCountForTesting: Int?
    private var publicationRouteCaptureArmedForTesting = false
    private var capturedPublicationRouteWitnessForTesting: ObservationPublicationRouteWitness?
    private var observationExecutionCountsBySubscriptionForTesting: [ObservationSubscriptionID: Int] = [:]
    private var currentCatalogEpoch = ObservationCatalogEpoch(rawValue: 0)
    private var activeCatalogUncertaintyTokens: Set<ObservationCatalogUncertaintyToken> = []
    private var isCatalogEpochProofUsable = true
    private var relationFactsCache: [ObservationRelationLookupKey: ObservationRelationFacts] = [:]
    private var relationFactsCacheOrder: [ObservationRelationLookupKey] = []
    private var invalidationTestHook: (@Sendable (ObservationInvalidation) async -> Void)?

    /// Captures the current epoch only while every uncertainty scope is released and proof is usable.
    func captureCleanCatalogEpoch() -> ObservationCatalogEpoch? {
        guard isCatalogEpochProofUsable, activeCatalogUncertaintyTokens.isEmpty else {
            return nil
        }
        return currentCatalogEpoch
    }

    /// Advances the catalog epoch and registers one exact uncertainty owner without publishing invalidation.
    func enterCatalogUncertainty() -> ObservationCatalogUncertaintyToken {
        clearRelationFactsCache()
        let (nextEpoch, overflow) = currentCatalogEpoch.rawValue.addingReportingOverflow(1)
        if overflow {
            isCatalogEpochProofUsable = false
        } else {
            currentCatalogEpoch = ObservationCatalogEpoch(rawValue: nextEpoch)
        }

        var token = ObservationCatalogUncertaintyToken(enteredAt: currentCatalogEpoch)
        while activeCatalogUncertaintyTokens.contains(token) {
            isCatalogEpochProofUsable = false
            token = ObservationCatalogUncertaintyToken(enteredAt: currentCatalogEpoch)
        }
        activeCatalogUncertaintyTokens.insert(token)
        return token
    }

    /// Releases one exact uncertainty owner once, retaining fail-closed proof state on mismatch.
    @discardableResult
    func releaseCatalogUncertainty(_ token: ObservationCatalogUncertaintyToken) -> Bool {
        guard activeCatalogUncertaintyTokens.remove(token) != nil else {
            isCatalogEpochProofUsable = false
            return false
        }
        return true
    }

    /// Validates one captured epoch atomically against active uncertainty and current proof state.
    func validateCurrent(_ epoch: ObservationCatalogEpoch) -> Bool {
        isCatalogEpochProofUsable
            && activeCatalogUncertaintyTokens.isEmpty
            && currentCatalogEpoch == epoch
    }

    /// Returns cached facts only while their exact epoch remains clean and current.
    func cachedRelationFacts(
        for key: ObservationRelationLookupKey,
        expectedEpoch: ObservationCatalogEpoch
    ) -> ObservationRelationFacts? {
        guard isCatalogEpochProofUsable,
              activeCatalogUncertaintyTokens.isEmpty,
              currentCatalogEpoch == expectedEpoch,
              let facts = relationFactsCache[key],
              facts.identity.epoch == expectedEpoch,
              facts.identity.databaseName == key.catalog,
              facts.identity.schemaName == key.schema,
              facts.identity.tableName == key.table,
              facts.readEligibility else {
            return nil
        }
        return facts
    }

    /// Installs facts atomically only while their exact epoch is clean and still current.
    @discardableResult
    func installRelationFacts(
        _ facts: ObservationRelationFacts,
        for key: ObservationRelationLookupKey,
        expectedEpoch: ObservationCatalogEpoch
    ) -> Bool {
        guard isCatalogEpochProofUsable,
              activeCatalogUncertaintyTokens.isEmpty,
              currentCatalogEpoch == expectedEpoch,
              facts.identity.epoch == expectedEpoch,
              facts.identity.databaseName == key.catalog,
              facts.identity.schemaName == key.schema,
              facts.identity.tableName == key.table,
              facts.readEligibility else {
            return false
        }

        if relationFactsCache[key] == nil {
            if relationFactsCacheOrder.count >= Self.relationFactsCacheCapacity {
                let evictedKey = relationFactsCacheOrder.removeFirst()
                relationFactsCache.removeValue(forKey: evictedKey)
            }
            relationFactsCacheOrder.append(key)
        }
        relationFactsCache[key] = facts
        return true
    }

    /// Returns the current number of cached relation proofs for deterministic tests.
    var relationFactsCacheCountForTesting: Int {
        relationFactsCache.count
    }

    private func clearRelationFactsCache() {
        relationFactsCache.removeAll(keepingCapacity: true)
        relationFactsCacheOrder.removeAll(keepingCapacity: true)
    }

    /// Returns compact proof ownership state for deterministic internal tests.
    var catalogProofStateForTesting: ObservationCatalogProofStateForTesting {
        ObservationCatalogProofStateForTesting(
            currentEpoch: currentCatalogEpoch,
            activeUncertaintyCount: activeCatalogUncertaintyTokens.count,
            isEpochProofUsable: isCatalogEpochProofUsable
        )
    }

    /// Sets an empty coordinator's epoch for deterministic overflow coverage.
    func setCatalogEpochForTesting(_ epoch: ObservationCatalogEpoch) {
        guard activeCatalogUncertaintyTokens.isEmpty,
              isCatalogEpochProofUsable else {
            return
        }
        currentCatalogEpoch = epoch
        clearRelationFactsCache()
    }

    /// Installs one deterministic pause before the next real Observation publication.
    func installInvalidationTestHookForTesting(
        _ hook: (@Sendable (ObservationInvalidation) async -> Void)?
    ) {
        invalidationTestHook = hook
    }

    /// Registers a subscription with an initial dependency and a one-element latest-only stream.
    func register(initial dependency: ObservationDependency = .database) -> ObservationRegistration {
        let id = ObservationSubscriptionID()
        let (stream, continuation) = AsyncStream<Void>.makeStream(
            of: Void.self,
            bufferingPolicy: .bufferingNewest(1)
        )
        subscriptions[id] = Subscription(dependency: dependency, continuation: continuation)
        if testControl != nil {
            observationExecutionCountsBySubscriptionForTesting[id] = 0
        }
        resumeReadySubscriptionCountWaiters()
        return ObservationRegistration(id: id, invalidations: stream)
    }

    /// Replaces the dependency associated with an active subscription.
    func update(subscriptionID: ObservationSubscriptionID, dependency: ObservationDependency) {
        subscriptions[subscriptionID]?.dependency = dependency
    }

    /// Delivers one coalesced rerun signal to every active matching subscription.
    func invalidate(_ invalidation: ObservationInvalidation) async {
        await pauseBeforeInvalidationForTesting(invalidation)
        deliver(invalidation)
    }

    /// Atomically validates and publishes one ordinary mutation's certified relation impact.
    func publishOrdinaryMutation(candidate: ObservationRelationCandidate?) async {
        let expectedImpact = candidate.map(candidateInvalidation(for:)) ?? .database
        await pauseBeforeInvalidationForTesting(expectedImpact)

        let invalidation: ObservationInvalidation
        if let candidate,
           candidate.expectedEpoch == candidate.identity.epoch,
           isCatalogEpochProofUsable,
           activeCatalogUncertaintyTokens.isEmpty,
           currentCatalogEpoch == candidate.expectedEpoch {
            invalidation = candidateInvalidation(for: candidate)
        } else {
            invalidation = .database
        }
        deliver(invalidation)
    }

    /// Selects the certified relation-whole or exact key-domain invalidation for one candidate.
    private func candidateInvalidation(
        for candidate: ObservationRelationCandidate
    ) -> ObservationInvalidation {
        guard let keyDomains = candidate.keyDomains else {
            return .certifiedRelation(candidate.identity)
        }
        return .certifiedKeyDomains(candidate.identity, keyDomains)
    }

    private func pauseBeforeInvalidationForTesting(_ invalidation: ObservationInvalidation) async {
        guard invalidation != .none, let hook = invalidationTestHook else {
            return
        }
        invalidationTestHook = nil
        await hook(invalidation)
    }

    private func deliver(_ invalidation: ObservationInvalidation) {
        if invalidation == .database, databasePublicationCaptureArmedForTesting {
            let matchingRouteCount = matchAndDeliver(
                invalidation,
                shouldDeliver: false
            )
            capturedDatabasePublicationMatchCountForTesting = matchingRouteCount
            databasePublicationCaptureArmedForTesting = false
            capturePublicationRouteWitnessIfArmed(
                invalidation,
                matchingRouteCount: matchingRouteCount
            )
            return
        }
        let matchingRouteCount = matchAndDeliver(invalidation, shouldDeliver: true)
        capturePublicationRouteWitnessIfArmed(
            invalidation,
            matchingRouteCount: matchingRouteCount
        )
    }

    /// Atomically installs a certified dependency after lease return or leaves coverage broad.
    @discardableResult
    func installObservationDependency(
        subscriptionID: ObservationSubscriptionID,
        candidate: ObservationRelationCandidate?
    ) -> Bool {
        guard var subscription = subscriptions[subscriptionID] else {
            return false
        }
        guard let candidate,
              candidate.expectedEpoch == candidate.identity.epoch,
              isCatalogEpochProofUsable,
              activeCatalogUncertaintyTokens.isEmpty,
              currentCatalogEpoch == candidate.expectedEpoch else {
            subscription.dependency = .database
            subscriptions[subscriptionID] = subscription
            return false
        }
        if let keyDomains = candidate.keyDomains {
            subscription.dependency = .certifiedKeyDomains(candidate.identity, keyDomains)
        } else {
            subscription.dependency = .certifiedRelation(candidate.identity)
        }
        subscriptions[subscriptionID] = subscription
        return true
    }

    private func capturePublicationRouteWitnessIfArmed(
        _ invalidation: ObservationInvalidation,
        matchingRouteCount: Int
    ) {
        guard publicationRouteCaptureArmedForTesting else {
            return
        }
        let kind: ObservationPublicationKindForTesting
        switch invalidation {
        case .none:
            return
        case .tables:
            kind = .legacyTables
        case .certifiedRelation:
            kind = .certifiedRelation
        case .certifiedKeyDomains:
            kind = .certifiedKeyDomains
        case .database:
            kind = .database
        }
        capturedPublicationRouteWitnessForTesting = ObservationPublicationRouteWitness(
            kind: kind,
            matchingRouteCount: matchingRouteCount
        )
        publicationRouteCaptureArmedForTesting = false
    }

    /// Injects one invalidation through normal matching and returns the number of matched subscriptions.
    func invalidateForTesting(_ invalidation: ObservationInvalidation) -> Int {
        matchAndDeliver(invalidation, shouldDeliver: true)
    }

    /// Counts matching subscriptions without adding demand to their invalidation streams.
    func matchingSubscriptionCountForTesting(_ invalidation: ObservationInvalidation) -> Int {
        matchAndDeliver(invalidation, shouldDeliver: false)
    }

    private func matchAndDeliver(
        _ invalidation: ObservationInvalidation,
        shouldDeliver: Bool
    ) -> Int {
        guard invalidation != .none else {
            return 0
        }
        var matchedCount = 0
        for subscription in subscriptions.values where subscription.dependency.matches(invalidation) {
            if shouldDeliver {
                subscription.continuation.yield(())
            }
            matchedCount += 1
        }
        return matchedCount
    }

    /// Removes a subscription and finishes its invalidation stream.
    func unregister(_ subscriptionID: ObservationSubscriptionID) {
        guard let subscription = subscriptions.removeValue(forKey: subscriptionID) else {
            return
        }
        observationExecutionCountsBySubscriptionForTesting.removeValue(forKey: subscriptionID)
        subscription.continuation.finish()
        resumeReadySubscriptionCountWaiters()
    }

    /// Returns a snapshot of currently registered dependencies for deterministic tests.
    var dependenciesForTesting: [ObservationSubscriptionID: ObservationDependency] {
        subscriptions.mapValues(\.dependency)
    }

    /// Returns per-subscription native user-query counts for test-controlled observations.
    var observationExecutionCountsForTesting: [ObservationSubscriptionID: Int] {
        observationExecutionCountsBySubscriptionForTesting
    }

    /// Records a completed native observation user query only while its test witness is active.
    func recordObservationExecutionForTesting(subscriptionID: ObservationSubscriptionID) {
        guard let count = observationExecutionCountsBySubscriptionForTesting[subscriptionID] else {
            return
        }
        observationExecutionCountsBySubscriptionForTesting[subscriptionID] = count + 1
    }

    /// Returns the number of live Observation subscriptions for deterministic tests.
    var subscriptionCountForTesting: Int {
        subscriptions.count
    }

    /// Waits without polling until the requested number of subscriptions is active.
    func waitForSubscriptionCountForTesting(_ expectedCount: Int) async {
        guard subscriptions.count != expectedCount else {
            return
        }
        await withCheckedContinuation { continuation in
            subscriptionCountWaiters.append((expectedCount, continuation))
        }
    }

    private func resumeReadySubscriptionCountWaiters() {
        let ready = subscriptionCountWaiters.filter { $0.0 == subscriptions.count }
        subscriptionCountWaiters.removeAll { $0.0 == subscriptions.count }
        for (_, continuation) in ready {
            continuation.resume()
        }
    }

    /// Installs an inert deterministic refresh controller for `@testable` coverage.
    func installTestControl(_ control: ObservationRefreshTestControl?) {
        databasePublicationCaptureArmedForTesting = false
        capturedDatabasePublicationMatchCountForTesting = nil
        testControl = control
        if control == nil {
            observationExecutionCountsBySubscriptionForTesting.removeAll(keepingCapacity: true)
        } else {
            for subscriptionID in subscriptions.keys
                where observationExecutionCountsBySubscriptionForTesting[subscriptionID] == nil {
                observationExecutionCountsBySubscriptionForTesting[subscriptionID] = 0
            }
        }
    }

    /// Arms one real database-wide publication capture while a test controller is installed.
    func armDatabasePublicationCaptureForTesting() -> Bool {
        guard testControl != nil,
              !databasePublicationCaptureArmedForTesting,
              capturedDatabasePublicationMatchCountForTesting == nil
        else {
            return false
        }
        databasePublicationCaptureArmedForTesting = true
        return true
    }

    /// Consumes and clears the result of the one-shot database publication capture.
    func takeDatabasePublicationCaptureForTesting() -> Int? {
        defer { capturedDatabasePublicationMatchCountForTesting = nil }
        return capturedDatabasePublicationMatchCountForTesting
    }

    /// Arms one route witness for the next real invalidation publication.
    func armPublicationRouteCaptureForTesting() -> Bool {
        guard testControl != nil,
              !publicationRouteCaptureArmedForTesting,
              capturedPublicationRouteWitnessForTesting == nil else {
            return false
        }
        publicationRouteCaptureArmedForTesting = true
        return true
    }

    /// Consumes the final invalidation kind and matched-route count from one real publication.
    func takePublicationRouteCaptureForTesting() -> ObservationPublicationRouteWitness? {
        defer { capturedPublicationRouteWitnessForTesting = nil }
        return capturedPublicationRouteWitnessForTesting
    }

    /// Reaches one test checkpoint when a controller is installed; otherwise this is inert.
    func checkpointForTesting(_ checkpoint: ObservationRefreshCheckpoint) async {
        guard let testControl else {
            return
        }
        await testControl.reach(checkpoint)
    }
}
