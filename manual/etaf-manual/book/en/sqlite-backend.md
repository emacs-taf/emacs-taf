# SQLite Backend

ETAF DB provides the SQLite persistence layer for ETAF applications and frameworks. It offers both a persistent WAL connection pool with declarative multi-table schemas, composite primary keys, secondary indexes, ordered `PRAGMA user_version` migrations, FTS5 full-text search, nested savepoint transactions, and a structured parameterized query engine, and a single-table descriptor layer (`etaf-db-source`) adapting SQLite to the `etaf-data-source` contract with short connections and commit-certainty outcomes. This chapter defines pooled handles, multi-table schemas, transactions and queries, single-table descriptors, initialization, Data Source adapters, and error conditions. [Data Sources](data-sources.md) defines the contract the sources implement; [Data Controllers](data-controllers.md) and [Reconciliation](reconciliation.md) define the consumers and the certainty envelope. [Installation, Loading and Building](installation-and-loading.md) covers the build-time requirements of Emacs itself.

## The storage model

<!-- index: SQLite; semantic column; physical name; primary key; short connection -->

A database description is three layers: a column declares a semantic ID, a physical SQL name, a type and its nullability; a table declares its ID, its columns and the optional semantic primary key; a database joins a file path with a table. The semantic IDs are the keys of everything the application sees — loaded rows, query fields, mutation payloads and the source's `:item-key` — while the physical names exist only inside the generated SQL. A physical name is validated once when the column is declared and then quoted; it never comes from a runtime query, so a value can never become SQL text.

A column type is one of `integer`, `real`, `text`, `blob` or `any`. The table's primary key is what makes a table writable and gives selection its identity: `insert`, `replace`, `update`, `upsert` and `delete` require it, and a table without one rejects mutations. Declaring a database performs no I/O; only initialization and the source's operations touch the file. Each operation opens a connection, runs, and closes it, so a long-lived application never holds a stale handle and a controller remains the owner of reactive state and lifecycle.

## Declaring storage

<!-- index: etaf-db-column; etaf-db-table; etaf-db-database -->

#### Function: etaf-db-column (id sql-name &key (type 'any) nullable primary)

Declare a SQLite column with semantic ID and physical SQL-NAME.

**Arguments.** ID is a stable scalar — a symbol, string or integer — used as the field's key in rows, queries and payloads. SQL-NAME is the physical column name, a string matching `[A-Za-z_][A-Za-z0-9_]*`. TYPE is one of `integer`, `real`, `text`, `blob` or `any` (the default). NULLABLE allows SQL NULL values. PRIMARY marks the column as the table's SQL primary key; name the same ID as the table's PRIMARY-KEY so the source knows the identity.

**Semantics.** All declarations are validated here, once: an unusable ID, an unsafe SQL-NAME or an unsupported TYPE signals before any file is touched. The column value is the validated description; it is not yet part of a table.

**Returns.** The column description.

**Errors.** `error→ etaf-db-schema-error` with a message naming the violation when ID is not a stable scalar, SQL-NAME is not a safe identifier, or TYPE is not one of the five types.

**Example.** `(etaf-db-column :id "id" :type 'integer :primary t)` declares an integer identity column whose semantic key is `:id`.

**See also.** `etaf-db-table`, `etaf-db-database`.

#### Function: etaf-db-table (id columns &optional primary-key)

Declare table ID from COLUMNS and optional PRIMARY-KEY semantic ID.

**Arguments.** ID is a symbol or string naming the table; it becomes the physical table name. COLUMNS is a non-empty list of column descriptions. PRIMARY-KEY is the semantic ID of the identity column.

**Semantics.** The declaration validates the whole set at once: column IDs and physical names must each be unique, with physical names compared case-insensitively. PRIMARY-KEY must name one of the columns; it marks that column primary and non-null and becomes the identity the source uses for mutations and selection. Without a primary key the table is readable but not writable.

**Returns.** The table description.

**Errors.** `error→ etaf-db-schema-error` when ID is not a symbol or string, COLUMNS is empty or contains an invalid column, a semantic ID or physical name repeats, or PRIMARY-KEY names no declared column.

**Example.** `(etaf-db-table 'notes (list (etaf-db-column :id "id" :type 'integer :primary t) (etaf-db-column :title "title" :type 'text)) :id)` declares a writable table.

**See also.** `etaf-db-column`, `etaf-db-source`.

#### Function: etaf-db-database (file table)

Describe SQLite FILE using typed TABLE metadata.

**Arguments.** FILE is the nonempty path of the database file. TABLE is a table description.

**Semantics.** The path is expanded to an absolute name; no file or directory is created and no connection is opened. The description is the value `etaf-db-initialize` creates the storage for and `etaf-db-source` serves.

**Returns.** The database description.

**Errors.** `error→ etaf-db-schema-error` when FILE is not a nonempty string or TABLE is not a table description.

## Initializing the database

<!-- index: etaf-db-initialize; schema upgrade; nullable column migration -->

#### Function: etaf-db-initialize (database)

Create DATABASE's table if it does not exist and return DATABASE.

**Arguments.** DATABASE is a database description.

**Semantics.** Initialization opens a short-lived connection, creating the file's directory when needed, and runs `CREATE TABLE IF NOT EXISTS` with the declared columns, types, primary key and nullability. When the table already exists it reconciles the descriptor against the physical schema: a column the descriptor has gained is added in place with `ALTER TABLE` as long as it is nullable, so old rows read back with SQL NULL. A missing primary column or a missing declared non-nullable column cannot be added safely and signals instead, so the application migrates deliberately rather than running against a half-matching table. Initialization is idempotent and may be called on every start.

**Returns.** DATABASE.

**Errors.** `error→ etaf-db-schema-error` when an existing table lacks its primary or a declared non-nullable column, with a message naming the column and the migration hint; `error→ etaf-db-unavailable` when the running Emacs has no SQLite support.

**See also.** `etaf-db-database`, `etaf-db-source`.

## The SQLite Data source

<!-- index: etaf-db-source; query; mutation; upsert; transaction; commit certainty -->

#### Function: etaf-db-source (database)

Return an `etaf-data-source` backed by DATABASE.

**Arguments.** DATABASE is a database description.

**Semantics.** The returned source exposes `:load`, `:mutate` and `:mutate-batch`, its primary key as the `:item-key` selection identity when the table declares one, and the provider name `sqlite`. Loading accepts equality queries as a plist or alist over semantic column IDs, counts the matching rows for `:total`, applies `LIMIT` and `OFFSET` for the page, orders by the primary key when there is one, and converts each row to a plist keyed by the semantic IDs. A query that is neither a plist nor an alist, or that names a column the table does not have, signals `etaf-db-error`; the generated SQL only ever names declared columns, and values are bound, never interpolated.

The mutations are `insert`, `replace`, `update`, `upsert` and `delete`. `insert` writes the payload's present fields; `replace` and `update` require the primary key and at least one field and fail when no row matches; `upsert` inserts the row or updates the existing one with the same primary key, which is the natural way to make the store match a record; `delete` takes the identity value or a payload containing the primary key and does not fail when no row matches. A mutation result carries the operation, the affected row count, and the identity for `insert` and `upsert`. Mutations require the table's primary key.

Every single `:mutate` call returns a commit-certainty outcome envelope: `committed` with `:result` and an opaque reconciliation token, `rolled-back` when the body failed and the rollback succeeded, and `external-unknown` when a commit, rollback or connection close leaves the outcome undetermined — in which case the original condition is in `:error`. `:mutate-batch` applies a list of `(OPERATION PAYLOAD)` pairs in one transaction and returns their results in order: a signaled operation rolls the whole batch back and is re-signaled, so no partial batch is committed. Every operation uses its own short connection; the controller still owns reactive state, publication and lifecycle.

**Returns.** A Data source ready for `etaf-data-controller`.

**Errors.** `error→ wrong-type-argument` when DATABASE is not a database description; `error→ etaf-db-error` for a malformed query or payload, an unknown query column, an unsupported operation, or a `replace`/`update` with no matching row; `error→ etaf-db-schema-error` when the table has no primary key and a mutation is attempted; `error→ etaf-db-unavailable` when Emacs has no SQLite support; `error→ etaf-db-commit-unknown` when a batch or single mutation's commit outcome is unknown.

**Example.** `(etaf-db-source (etaf-db-database "/tmp/notes.sqlite" table))` is the source a controller reads and writes; `(etaf-data-source-load-page source '(:done 0) 1 20)` reads one filtered page.

**See also.** `etaf-db-database`, `etaf-data-controller`, `etaf-db-commit-unknown`.

## Pooled connections

<!-- index: etaf-db-open; etaf-db-close; WAL connection pool; database handle -->

Applications that own multiple tables, run nested transactions, or query SQLite directly open a pooled handle through `etaf-db-open`. File-backed handles are shared by canonical expanded path and configured with `PRAGMA busy_timeout = 5000`, `PRAGMA journal_mode = WAL`, `PRAGMA synchronous = NORMAL`, and `PRAGMA foreign_keys = ON`. `:memory:` opens an isolated in-memory handle per call tracked in the pool so `etaf-db-close-all` releases every handle cleanly. Closed or externally replaced file handles reopen automatically on next use.

#### Function: etaf-db-available-p ()

Return non-nil when this Emacs build provides native SQLite support.

**Returns.** `t` when `sqlite-available-p` succeeds, nil otherwise.

**See also.** `etaf-db-open`, `etaf-db-unavailable`.

#### Function: etaf-db-open (file &optional schema)

Open or reuse a pooled WAL SQLite connection for FILE and return a database handle.

**Arguments.** FILE is a file path string or `:memory:`. Optional SCHEMA is a registered schema name or schema specification from `etaf-db-define-schema`.

**Semantics.** Creates parent directories for file-backed databases when needed, opens or reuses the pooled connection, configures WAL and foreign-key pragmas, and initializes or migrates SCHEMA inside a transaction when supplied.

**Returns.** A database handle.

**Errors.** `error→ etaf-db-unavailable` when Emacs lacks SQLite support; `error→ etaf-db-schema-error` when FILE or SCHEMA is invalid or the stored `PRAGMA user_version` is newer than the declared schema version.

**See also.** `etaf-db-define-schema`, `etaf-db-close`, `etaf-db-table-source`.

#### Function: etaf-db-handle-p (object)

Return non-nil when OBJECT is a pooled database handle returned by `etaf-db-open`.

**Returns.** `t` when OBJECT is a database handle, nil otherwise.

#### Function: etaf-db-handle-file (db)

Return the canonical expanded file path string or `:memory:` for database handle DB.

**Returns.** A path string or `:memory:`.

#### Function: etaf-db-open-p (db-or-path)

Return non-nil when DB-OR-PATH currently holds an open pooled SQLite connection.

**Arguments.** DB-OR-PATH is a database handle, a single-table database descriptor, or a file path string.

**Returns.** `t` when an open connection exists in the pool, nil otherwise.

#### Function: etaf-db-pool-size ()

Return the number of open SQLite connections currently held in the pool.

**Returns.** A non-negative integer.

#### Function: etaf-db-close (db-or-path)

Close any pooled SQLite connection associated with DB-OR-PATH.

**Arguments.** DB-OR-PATH is a database handle, a single-table database descriptor, or a file path string.

**Returns.** Non-nil when a connection was closed, nil when none was open.

**See also.** `etaf-db-open`, `etaf-db-close-all`.

#### Function: etaf-db-close-all ()

Close every pooled SQLite connection (both file-backed and `:memory:`) and clear the pool.

**Returns.** The integer count of connections closed.

**See also.** `etaf-db-close`, `etaf-db-pool-size`.

## Declarative multi-table schemas and migrations

<!-- index: etaf-db-define-schema; etaf-db-schema-version; etaf-db-table-source; FTS5; user_version migration -->

Multi-table schemas declare tables, composite primary keys, foreign-key references, secondary indexes, external-content FTS5 virtual tables with automatic sync triggers, and ordered `PRAGMA user_version` migrations in one place.

#### Function: etaf-db-define-schema (name &key (version 1) tables migrations)

Define and register a multi-table SQLite schema named NAME.

**Arguments.** NAME is a symbol identifying the schema. VERSION is a positive integer stored in `PRAGMA user_version` (default `1`). TABLES is a list of table specs declaring columns, single or composite `:primary-key`, `:indexes`, and optional `:fts` full-text search columns. MIGRATIONS is an ordered alist of `(TARGET-VERSION . FN-OR-SQL-LIST)` entries executed inside a transaction when upgrading existing databases.

**Semantics.** Validates all identifiers, primary keys, indexes, and FTS5 column references eagerly. Brand-new databases initialize directly at VERSION; existing databases at an older version execute matching migrations in ascending order before recording VERSION; databases newer than VERSION signal `etaf-db-schema-error`.

**Returns.** The registered schema specification.

**Errors.** `error→ etaf-db-schema-error` for invalid schema, table, column, index, or FTS5 definitions.

**See also.** `etaf-db-open`, `etaf-db-schema-version`, `etaf-db-fts-search`.

#### Function: etaf-db-schema-version (db)

Return the integer `PRAGMA user_version` currently stored in DB.

**Returns.** A non-negative integer.

**See also.** `etaf-db-define-schema`, `etaf-db-open`.

#### Function: etaf-db-table-columns (db table)

Return the list of existing physical column names of TABLE in DB, or nil when TABLE does not exist.

**Returns.** A list of column name strings, or nil.

**See also.** `etaf-db-define-schema`, `etaf-db-select`.

#### Function: etaf-db-table-source (db table)

Return an `etaf-data-source` over TABLE in pooled handle DB.

**Arguments.** DB is a database handle from `etaf-db-open` with a declared schema; TABLE is a table name symbol or string in that schema.

**Semantics.** Adapts the declared table to the Data Source contract (`:load`, `:mutate`, `:mutate-batch`, and `:item-key`) over DB's pooled connection without closing DB on each call.

**Returns.** A Data source ready for `etaf-data-controller`.

**See also.** `etaf-db-open`, `etaf-db-source`, `etaf-data-controller`.

## Transactions, structured queries and FTS5 search

<!-- index: etaf-db-with-transaction; etaf-db-select; etaf-db-upsert; etaf-db-fts-search; structured where AST -->

All query and write helpers validate table and column identifiers against the declared schema and bind runtime values strictly through parameterized `?` placeholders.

#### Macro: etaf-db-with-transaction (db &rest body)

Execute BODY inside a SQLite transaction on DB with nested `SAVEPOINT` support.

**Semantics.** Starts an `IMMEDIATE` transaction at nesting depth 0 and allocates named `SAVEPOINT`s for nested calls. Normal exit commits the outermost transaction or releases the inner savepoint; any error, quit, or non-local exit rolls back (and releases nested savepoints) before propagating.

**Returns.** The value of the last form in BODY.

**See also.** `etaf-db-open`, `etaf-db-insert`, `etaf-db-upsert`.

#### Function: etaf-db-select (db table &key where columns order-by limit offset group-by distinct)

Select rows from TABLE on DB as a list of semantic plists.

**Arguments.** WHERE is an optional structured predicate AST supporting `=`, `!=`, `<`, `<=`, `>`, `>=`, `in`, `between`, `like`, `is-null`, `not-null`, `and`, `or`, and `not`. COLUMNS selects a subset of declared columns; ORDER-BY specifies `(COLUMN . asc|desc)` ordering clauses; LIMIT and OFFSET bound pagination; GROUP-BY groups rows by declared columns; DISTINCT removes duplicate rows when non-nil.

**Returns.** A list of row plists keyed by semantic column IDs.

**Errors.** `error→ etaf-db-error` for malformed ASTs or undeclared tables and columns.

**See also.** `etaf-db-select-one`, `etaf-db-count`, `etaf-db-fts-search`.

#### Function: etaf-db-select-one (db table &key where columns order-by)

Select the first row from TABLE on DB matching WHERE as a plist, or nil when no row matches.

**Returns.** A semantic row plist, or nil.

**See also.** `etaf-db-select`, `etaf-db-count`.

#### Function: etaf-db-count (db table &key where)

Return the integer count of rows in TABLE on DB matching optional WHERE AST.

**Returns.** A non-negative integer.

**See also.** `etaf-db-select`, `etaf-db-delete`.

#### Function: etaf-db-insert (db table row)

Insert ROW (a plist, alist, or hash table) into TABLE on DB.

**Returns.** The integer count of affected rows.

**See also.** `etaf-db-upsert`, `etaf-db-update`, `etaf-db-with-transaction`.

#### Function: etaf-db-upsert (db table row &key conflict-columns)

Insert ROW into TABLE on DB, or update the existing row on primary-key conflict (single or composite) or explicit CONFLICT-COLUMNS.

**Returns.** The integer count of affected rows.

**See also.** `etaf-db-insert`, `etaf-db-update`.

#### Function: etaf-db-update (db table row &key where)

Update declared columns from ROW in TABLE on DB matching WHERE (or matching ROW's primary key when WHERE is nil).

**Returns.** The integer count of affected rows.

**See also.** `etaf-db-upsert`, `etaf-db-delete`.

#### Function: etaf-db-delete (db table &key where)

Delete rows from TABLE on DB matching optional WHERE AST.

**Returns.** The integer count of affected rows.

**See also.** `etaf-db-update`, `etaf-db-count`.

#### Function: etaf-db-fts-search (db table query &key where columns limit offset literal snippet-column)

Run an FTS5 full-text search on TABLE's declared `:fts` index for QUERY, ranked by `bm25`.

**Arguments.** QUERY is the search text; pass `:literal t` to quote user tokens safely as FTS5 literals. WHERE, COLUMNS, LIMIT and OFFSET refine and paginate matches. Optional SNIPPET-COLUMN populates `:_snippet` with highlighted match snippets.

**Returns.** A list of row plists carrying `:_rank` and optional `:_snippet`.

**See also.** `etaf-db-fts-rebuild`, `etaf-db-define-schema`, `etaf-db-select`.

#### Function: etaf-db-fts-rebuild (db table)

Rebuild TABLE's declared FTS5 virtual table index from current table rows.

**Returns.** Non-nil on completion.

**See also.** `etaf-db-fts-search`, `etaf-db-define-schema`.

#### Function: etaf-db-exec (db sql &optional params)

Execute parameterized SQL statement SQL with optional PARAMS list on DB's pooled connection.

**Semantics.** Escape hatch for DDL, complex statements, or migrations that exceed the structured helpers while staying inside the pooled handle contract.

**Returns.** The integer count of affected rows.

**See also.** `etaf-db-query-raw`, `etaf-db-with-transaction`.

#### Function: etaf-db-query-raw (db sql &optional params)

Execute parameterized SQL query SQL with optional PARAMS list on DB's pooled connection and return raw rows as a list of lists.

**Semantics.** Escape hatch for custom joins, aggregates, or PRAGMA inspections without exposing raw `sqlite-*` handles.

**Returns.** A list of row lists.

**See also.** `etaf-db-exec`, `etaf-db-select`.

## Errors and recovery

<!-- index: etaf-db-error; etaf-db-schema-error; etaf-db-unavailable; etaf-db-commit-unknown -->

#### Error: etaf-db-error

Invalid ETAF DB operation.

**Semantics.** Signals that an operation cannot be carried out: a query that is not a plist or alist, a query field the table does not declare, an unsupported mutation operation, a payload without the primary key or without any field, or a `replace`/`update` that matched no row. Catch it with `condition-case`; failed calls do not return a value. It is the parent of the three more specific conditions below.

**Recovery.** A failed read leaves the data untouched. A failed mutation is rolled back by its transaction, so the table keeps its previous rows; fix the query or payload and run it again.

**See also.** `etaf-db-source`, `etaf-db-schema-error`, `etaf-db-commit-unknown`.

#### Error: etaf-db-schema-error

Invalid ETAF DB schema. Its parent condition is `etaf-db-error`.

**Semantics.** Signals that a description is invalid — an unusable column ID, an unsafe physical name, an unsupported type, a duplicate ID or name, an unknown primary key — or that an existing table does not match the descriptor, as during initialization. Nothing is created or altered when a declaration is rejected, and a half-matching table is never silently accepted.

**Recovery.** Fix the declaration, or migrate the existing table deliberately: a gained nullable column is added by initialization, while a missing primary or non-nullable column needs an explicit migration before the descriptor fits.

**See also.** `etaf-db-column`, `etaf-db-table`, `etaf-db-initialize`.

#### Error: etaf-db-unavailable

SQLite is unavailable. Its parent condition is `etaf-db-error`.

**Semantics.** Signals when the running Emacs was built without SQLite support and an operation needs a connection. Describing columns, tables and databases performs no such check, because it touches no file.

**Recovery.** Use an Emacs with SQLite support. The package's build instructions describe the native requirements ([Installation, Loading and Building](installation-and-loading.md)).

**See also.** `etaf-db-initialize`, `etaf-db-source`.

#### Error: etaf-db-commit-unknown

SQLite commit outcome is unknown. Its parent condition is `etaf-db-error`.

**Semantics.** Signals when a transaction's commit, its rollback or the closing of its connection left the outcome undetermined, so the backend cannot say whether the write took effect. The data includes the failure phase and the underlying condition. Catch it with `condition-case`; failed calls do not return a value.

**Recovery.** Do not assume a rollback: read the table back, and let reconciliation settle the page. A committed write whose refresh failed can be retried as a read, not as a write.

**See also.** `etaf-db-source`, [Reconciliation](reconciliation.md).

| Failure | What remains |
| --- | --- |
| A declaration is invalid | `etaf-db-schema-error`; nothing is created or altered |
| Initialization finds a missing primary or non-nullable column | `etaf-db-schema-error`; the table is left as it was |
| A query names an unknown column or is not a plist/alist | `etaf-db-error`; no SQL runs |
| A mutation payload lacks the required fields | `etaf-db-error`; the transaction rolls back |
| `replace` or `update` matches no row | `etaf-db-error`; the transaction rolls back |
| A batch operation signals | The whole batch rolls back; the condition is re-signaled |
| A commit, rollback or close is uncertain | `etaf-db-commit-unknown`; the caller reads the table back instead of assuming |
| Emacs lacks SQLite | `etaf-db-unavailable`; no file is touched |
