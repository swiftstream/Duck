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

/// One scalar value whose Swift storage exactly matches a supported DuckDB key type.
enum ObservationKeyScalar: Hashable, Sendable {
    /// A native DuckDB UUID value.
    case uuid(UUID)
    /// An exact signed eight-bit integer value.
    case int8(Int8)
    /// An exact signed sixteen-bit integer value.
    case int16(Int16)
    /// An exact signed thirty-two-bit integer value.
    case int32(Int32)
    /// An exact signed sixty-four-bit integer value.
    case int64(Int64)
    /// An exact unsigned eight-bit integer value.
    case uint8(UInt8)
    /// An exact unsigned sixteen-bit integer value.
    case uint16(UInt16)
    /// An exact unsigned thirty-two-bit integer value.
    case uint32(UInt32)
    /// An exact unsigned sixty-four-bit integer value.
    case uint64(UInt64)

    /// Creates a key value only for the frozen exact Swift-storage/native-type pair.
    init?(value: Value, dataType: String) {
        switch (value.storage, dataType) {
        case (.uuid(let value), "UUID"):
            self = .uuid(value)
        case (.int8(let value), "TINYINT"):
            self = .int8(value)
        case (.int16(let value), "SMALLINT"):
            self = .int16(value)
        case (.int32(let value), "INTEGER"):
            self = .int32(value)
        case (.int64(let value), "BIGINT"):
            self = .int64(value)
        case (.uint8(let value), "UTINYINT"):
            self = .uint8(value)
        case (.uint16(let value), "USMALLINT"):
            self = .uint16(value)
        case (.uint32(let value), "UINTEGER"):
            self = .uint32(value)
        case (.uint64(let value), "UBIGINT"):
            self = .uint64(value)
        default:
            return nil
        }
    }
}

/// Identifies one metadata-certified key column by its exact name, ordinal, and native type.
struct ObservationCertifiedKeyColumn: Hashable, Sendable {
    /// The exact case-sensitive metadata column name.
    let columnName: String
    /// The one-based native metadata column ordinal.
    let columnIndex: UInt64
    /// The exact native metadata type spelling.
    let dataType: String
}

/// Holds bounded, complete exact-value sets for one or more certified relation columns.
struct ObservationKeyDomains: Hashable, Sendable {
    /// The maximum number of restricted columns in one dependency or impact.
    static let maximumRestrictedColumns = 8
    /// The maximum number of distinct exact values in one column domain.
    static let maximumValuesPerColumn = 8
    /// The maximum number of distinct exact values across all column domains.
    static let maximumTotalValues = 16

    /// Exact values keyed by their full certified metadata column identity.
    let valuesByColumn: [ObservationCertifiedKeyColumn: Set<ObservationKeyScalar>]

    /// Creates non-empty domains only when every exact-value cap remains satisfied.
    init?(valuesByColumn: [ObservationCertifiedKeyColumn: Set<ObservationKeyScalar>]) {
        guard !valuesByColumn.isEmpty,
              valuesByColumn.count <= Self.maximumRestrictedColumns,
              valuesByColumn.values.allSatisfy({ !$0.isEmpty && $0.count <= Self.maximumValuesPerColumn }) else {
            return nil
        }
        let totalValues = valuesByColumn.values.reduce(into: 0) { total, values in
            total += values.count
        }
        guard totalValues <= Self.maximumTotalValues else {
            return nil
        }
        self.valuesByColumn = valuesByColumn
    }

    /// Reports whether these complete domains prove at least one shared column disjoint.
    func isDisjoint(from other: Self) -> Bool {
        for (column, values) in valuesByColumn {
            guard let otherValues = other.valuesByColumn[column] else {
                continue
            }
            if values.isDisjoint(with: otherValues) {
                return true
            }
        }
        return false
    }
}

/// Carries one certified relation proof from a prepared observation or ordinary mutation.
struct ObservationRelationCandidate: Hashable, Sendable {
    /// The complete native identity certified by the metadata snapshot.
    let identity: ObservationCertifiedRelationIdentity
    /// The epoch whose proof must still be clean when the candidate is installed or published.
    let expectedEpoch: ObservationCatalogEpoch
    /// Complete exact key domains, or `nil` for the D4 certified relation-whole form.
    let keyDomains: ObservationKeyDomains?

    /// Creates a candidate whose expected epoch is the identity's proof epoch.
    init(
        identity: ObservationCertifiedRelationIdentity,
        keyDomains: ObservationKeyDomains? = nil
    ) {
        self.identity = identity
        expectedEpoch = identity.epoch
        self.keyDomains = keyDomains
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
