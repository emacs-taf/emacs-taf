# ETAF DB

[中文](README.zh-CN.md)

`etaf-db` provides database backends for the ETAF framework. SQLite is the only
currently implemented backend. It adapts Emacs' built-in SQLite support to
`etaf-data-source`; `etaf-data` owns Data Controllers and reactive data state.

## Installation and use

Requires Emacs 29.1 or later with SQLite support, `etaf` 0.3.27+, and
`etaf-data` 0.1.0+.
For a checkout, add the repository root and ETAF's dependency roots to `load-path`,
then use `(require 'etaf-db)`. Package archives include the root entry and `lisp/`.
[`etaf-db.el`](etaf-db.el) documents the supported API under the `etaf-db-*`
prefix.

```elisp
(require 'etaf-db)

(let* ((table (etaf-db-table
               'items
               (list (etaf-db-column :id "id" :type 'integer :primary t)
                     (etaf-db-column :name "name" :type 'text))
               :id))
       (database (etaf-db-database "~/items.sqlite" table)))
  (etaf-db-initialize database)
  (let ((controller (etaf-data-controller
                     (etaf-db-source database) :auto-load t)))
    (unwind-protect
        (message "%S" (etaf-value (etaf-data-items controller)))
      (etaf-data-stop controller))))
```

The SQLite backend owns schema validation, short-lived connections, pagination,
queries and synchronous mutations. Its source uses the existing ETAF Data Source
contract. There is no separate database controller, ORM or backend dispatch protocol.
Non-database integrations can implement the same source contract independently.

See [the SQLite backend chapter](https://etaf.top/sqlite-backend/) of the ETAF Reference Manual for supported queries, writes, commit certainty and lifecycle.

## Development

Run `make setup-hooks` after cloning. `make structure-check` is the fast structure
and API boundary gate. `make check EMACS=/path/to/emacs` adds compilation,
entry validation and auto-discovered `ert-deftest` scenarios under `tests/`
using the load-path configuration in [tests/acceptance.json](tests/acceptance.json).
`make test` runs those same correctness scenarios. GUI and performance acceptance
use the consuming examples' separate workflows.
