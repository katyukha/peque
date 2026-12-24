# Architecture

This document describes the architecture implemented in Peque. It is a
contributor-facing description of the current repository state, not a backlog
or a historical journal.

Peque is a PostgreSQL client library for D. The core package wraps libpq and
provides connection, transaction, result, conversion, hydration, pool and
notification primitives. Optional subpackages add an ORM, a migration runner,
and vibe.d integration.

## Package hierarchy

```text
peque
├── source/peque/           core PostgreSQL client
└── subPackages/
    ├── orm/                compile-time ORM and schema generation
    ├── migrate/            D-struct migration runner
    └── vibe/               fiber-aware wait strategy and pool
```

The dependency direction is intentionally one-way:

- `peque:orm` builds on core public model and hydration types.
- `peque:migrate` is independent of `peque:orm`, but can execute SQL generated
  by the ORM.
- `peque:vibe` builds on core interfaces and query-context abstractions.
- Core code must not depend on the ORM, migration runner or vibe.d.

`peque:orm` and `peque:migrate` are experimental APIs. The core package has a
higher compatibility bar.

## Public composition

`import peque;` exposes the core client surface. Subpackages are imported
explicitly:

- `import peque.orm;`
- `import peque.migrate;`
- `import peque.vibe;`

Public package modules re-export the symbols intended for consumers. An internal
implementation module must not be promoted to the public surface without an
explicit re-export and documentation.

## Core client

### Connections and results

`Connection` wraps `PGconn*` and owns the libpq connection through
`SafeRefCounted`. It supports parameterized execution, server-side prepared
statements, transactions, savepoints and LISTEN/NOTIFY operations.

`Result` and `ResultRow` wrap `PGresult*` and result rows through
`SafeRefCounted`. Result access is range-like and supports both direct value
conversion and struct hydration.

These wrapper types are value structs with deterministic reference-counted
cleanup. They must not be allowed to outlive resources they borrow, especially
prepared statements and transaction scope.

### libpq loading

The core supports two linking modes:

- static linking: `libpq` is linked at build time;
- dynamic loading: bindbc-loader resolves libpq at runtime.

The selected mode is controlled by DUB configurations and version flags. Public
behavior should remain equivalent between modes.

### Query execution

Normal parameterized execution uses `execParams` and text-format values.
D values are converted to `PGValue` structures before the call. SQL text and
user data are kept separate; user values must be bound as parameters rather than
interpolated into SQL.

Prepared statements are represented by a move-only `PreparedStatement` handle.
The handle owns `DEALLOCATE` cleanup and must not outlive its connection or pool
borrow.

COPY protocols are not implemented. Calls that attempt them are rejected with
`NotSupportedError` and the connection remains usable.

### Transactions

`Transaction` is an RAII helper that starts a transaction and commits or rolls
back according to its outcome. It rejects nested transactions and exposes
savepoints for partial rollback.

Savepoints are scoped and nestable. A savepoint helper may only be used while
its transaction remains alive. `Transaction.transaction()` is a savepoint too,
so code generic over the query context opens a unit of work with
`transaction()` on either context; the optional `hasTransaction` trait tells
whether a context offers it.

When the connection is lost, failure cleanup sends nothing: the server has
already ended the transaction, and a cleanup statement would fail and replace
the caller's exception.

A transaction's isolation level and connection state are delegated to PostgreSQL.
The caller remains responsible for session settings that must be scoped rather
than allowed to persist into pooled borrowers.

### Pooled connections

Thread and vibe pools both use `ConnectionPool!(Sem, Mtx)` with a different
semaphore and mutex implementation. The wait strategy belongs to each
`Connection`, not to the pool itself. A borrow receives a context for use only
during the borrow scope.

Pool release behavior is explicit:

- before a borrow, replace a connection whose status is bad or whose socket has
  unread input;
- if the borrow throws, replace the connection and quietly roll back an open
  transaction;
- if the borrow returns normally with an open transaction, roll it back and
  throw `QueryClientError`, because the discarded writes would otherwise be
  silently lost;
- if the rollback cannot be sent, mark the connection for replacement;
- pooled connections do not promise to reset arbitrary session state.

### Wait strategies

A wait strategy translates libpq-readable/writable socket state into blocking or
fiber-aware waiting. `Connection` itself is not templated on the strategy.
Instead, the wait operations are captured as runtime delegates.

This separation keeps application code and ORM types independent of the selected
blocking or vibe.d wait mechanism. Custom strategies implement the `wait`
contract; timed waiting is optional and is required only for timed notification
operations.

### Notifications

LISTEN/NOTIFY support consists of channel subscription, notification draining,
and optional timed waiting. Subscriptions are tied to a dedicated, autocommit,
non-pooled connection. Reconnecting does not restore subscriptions; caller code
must create the connection and subscribe again.

## Type conversion and hydration

### Text conversion

Peque converts PostgreSQL text values to D types and D values to PostgreSQL text
values. Built-in conversions cover common scalar types, arrays, UUID, JSON,
dates, times and nullable values.

Custom types read through `fromPGText` and write through one of two protocols.
The typed hooks are `toPGText` and `toPGBinary`, each optional, with the
PostgreSQL type as a compile-time `pgType`. Peque chooses the format: a scalar
parameter goes binary when the type has `toPGBinary`, and an array element,
which is part of a text literal, uses `toPGText`. An array of a type without
`toPGText` does not compile. `pgType` also types a NULL value and an empty
array, and gives the ORM column type. It must be a built-in type, since any
other oid differs between databases, and `toPGBinary` requires it: the server
decodes binary by the parameter's type, so an untyped binary value would be
read as whatever type the query implies. A type without `pgType` is sent as
text with oid 0 and typed by the server from the query, which is how an
extension type is sent. The other protocol is `toPGValue`, which
returns a whole `PGValue` and leaves the format to the type; an array of such a
type is accepted only when the element comes back as text. A type declares one
protocol, not both, and a misdeclared hook is a compile error.

`Bytea` (`peque.bytea`) is an ordinary custom type on the typed hooks, rather
than `ubyte[]`, which converts as an array of `smallint`. The converters know
nothing about bytea.

`PGValue` holds a text value with a NUL terminator and a binary value as exactly
its bytes; text containing a NUL is refused. Results are always decoded from
text, since libpq takes one result format for the whole query and binary
result decoding is not implemented.

### Temporal types

Temporal conversion follows one rule: return what the value contains, possibly
less, never more, and never guess a time zone. A conversion that would break it
throws `ConversionError`.

- `SysTime` is an instant. It is written in UTC and always read back in UTC. A
  `timestamp` is not read as `SysTime`: that would invent a zone.
- `DateTime` is a timezone-free wall clock. A `timestamptz` is not read as
  `DateTime` (the offset would be dropped), nor a `date` (midnight would be
  invented).
- `Date` is a calendar date. It may drop the time of a `timestamp`, but a
  `timestamptz` is not read as `Date`: an instant falls on different dates in
  different zones.
- `TimeOfDay` is a timezone-free time.

A session `TimeZone` can be pinned by the connection when server-rendered values
must be reproducible. It is not used to reinterpret an instant on read.

### Struct hydration

Hydration is compile-time dispatch based on the result shape and model metadata:

1. a custom constructor taking `ResultRow`;
2. a static `T fromRow(ref ResultRow)` factory;
3. strict `@model` mapping of `@field` and `@primaryKey` members;
4. permissive `@autoHydrate` mapping of fields by convention;
5. strict mapping of `@field`, `@primaryKey` and `@many2one` members when no
   `@model` UDA is present.

Strict mappings throw `ColNotExistsError` when a declared column is absent.
`@autoHydrate` deliberately skips missing columns and is therefore permissive
rather than strict.

A single column-name resolver is used across DDL, CRUD, QuerySet and projection
hydration. The derived name is acronym-aware: `myURL` → `my_url`,
`HTTPServer` → `http_server`; `@field("column")` overrides it exactly.

## ORM architecture

The ORM is compile-time and experimental. It provides models, repositories,
QuerySet objects, predicates, relations and schema generation without imposing
an application environment or dependency container.

### Models and metadata

Models are plain D structs annotated with UDAs:

- `@model` identifies a table;
- `@field` and `@field("column")` identify columns;
- `@primaryKey` identifies the primary key;
- relation UDAs describe foreign and junction relations;
- schema and index UDAs describe constraints and generated DDL.

D field names are used in typed ORM expressions. SQL object names appear only
where no D-side counterpart exists, such as `@model("table")`, explicit
`@field("column")`, raw SQL or index names.

Every SQL identifier emitted by generated DDL or CRUD is quoted. Every
raw SQL escape hatch must validate or bind values before emission.

### Registry and repositories

`Registry` maps compile-time model types to repository templates. It serves both
schema generation and application lookup.

`Bind` associates a model with a repository template. `Repository` and
`CRUDMixin` provide typed CRUD operations while borrowing a `Connection` or
`Transaction` context.

The ORM intentionally has no global application environment. Applications compose
registries and contexts according to their own lifetime and authorization rules.

### QuerySet

`QuerySet` is a lazy query builder. It accumulates filters, joins, ordering,
limits, projections and grouping, then serializes a complete query at terminal
execution or subquery creation.

Predicates use typed `F!(M, "field")` expressions wherever model fields are
known. Raw predicate and ordering APIs are trusted escape hatches and must not
be used with unvalidated caller input.

A query terminal resolves the same join and predicate state so that `all`,
`count`, `exists`, aggregation and mutation semantics remain consistent.

Bulk `update` and `delete` operations require an explicit filter. The whole-table
case must be expressed deliberately with `Predicate.all`.

### Relations

Core relation metadata is shared between CRUD, joins and schema generation.
Supported patterns include one-to-many, many-to-one and both string-form and
model-form many-to-many declarations.

Many-to-many writes are built through `Links` and apply to the selected parent.
`add` and `remove` take target IDs or a subquery; `set` takes target IDs only. By default, operations may
target any valid target ID. Callers that need authorization or visibility
bounds must apply `.within(subquery)`; it then limits add, remove, clear and set
operations to the selected target universe. Each operation, `set` included, is
one statement, so it applies whole or not at all on any query context.

Field and relation-path references are checked as early as their form allows:

- `F!(M, "field")` is checked against the model at compile time;
- type-free relation paths, `F!"rel.field"` and `F!"rel1.rel2.field"`, are
  resolved when the query is built, and an unknown relation throws
  `QueryClientError`; a path deeper than two relations is rejected;
- a type-free plain `F!"field"` is not validated, so a misspelled column
  reaches PostgreSQL and fails there as a `QueryServerError`.

### Schema generation

`modelDDL` builds DDL for one model. `schemaSQL` builds DDL for a registry.
Schema generation emits tables, primary and foreign keys, nullability, defaults,
constraints and indexes from the model declarations, and an index on each
foreign-key column that no declared non-partial btree index leads.
`addColumnSQL` emits one column for an existing table, from the same column
definition `CREATE TABLE` uses.

Generated DDL and runtime CRUD must use the same identifier and column-name
rules. A divergence between DDL, query serialization and hydration is a defect.

## Exceptions

The hierarchy is organized by whose fault a failure is and where it happened.
`PequeException`, `QueryError` and `ResultError` are categories and are never
thrown directly; every other class can be thrown and caught by name:

```text
PequeException
├── LibpqLoadError              libpq could not be loaded (dynamic builds)
├── ConnectionError             the connection is unusable
├── NotSupportedError           peque will not do this in any context
├── ConversionError             a value could not be converted, either direction
├── QueryError
│   ├── QueryClientError        the call is wrong; rejected before or instead of sending
│   │   └── QueryEscapingError  an identifier or JSON key that cannot be escaped
│   └── QueryServerError        PostgreSQL rejected the statement
│       ├── IntegrityError      SQLSTATE class 23, with an IntegrityKind
│       └── SerializationError  SQLSTATE class 40
└── ResultError
    ├── RowNotExistsError
    └── ColNotExistsError
```

`peque:migrate` adds `MigrationError`, derived from `PequeException`.

A `QueryServerError` captures libpq diagnostics while `PGresult` is still alive:
SQLSTATE, constraint, column, table, schema, datatype, statement position and
the message fields. A server failure outside classes 23 and 40 is thrown as
`QueryServerError` itself. Failures are classified by SQLSTATE, never by
localized message text.

Retry-ability is the `isRetriable()` predicate rather than a subclass, because it
cuts across SQLSTATE classes: class 40 except 40003 (the statement may have
committed), lock-not-available 55P03, and the codes for a server that is going
away or unreachable (57P01–57P03 and class 08), which need a fresh connection.

## Migration runner

`peque:migrate` runs migrations declared as D structs. Each migration declares
an `up` method and optionally `down`, description and checksum metadata.

Versions are 1-based list positions, so a migration must never be reordered or
inserted mid-list. The runner refuses an applied version beyond the list, or a
gap below the highest applied one. A swap or a mid-list insertion is caught only
when the migrations declare `checksum`, which is opt-in. Renaming a struct or
editing a description is harmless: the checksum is never derived from either.
Multiple migration sequences can use separate namespaces.

`migrate` and `rollback` take a session advisory lock before creating or reading
the version table. `status` only reads: it takes no lock and creates nothing, so
it needs no privilege beyond reading the table. Each migration normally runs in
its own transaction and is recorded atomically with its bookkeeping row.

Statements that cannot run inside a PostgreSQL transaction can opt out explicitly.
Context-taking migrations are supported only through the context-aware runner
entry point and are validated at compile time.

## vibe.d integration

`peque:vibe` provides a wait strategy that yields the current vibe.d fiber while
libpq waits on its socket. It also provides `VibeConnectionPool`, a fiber-aware
connection pool, and `makeVibePool`, which builds one whose connections use the
vibe wait strategy in non-blocking mode. vibe-core can wait only for a socket to
become readable, so a wait for writability, which happens when a query does not
fit the socket's send buffer, polls the socket and lets other fibers run between
checks.

A pool borrow remains scoped. It must not be used after the callback or transaction
scope that owns it. Long-running blocking work should not be placed in a fiber
unless it is routed through the appropriate blocking mechanism.

## Security invariants

The following invariants are part of the library's correctness model:

- parameter values must never be concatenated into SQL;
- raw SQL APIs must be documented and isolated from generated query APIs;
- identifiers must be quoted or validated by a shared grammar;
- PostgreSQL server and libpq diagnostics must be treated structurally where
  possible;
- conversion and hydration must not silently reinterpret NULL or incompatible
  values;
- temporal conversion must preserve instant-versus-wall-clock semantics;
- pooled connection state must not leak an open transaction or an unintended
  LISTEN/NOTIFY subscription;
- compile-time constraints must reject unsafe SQL shapes before runtime where
  the shape is known;
- custom extension types must not bypass size, ownership or `@safe` contract
  rules.

Security-sensitive query behavior is tested against malformed identifiers,
statement separators, comments, quotes, dollar quotes, NUL bytes and subqueries.
New SQL emission paths must add equivalent mutation or regression coverage.

## Current limitations

The architecture intentionally does not yet provide all PostgreSQL or ORM
features. Notable limitations include:

- monetary/decimal type support is incomplete;
- binary result wire format is not implemented;
- `bytea` is read only in its hex text form (`bytea_output = hex`, the
  default); JSON and JSONB use the documented built-in mapping;
- arrays are currently one-dimensional;
- nested EXISTS subqueries are not supported;
- lazy loading is not implemented;
- pooled-session state is not reset on release;
- every ORM `execParams` statement is currently unprepared.
