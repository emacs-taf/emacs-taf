# ETAF DB Architecture

This document is the maintainer contract for `etaf-db`.  It explains ownership,
module boundaries, connection pooling, schema lifecycle, transactions, queries,
and the `etaf-data-source` contract.  The authoritative public API list is the
Commentary of [`../etaf-db.el`](../etaf-db.el).

## 1. Responsibility and module DAG

`etaf-db` owns SQLite persistence for ETAF packages and applications so no
consumer touches raw `sqlite-*` primitives directly.  It is split into four
strictly acyclic implementation modules:

```text
etaf-db-conn.el    -> errors, SQL identifier validation, WAL connection pool
       ↓
etaf-db-schema.el  -> multi-table schemas, composite PKs, indexes, FTS5, user_version migrations
       ↓
etaf-db-query.el   -> nested SAVEPOINT transactions, :where AST compiler, CRUD, FTS5 search, raw escape hatch
       ↓
etaf-db-store.el   -> v1 single-table etaf-data-source contract + v2 etaf-db-table-source adapter
```

`etaf-db` depends only on Emacs' built-in `sqlite` module and on `etaf-data`
(over `etaf`) for the Data Source contract.  Reactive UI state, Data
Controllers, and application caches stay outside `etaf-db`.

## 2. Persistent WAL connection pool (`etaf-db-conn.el`)

- File-backed connections opened via `etaf-db-open` are pooled by canonical
  expanded file path; `:memory:` opens an isolated handle per call tracked in
  the pool so `etaf-db-close-all` releases every handle with zero leaks.
- Every newly opened connection applies safe pragmas:
  `PRAGMA busy_timeout = 5000`, `PRAGMA journal_mode = WAL`,
  `PRAGMA synchronous = NORMAL`, and `PRAGMA foreign_keys = ON`.
- Closed or externally deleted/replaced file handles auto-reopen transparently
  on next use.  `etaf-db-close`, `etaf-db-close-all`, `etaf-db-open-p`, and
  `etaf-db-pool-size` govern handle lifecycle and leak checks.

## 3. Multi-table schemas, migrations & FTS5 (`etaf-db-schema.el`)

`etaf-db-define-schema` declares a named versioned schema with:

- multiple tables with single or composite `:primary-key`, optional defaults,
  uniqueness, and `:references` foreign keys;
- secondary `:indexes` with per-column `asc`/`desc` ordering and optional
  `:unique`;
- external-content `:fts` FTS5 virtual tables (`content='table'`,
  `content_rowid='rowid'`) with automatic `AFTER INSERT`, `AFTER DELETE`, and
  `AFTER UPDATE` sync triggers plus `etaf-db-fts-rebuild`;
- ordered `:migrations` keyed by target `PRAGMA user_version`, running inside
  a single schema transaction when upgrading existing databases.  Brand-new
  databases initialize directly at the declared version; databases newer than
  the declared version signal `etaf-db-schema-error`.

## 4. Transactions & structured query engine (`etaf-db-query.el`)

- `etaf-db-with-transaction` starts an `IMMEDIATE` transaction at depth 0 and
  uses named `SAVEPOINT`s for nested calls, committing/releasing on normal exit
  and rolling back (plus releasing savepoints) on error, quit, or non-local
  exit.
- `etaf-db-select`, `etaf-db-select-one`, `etaf-db-count`, `etaf-db-insert`,
  `etaf-db-upsert`, `etaf-db-update`, `etaf-db-delete`, and `etaf-db-fts-search`
  compile structured `:where` ASTs (`=`, `!=`, `<`, `<=`, `>`, `>=`, `in`,
  `between`, `like`, `is-null`, `not-null`, `and`, `or`, `not`) to 100%
  parameterized `?` SQL with validated schema identifiers.
- `etaf-db-exec` and `etaf-db-query-raw` provide parameterized escape hatches
  for complex joins, aggregates, or PRAGMAs without exposing raw `sqlite-*`.

## 5. Data Source contract (`etaf-db-store.el`)

- Single-table v1 descriptors (`etaf-db-column`, `etaf-db-table`,
  `etaf-db-database`, `etaf-db-initialize`, `etaf-db-source`) retain their
  short-lived connection and commit-certainty (`committed`, `rolled-back`,
  `external-unknown`) contract for full backward compatibility.
- `etaf-db-table-source` exposes any table of a v2 pooled handle as an
  `etaf-data-source`.
