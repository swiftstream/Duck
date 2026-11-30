import Foundation
import SQL

/// Identifies one exact, structurally fully-qualified SQL relation spelling.
struct ObservationRelationLookupKey: Hashable, Sendable {
    /// The catalog spelling supplied by SQL preparation.
    let catalog: String
    /// The schema spelling supplied by SQL preparation.
    let schema: String
    /// The table spelling supplied by SQL preparation.
    let table: String

    private init(catalog: String, schema: String, table: String) {
        self.catalog = catalog
        self.schema = schema
        self.table = table
    }

    /// Creates a key only when SQL preparation supplied all three relation components.
    init?(relationReference: SQLPreparationRelationReference) {
        guard let catalog = relationReference.catalog,
              let schema = relationReference.schema,
              !relationReference.table.isEmpty else {
            return nil
        }
        self.init(catalog: catalog, schema: schema, table: relationReference.table)
    }
}

/// Certifies one exact DuckDB relation identity within one runtime catalog epoch.
struct ObservationCertifiedRelationIdentity: Hashable, Sendable {
    /// The catalog epoch under which the native metadata was read.
    let epoch: ObservationCatalogEpoch
    /// The exact public metadata database name.
    let databaseName: String
    /// The exact public metadata schema name.
    let schemaName: String
    /// The exact public metadata table name.
    let tableName: String
    /// The losslessly represented native database OID.
    let databaseOid: UInt64
    /// The losslessly represented native schema OID.
    let schemaOid: UInt64
    /// The losslessly represented native table OID.
    let tableOid: UInt64
}

/// Carries one certified relation proof from a prepared observation or ordinary mutation.
struct ObservationRelationCandidate: Hashable, Sendable {
    /// The complete native identity certified by the metadata snapshot.
    let identity: ObservationCertifiedRelationIdentity
    /// The epoch whose proof must still be clean when the candidate is installed or published.
    let expectedEpoch: ObservationCatalogEpoch

    /// Creates a candidate whose expected epoch is the identity's proof epoch.
    init(identity: ObservationCertifiedRelationIdentity) {
        self.identity = identity
        expectedEpoch = identity.epoch
    }
}

/// Captures exact public column metadata needed by later read and key-domain proof.
struct ObservationRelationColumnFacts: Hashable, Sendable {
    /// The exact case-sensitive metadata column name.
    let columnName: String
    /// The native DuckDB type spelling returned by public metadata.
    let dataType: String
    /// Whether public metadata reports a column default or generated expression in its default field.
    let hasDefault: Bool
    /// Whether DuckDB marks the column as generated.
    let isGenerated: Bool
    /// The exact generated expression when public metadata provides one.
    let generationExpression: String?
    /// Whether public metadata reports the column as nullable.
    let isNullable: Bool
    /// The one-based native metadata column ordinal.
    let columnIndex: UInt64
}

/// Immutable relation identity and effect facts from one public metadata snapshot.
struct ObservationRelationFacts: Sendable, Hashable {
    /// The certified epoch and database/schema/table OID identity.
    let identity: ObservationCertifiedRelationIdentity
    /// Column facts keyed by exact public metadata column name.
    let columnsByName: [String: ObservationRelationColumnFacts]
    /// The public DuckDB catalog type spelling.
    let catalogType: String
    /// Whether public table metadata marks this relation internal.
    let isInternal: Bool
    /// Whether public table metadata marks this relation temporary.
    let isTemporary: Bool
    /// Whether the relation was returned by `duckdb_tables()` as a native base-table entry.
    let isBaseTable: Bool
    /// Whether all required public column facts and ordinals were complete and unambiguous.
    let columnFactsAreComplete: Bool
    /// The number of public trigger rows targeting this relation.
    let triggerCount: UInt64
    /// The public CHECK constraint count for this relation.
    let checkConstraintCount: UInt64
    /// Whether public table metadata reports a primary key.
    let hasPrimaryKey: Bool
    /// The public index count for this relation.
    let indexCount: UInt64

    /// Creates one immutable set of metadata facts without interpreting key domains.
    init(
        identity: ObservationCertifiedRelationIdentity,
        columnsByName: [String: ObservationRelationColumnFacts],
        catalogType: String,
        isInternal: Bool,
        isTemporary: Bool,
        isBaseTable: Bool,
        columnFactsAreComplete: Bool,
        triggerCount: UInt64,
        checkConstraintCount: UInt64,
        hasPrimaryKey: Bool,
        indexCount: UInt64
    ) {
        self.identity = identity
        self.columnsByName = columnsByName
        self.catalogType = catalogType
        self.isInternal = isInternal
        self.isTemporary = isTemporary
        self.isBaseTable = isBaseTable
        self.columnFactsAreComplete = columnFactsAreComplete
        self.triggerCount = triggerCount
        self.checkConstraintCount = checkConstraintCount
        self.hasPrimaryKey = hasPrimaryKey
        self.indexCount = indexCount
    }

    /// Reports whether a persistent, non-internal native DuckDB base-table identity was established.
    var readEligibility: Bool {
        catalogType == "duckdb" && !isInternal && !isTemporary && isBaseTable
    }

    /// Reports whether every D3 mutation-effect exclusion is publicly known and source-proven safe.
    var mutationEffectEligibility: Bool {
        readEligibility
            && columnFactsAreComplete
            && triggerCount == 0
            && checkConstraintCount == 0
            && columnsByName.values.allSatisfy { !$0.hasDefault && !$0.isGenerated && $0.generationExpression == nil }
    }

    /// Hashes column facts in exact-name order so dictionary iteration does not affect identity.
    func hash(into hasher: inout Hasher) {
        hasher.combine(identity)
        hasher.combine(catalogType)
        hasher.combine(isInternal)
        hasher.combine(isTemporary)
        hasher.combine(isBaseTable)
        hasher.combine(columnFactsAreComplete)
        hasher.combine(triggerCount)
        hasher.combine(checkConstraintCount)
        hasher.combine(hasPrimaryKey)
        hasher.combine(indexCount)
        for columnName in columnsByName.keys.sorted() {
            hasher.combine(columnName)
            hasher.combine(columnsByName[columnName])
        }
    }
}
