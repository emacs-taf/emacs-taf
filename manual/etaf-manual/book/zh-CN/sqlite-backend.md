# SQLite 后端

ETAF DB 为 ETAF 应用与框架提供 SQLite 持久化层。它既提供持久 WAL 连接池、声明式多表 schema（支持复合主键、二级索引、有序 `PRAGMA user_version` 迁移与 FTS5 全文检索）、嵌套 savepoint 事务与结构化参数查询引擎，也保留单表描述符与 `etaf-db-source` 契约，以短连接和提交确定度信封把 SQLite 接到 `etaf-data-source`。本章定义连接池句柄、多表 schema、事务与查询、单表描述符、初始化、Data Source 适配器与错误条件。[Data Source](data-sources.md)定义 source 实现的契约；[Data Controller](data-controllers.md)与[和解](reconciliation.md)定义消费者与确定度信封。[安装、加载与构建](installation-and-loading.md)讲 Emacs 自身的构建依赖。

## 存储模型

<!-- index: SQLite; 语义列; 物理名; 主键; 短连接 -->

数据库描述分三层：column 声明语义 ID、物理 SQL 名、类型与可空性；table 声明它的 ID、列与可选语义主键；database 把文件路径与 table 连起来。语义 ID 是应用看到的一切的键——加载的行、查询字段、变更载荷与 source 的 `:item-key`——物理名只存在于生成的 SQL 里。物理名在声明列时校验一次然后被引号包裹；它绝不来自运行时查询，因此值永远不会变成 SQL 文本。

列类型是 `integer`、`real`、`text`、`blob` 或 `any` 之一。table 的主键让表可写并给选择提供身份：`insert`、`replace`、`update`、`upsert` 与 `delete` 都需要它，没有主键的表拒绝变更。描述数据库不产生 I/O；只有初始化与 source 的操作会碰文件。每次操作打开一条连接、运行、关闭，因此长驻应用不会持有过期的句柄，Controller 仍是响应式状态与生命周期的所有者。

## 声明存储

<!-- index: etaf-db-column; etaf-db-table; etaf-db-database -->

#### Function: etaf-db-column (id sql-name &key (type 'any) nullable primary)

声明一个带语义 ID 与物理 SQL-NAME 的 SQLite 列。

**参数。** ID 是稳定的标量（符号、字符串或整数），作为该字段在行、查询与载荷里的键。SQL-NAME 是物理列名，匹配 `[A-Za-z_][A-Za-z0-9_]*` 的字符串。TYPE 是 `integer`、`real`、`text`、`blob` 或 `any`（默认）之一。NULLABLE 允许 SQL NULL。PRIMARY 把该列标为表的 SQL 主键；让同一个 ID 也作为 table 的 PRIMARY-KEY，source 才知道身份。

**语义。** 所有声明在这里一次性校验：不可用的 ID、不安全的 SQL-NAME 或不支持的类型，在碰任何文件之前就抛出。列值就是校验过的描述；它还没有进入任何表。

**返回。** 列描述。

**错误。** ID 不是稳定标量、SQL-NAME 不是安全标识符、或 TYPE 不是五种之一时 `error→ etaf-db-schema-error`，消息点明违规处。

**示例。** `(etaf-db-column :id "id" :type 'integer :primary t)` 声明一个语义键为 `:id` 的整数身份列。

**参见。** `etaf-db-table`、`etaf-db-database`。

#### Function: etaf-db-table (id columns &optional primary-key)

用 COLUMNS 与可选 PRIMARY-KEY 语义 ID 声明表 ID。

**参数。** ID 是命名表的符号或字符串；它会成为物理表名。COLUMNS 是非空的列描述列表。PRIMARY-KEY 是身份列的语义 ID。

**语义。** 声明一次性校验整组：列 ID 与物理名必须各自唯一，物理名按大小写不敏感比较。PRIMARY-KEY 必须指向某一列；它把该列标为主键且非空，并成为 source 用于变更与选择的身份。没有主键的表可读但不可写。

**返回。** 表描述。

**错误。** ID 不是符号或字符串、COLUMNS 为空或含非法列、语义 ID 或物理名重复、或 PRIMARY-KEY 指不到已声明列时 `error→ etaf-db-schema-error`。

**示例。** `(etaf-db-table 'notes (list (etaf-db-column :id "id" :type 'integer :primary t) (etaf-db-column :title "title" :type 'text)) :id)` 声明一张可写表。

**参见。** `etaf-db-column`、`etaf-db-source`。

#### Function: etaf-db-database (file table)

用带类型的 TABLE 元数据描述 SQLite FILE。

**参数。** FILE 是数据库文件的非空路径。TABLE 是表描述。

**语义。** 路径被展开成绝对名；不创建文件或目录，也不打开连接。该描述就是 `etaf-db-initialize` 为其创建存储、`etaf-db-source` 为其服务的那个值。

**返回。** 数据库描述。

**错误。** FILE 不是非空字符串、或 TABLE 不是表描述时 `error→ etaf-db-schema-error`。

## 初始化数据库

<!-- index: etaf-db-initialize; schema 升级; nullable 列迁移 -->

#### Function: etaf-db-initialize (database)

在 DATABASE 的表不存在时创建它，并返回 DATABASE。

**参数。** DATABASE 是数据库描述。

**语义。** 初始化打开一条短连接（需要时创建文件所在目录），以声明的列、类型、主键与可空性运行 `CREATE TABLE IF NOT EXISTS`。表已存在时，它把描述与现实 schema 对齐：描述新获得的列只要可空就用 `ALTER TABLE` 原地添加，旧行读回 SQL NULL。缺失的主键列或声明为非空的列无法安全添加，改为抛出，让应用刻意迁移，而不是对着半匹配的表运行。初始化幂等，可以在每次启动时调用。

**返回。** DATABASE。

**错误。** 既有表缺主键或缺声明的非空列时 `error→ etaf-db-schema-error`，消息点名列与迁移提示；当前 Emacs 没有 SQLite 支持时 `error→ etaf-db-unavailable`。

**参见。** `etaf-db-database`、`etaf-db-source`。

## SQLite Data Source

<!-- index: etaf-db-source; 查询; 变更; upsert; 事务; 提交确定度 -->

#### Function: etaf-db-source (database)

返回由 DATABASE 支撑的 `etaf-data-source`。

**参数。** DATABASE 是数据库描述。

**语义。** 返回的 source 提供 `:load`、`:mutate` 与 `:mutate-batch`；表声明了主键时，把主键作为 `:item-key` 选择身份；provider 名为 `sqlite`。加载接受以语义列 ID 表示的等值 plist 或 alist 查询，为 `:total` 统计匹配行数，按页施加 `LIMIT` 与 `OFFSET`，有主键时按其排序，并把每行转成以语义 ID 为键的 plist。既不是 plist 也不是 alist、或点名表里没有的列的查询抛出 `etaf-db-error`；生成的 SQL 只点名已声明的列，值一律绑定，绝不拼接。

变更操作是 `insert`、`replace`、`update`、`upsert` 与 `delete`。`insert` 写入载荷中出现的字段；`replace` 与 `update` 需要主键与至少一个字段，没有匹配行时失败；`upsert` 插入该行或更新主键相同的既有行，是让存储与记录对齐的自然方式；`delete` 接受身份值，或含主键的载荷，没有匹配行时不失败。变更结果携带操作、受影响行数，以及 `insert` 与 `upsert` 的身份。变更需要表的主键。

每次单条 `:mutate` 调用都返回提交确定度信封：`committed` 携带 `:result` 与不透明 reconciliation token；body 失败且回滚成功时返回 `rolled-back`；提交、回滚或关闭连接让结果不确定时返回 `external-unknown`，此时原条件在 `:error`。`:mutate-batch` 在一个事务里应用 `(OPERATION PAYLOAD)` 对列表并按序返回结果：某个操作抛出会让整批回滚并重新抛出，因此不会提交半批。每次操作使用自己的短连接；Controller 仍拥有响应式状态、发布与生命周期。

**返回。** 可供 `etaf-data-controller` 使用的 Data source。

**错误。** DATABASE 不是数据库描述时 `error→ wrong-type-argument`；查询或载荷错形、查询列未知、操作不支持、或 `replace`/`update` 没有匹配行时 `error→ etaf-db-error`；表没有主键却尝试变更时 `error→ etaf-db-schema-error`；Emacs 没有 SQLite 支持时 `error→ etaf-db-unavailable`；批量或单条变更的提交结果未知时 `error→ etaf-db-commit-unknown`。

**示例。** `(etaf-db-source (etaf-db-database "/tmp/notes.sqlite" table))` 是 controller 读写的 source；`(etaf-data-source-load-page source '(:done 0) 1 20)` 读取一页过滤结果。

**参见。** `etaf-db-database`、`etaf-data-controller`、`etaf-db-commit-unknown`。

## 连接池与句柄

<!-- index: etaf-db-open; etaf-db-close; WAL 连接池; 数据库句柄 -->

需要多表存储、嵌套事务或直接查询 SQLite 的应用通过 `etaf-db-open` 获取池化句柄。文件型连接按规范展开路径复用，并在打开时配置 `PRAGMA busy_timeout = 5000`、`PRAGMA journal_mode = WAL`、`PRAGMA synchronous = NORMAL` 与 `PRAGMA foreign_keys = ON`。`:memory:` 每次调用打开独立内存连接并登记在连接池中，由 `etaf-db-close-all` 统一释放。已关闭或外部替换的文件连接在下次使用时自动重连。

#### Function: etaf-db-available-p ()

当前 Emacs 构建具备原生 SQLite 支持时返回非 nil。

**返回。** `sqlite-available-p` 成立时返回 `t`，否则返回 nil。

**参见。** `etaf-db-open`、`etaf-db-unavailable`。

#### Function: etaf-db-open (file &optional schema)

为 FILE 打开或复用 WAL 池化 SQLite 连接并返回数据库句柄。

**参数。** FILE 是文件路径字符串或 `:memory:`。可选 SCHEMA 是经 `etaf-db-define-schema` 注册的 schema 名称或规格对象。

**语义。** 需要时自动创建父目录，打开或复用池化连接并设置 WAL 与外键 PRAGMA；传入 SCHEMA 时在事务中完成建表或版本迁移。

**返回。** 数据库句柄。

**错误。** Emacs 缺少 SQLite 支持时抛出 `error→ etaf-db-unavailable`；FILE 或 SCHEMA 非法、或库内 `PRAGMA user_version` 高于声明版本时抛出 `error→ etaf-db-schema-error`。

**参见。** `etaf-db-define-schema`、`etaf-db-close`、`etaf-db-table-source`。

#### Function: etaf-db-handle-p (object)

当 OBJECT 是 `etaf-db-open` 返回的池化数据库句柄时返回非 nil。

**返回。** 是数据库句柄时返回 `t`，否则返回 nil。

#### Function: etaf-db-handle-file (db)

返回数据库句柄 DB 的规范展开文件路径字符串或 `:memory:`。

**返回。** 路径字符串或 `:memory:`。

#### Function: etaf-db-open-p (db-or-path)

当 DB-OR-PATH 当前持有打开的池化 SQLite 连接时返回非 nil。

**参数。** DB-OR-PATH 可以是数据库句柄、单表数据库描述符或文件路径字符串。

**返回。** 连接池中存在打开连接时返回 `t`，否则返回 nil。

#### Function: etaf-db-pool-size ()

返回当前连接池中保持打开的 SQLite 连接数。

**返回。** 非负整数。

#### Function: etaf-db-close (db-or-path)

关闭与 DB-OR-PATH 关联的池化 SQLite 连接。

**参数。** DB-OR-PATH 可以是数据库句柄、单表数据库描述符或文件路径字符串。

**返回。** 实际关闭了连接时返回非 nil，否则返回 nil。

**参见。** `etaf-db-open`、`etaf-db-close-all`。

#### Function: etaf-db-close-all ()

关闭连接池中所有 SQLite 连接（含文件型与 `:memory:`）并清空连接池。

**返回。** 关闭的连接数量（整数）。

**参见。** `etaf-db-close`、`etaf-db-pool-size`。

## 声明式多表 Schema 与迁移

<!-- index: etaf-db-define-schema; etaf-db-schema-version; etaf-db-table-source; FTS5; user_version 迁移 -->

多表 schema 在同一处声明多张表、单列或复合主键、外键引用、二级索引、带自动同步触发器的外部内容 FTS5 虚表，以及按 `PRAGMA user_version` 顺序执行的迁移步骤。

#### Function: etaf-db-define-schema (name &key (version 1) tables migrations)

定义并注册名为 NAME 的多表 SQLite schema。

**参数。** NAME 为标识 schema 的符号。VERSION 为写入 `PRAGMA user_version` 的正整数版本号（默认 `1`）。TABLES 为表规格列表，声明各列、单列或复合 `:primary-key`、`:indexes` 及可选 `:fts` 全文索引列。MIGRATIONS 为按目标版本排序的 `(TARGET-VERSION . FN-OR-SQL-LIST)` alist，升级既有数据库时在单个事务中顺序执行。

**语义。** 注册时立即校验所有标识符、主键、索引与 FTS5 列引用。新建数据库直接初始化到 VERSION；旧版数据库按升序运行迁移后更新 VERSION；高于 VERSION 的数据库抛出 `etaf-db-schema-error`。

**返回。** 已注册的 schema 规格。

**错误。** schema、表、列、索引或 FTS5 声明非法时抛出 `error→ etaf-db-schema-error`。

**参见。** `etaf-db-open`、`etaf-db-schema-version`、`etaf-db-fts-search`。

#### Function: etaf-db-schema-version (db)

返回 DB 中当前存储的整数 `PRAGMA user_version`。

**返回。** 非负整数。

**参见。** `etaf-db-define-schema`、`etaf-db-open`。

#### Function: etaf-db-table-columns (db table)

返回 DB 中 TABLE 现有的物理列名字符串列表；表不存在时返回 nil。

**返回。** 列名字符串列表或 nil。

**参见。** `etaf-db-define-schema`、`etaf-db-select`。

#### Function: etaf-db-table-source (db table)

返回基于池化句柄 DB 中 TABLE 的 `etaf-data-source`。

**参数。** DB 是带声明 schema 的 `etaf-db-open` 句柄；TABLE 是该 schema 中的表名符号或字符串。

**语义。** 将已声明的表适配为 Data Source 契约（`:load`、`:mutate`、`:mutate-batch` 与 `:item-key`），直接复用 DB 的池化连接而不逐次关闭。

**返回。** 可供 `etaf-data-controller` 使用的 Data source。

**参见。** `etaf-db-open`、`etaf-db-source`、`etaf-data-controller`。

## 事务、结构化查询与 FTS5 全文检索

<!-- index: etaf-db-with-transaction; etaf-db-select; etaf-db-upsert; etaf-db-fts-search; 结构化 where AST -->

所有查询与写入辅助均按已声明 schema 校验表名与列名，并严格通过 `?` 参数占位符绑定运行时值。

#### Macro: etaf-db-with-transaction (db &rest body)

在 DB 上带嵌套 `SAVEPOINT` 支持的 SQLite 事务内执行 BODY。

**语义。** 嵌套深度为 0 时开启 `IMMEDIATE` 事务，内层嵌套分配命名 `SAVEPOINT`。正常退出时提交最外层事务或释放内层 savepoint；发生错误、中断或非局部退出时回滚（并释放嵌套 savepoint）后再向上传播。

**返回。** BODY 最后一个表单的求值结果。

**参见。** `etaf-db-open`、`etaf-db-insert`、`etaf-db-upsert`。

#### Function: etaf-db-select (db table &key where columns order-by limit offset group-by distinct)

从 DB 的 TABLE 查询行并返回语义 plist 列表。

**参数。** WHERE 为可选结构化谓词 AST，支持 `=`、`!=`、`<`、`<=`、`>`、`>=`、`in`、`between`、`like`、`is-null`、`not-null`、`and`、`or` 与 `not`。COLUMNS 指定返回列子集；ORDER-BY 传入 `(COLUMN . asc|desc)` 排序子句；LIMIT 与 OFFSET 控制分页；GROUP-BY 按声明列分组；DISTINCT 非 nil 时去重。

**返回。** 以语义列 ID 为键的行 plist 列表。

**错误。** AST 形态非法或引用未声明的表与列时抛出 `error→ etaf-db-error`。

**参见。** `etaf-db-select-one`、`etaf-db-count`、`etaf-db-fts-search`。

#### Function: etaf-db-select-one (db table &key where columns order-by)

从 DB 的 TABLE 查询匹配 WHERE 的首行语义 plist，无匹配时返回 nil。

**返回。** 语义行 plist 或 nil。

**参见。** `etaf-db-select`、`etaf-db-count`。

#### Function: etaf-db-count (db table &key where)

返回 DB 的 TABLE 中匹配可选 WHERE AST 的行数整数。

**返回。** 非负整数。

**参见。** `etaf-db-select`、`etaf-db-delete`。

#### Function: etaf-db-insert (db table row)

向 DB 的 TABLE 插入 ROW（支持 plist、alist 或哈希表）。

**返回。** 受影响行数（整数）。

**参见。** `etaf-db-upsert`、`etaf-db-update`、`etaf-db-with-transaction`。

#### Function: etaf-db-upsert (db table row &key conflict-columns)

向 DB 的 TABLE 插入 ROW；发生单列或复合主键冲突（或显式 CONFLICT-COLUMNS 冲突）时更新既有行。

**返回。** 受影响行数（整数）。

**参见。** `etaf-db-insert`、`etaf-db-update`。

#### Function: etaf-db-update (db table row &key where)

按 WHERE（WHERE 为 nil 时按 ROW 的主键）更新 DB 的 TABLE 中 ROW 包含的已声明列。

**返回。** 受影响行数（整数）。

**参见。** `etaf-db-upsert`、`etaf-db-delete`。

#### Function: etaf-db-delete (db table &key where)

从 DB 的 TABLE 删除匹配可选 WHERE AST 的行。

**返回。** 受影响行数（整数）。

**参见。** `etaf-db-update`、`etaf-db-count`。

#### Function: etaf-db-fts-search (db table query &key where columns limit offset literal snippet-column)

在 TABLE 声明的 `:fts` 索引上对 QUERY 执行按 `bm25` 排序的 FTS5 全文检索。

**参数。** QUERY 为检索词；传 `:literal t` 可将用户输入安全转义为 FTS5 字面词元。WHERE、COLUMNS、LIMIT 与 OFFSET 控制二次过滤与分页。可选 SNIPPET-COLUMN 在结果中生成带高亮摘录的 `:_snippet` 字段。

**返回。** 包含 `:_rank` 及可选 `:_snippet` 的行 plist 列表。

**参见。** `etaf-db-fts-rebuild`、`etaf-db-define-schema`、`etaf-db-select`。

#### Function: etaf-db-fts-rebuild (db table)

从当前表数据重建 TABLE 声明的 FTS5 虚表索引。

**返回。** 完成后返回非 nil。

**参见。** `etaf-db-fts-search`、`etaf-db-define-schema`。

#### Function: etaf-db-exec (db sql &optional params)

在 DB 的池化连接上执行带可选 PARAMS 参数列表的 SQL 语句。

**语义。** 面向复杂语句、DDL 或自定义迁移的参数化逃生舱，仍遵守池化句柄契约。

**返回。** 受影响行数（整数）。

**参见。** `etaf-db-query-raw`、`etaf-db-with-transaction`。

#### Function: etaf-db-query-raw (db sql &optional params)

在 DB 的池化连接上执行带可选 PARAMS 参数列表的 SQL 查询，返回原始行列表（列表的列表）。

**语义。** 面向多表连接、聚合或 PRAGMA 检查的参数化查询逃生舱，不直接暴露底层 `sqlite-*` 句柄。

**返回。** 行列表组成的列表。

**参见。** `etaf-db-exec`、`etaf-db-select`。

## 错误与恢复

<!-- index: etaf-db-error; etaf-db-schema-error; etaf-db-unavailable; etaf-db-commit-unknown -->

#### Error: etaf-db-error

消息为 "Invalid ETAF DB operation"。

**语义。** 表示操作无法执行：查询不是 plist 或 alist、查询字段表里没有声明、不支持的操作、载荷缺主键或没有任何字段、或 `replace`/`update` 没有匹配行。用 `condition-case` 捕获；抛出它的调用不返回值。它是下面三个更具体条件的父条件。

**恢复。** 失败的读不碰数据。失败的变更被它的事务回滚，表保留先前的行；修正查询或载荷后重跑。

**参见。** `etaf-db-source`、`etaf-db-schema-error`、`etaf-db-commit-unknown`。

#### Error: etaf-db-schema-error

消息为 "Invalid ETAF DB schema"。父条件为 `etaf-db-error`。

**语义。** 表示描述非法（不可用的列 ID、不安全的物理名、不支持的类型、重复的 ID 或名、未知主键），或既有表与描述不符（例如初始化期间）。声明被拒时不会创建或改动任何东西，半匹配的表也从不被默默接受。

**恢复。** 修正声明，或刻意迁移既有表：新增的可空列由初始化添加，而缺失的主键或非空列需要显式迁移后描述才成立。

**参见。** `etaf-db-column`、`etaf-db-table`、`etaf-db-initialize`。

#### Error: etaf-db-unavailable

消息为 "SQLite is unavailable"。父条件为 `etaf-db-error`。

**语义。** 表示当前 Emacs 构建时没有 SQLite 支持，而某次操作需要连接。描述列、表与数据库不做这项检查，因为它不碰文件。

**恢复。** 使用带 SQLite 支持的 Emacs。包的构建说明描述原生依赖（[安装、加载与构建](installation-and-loading.md)）。

**参见。** `etaf-db-initialize`、`etaf-db-source`。

#### Error: etaf-db-commit-unknown

消息为 "SQLite commit outcome is unknown"。父条件为 `etaf-db-error`。

**语义。** 表示事务的提交、回滚或连接关闭让结果不确定，后端无法说明写入是否生效。数据包含失败阶段与底层条件。用 `condition-case` 捕获；抛出它的调用不返回值。

**恢复。** 不要假设回滚：把表读回来，让和解收敛页面。已提交但刷新失败的写可以按读取重试，而不是按写重放。

**参见。** `etaf-db-source`、[和解](reconciliation.md)。

| 失败 | 还会剩下什么 |
| --- | --- |
| 声明非法 | `etaf-db-schema-error`；不创建也不改动任何东西 |
| 初始化发现缺主键或缺非空列 | `etaf-db-schema-error`；表保持原样 |
| 查询点名未知列，或不是 plist/alist | `etaf-db-error`；不运行 SQL |
| 变更载荷缺所需字段 | `etaf-db-error`；事务回滚 |
| `replace` 或 `update` 没有匹配行 | `etaf-db-error`；事务回滚 |
| 批量中某个操作抛出 | 整批回滚；条件重新抛出 |
| 提交、回滚或关闭结果不确定 | `etaf-db-commit-unknown`；调用方把表读回来而不是假设 |
| Emacs 没有 SQLite | `etaf-db-unavailable`；不碰任何文件 |
