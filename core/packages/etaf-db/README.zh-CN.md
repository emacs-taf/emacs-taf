# ETAF DB

[English](README.md)

`etaf-db` 为 ETAF 框架提供数据库后端，目前只实现 SQLite。它将 Emacs 内置
SQLite 能力适配为 `etaf-data-source`；Data Controller 与响应式数据状态由
`etaf-data` 管理。

## 安装与使用

需要支持 SQLite 的 Emacs 29.1 或更高版本、`etaf` 0.3.27+ 与 `etaf-data` 0.1.0+。
使用源码 checkout 时，将本仓库根目录和 ETAF 依赖的根目录加入 `load-path`，
然后使用 `(require 'etaf-db)`。安装归档应同时包含根入口与 `lisp/`。
[`etaf-db.el`](etaf-db.el) 维护 `etaf-db-*` 前缀下的公共 API。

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

SQLite 后端负责 schema 校验、短连接、分页、查询和同步写入。数据源使用既有的
ETAF Data Source 契约，不增加数据库专用 Controller、ORM 或后端分派协议。
非数据库集成可以独立实现同一个数据源契约。

支持的查询、写入、提交确定度与生命周期见
ETAF 参考手册的 [SQLite 后端一章](https://etaf.top/zh-cn/sqlite-backend/)。

## 开发

克隆后运行 `make setup-hooks`。`make structure-check` 是快速的结构和 API 边界
门禁。`make check EMACS=/path/to/emacs` 还会编译、验证入口，并依据
[tests/acceptance.json](tests/acceptance.json) 中的 `load_path` 配置自动发现并运行
`tests/` 下的 `ert-deftest` 场景。`make test` 运行同一套正确性场景。GUI 与性能验收使用消费示例的独立流程。
