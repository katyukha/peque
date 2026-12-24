# Changelog

All notable changes to this project will be documented in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.0.0/).

## [0.6.0] - 2026-12-24

### Added

- **`getOrCreate!(Target.columns!(…))(rec)`** (`peque:orm`): the row with a
  key, inserted when there is none, as `GetOrCreateResult!M` (`record`,
  `created`). It runs `INSERT … ON CONFLICT DO NOTHING` and, on a conflict,
  reads the existing row back by the target fields, with a partial unique
  index's predicate and `IS NULL` for a NULL key. A read that finds nothing,
  because the row was deleted in between or a row-level security policy hides
  it, is a `QueryClientError`.
- **`distinctOn!("field", …)`** (`peque:orm`): `SELECT DISTINCT ON (…)`. The
  ORDER BY must start with those fields, so the row kept is the one it puts
  first; a missing ORDER BY, or one that leaves a field out, is refused before
  the round trip, since PostgreSQL would keep an arbitrary row. `count()` and
  `exists()` honour it; `delete_()`, `update()`, `groupBy!` and `groupByRaw!`
  refuse it.
- **`addColumnSQL!(M, "field")()`** (`peque:orm`): `ALTER TABLE … ADD COLUMN
  IF NOT EXISTS` with the column definition `modelDDL` uses, for a migration
  that adds a field. Inline constraints get the names `CREATE TABLE` gives
  them. Indexes are not included: re-run `modelDDL` or `schemaSQL` after it.

### Changed

- **`@many2one` columns are indexed** (`peque:orm`, breaking). `modelDDL` and
  `schemaSQL` emit `CREATE INDEX IF NOT EXISTS idx_{table}_{column}` for a
  foreign-key column that no non-partial btree index leads: the primary key,
  `@unique`, `@index`, `@uniqueIndex`, or the first column of a model-level
  unique or index list. PostgreSQL indexes only the referenced side, so
  deleting a parent row, and `prefetch!`, scanned the whole child table.
  Re-running `schemaSQL` on an existing database creates the missing indexes,
  and building one blocks writes to its table. The name is the one `@index`
  gives, so a column that already has `@index` gets no second index. Two cases
  no longer compile: a derived name over 63 bytes, and a partial
  `@index(where:)` on the column under the default name. Both are fixed with
  `@index(name: "…")`.

## [0.5.0] - 2026-12-21

### Added

- **`Bytea`** for `bytea` columns: sent as a binary parameter and read from the
  hex text form, also as `Nullable!Bytea`, in arrays and as an ORM model field
  (`BYTEA`). `ubyte[]` still converts to `smallint[]`.
- **Typed custom-type hooks**: `toPGText`, `toPGBinary` and `enum pgType`.
  Peque picks the format (binary for a scalar when the type has `toPGBinary`,
  `toPGText` in an array), quotes array elements, and uses `pgType` to type
  NULL values, empty arrays and the ORM column. `pgType` names a built-in type
  and is required with `toPGBinary`, so binary bytes are never decoded as a
  type the server inferred. `toPGValue` still works; a type declares one
  protocol or the other. Misdeclared hooks are compile errors.
- **`PGTypeInfo.name` and `PGTypeInfo.sql_name`** (`peque.pg_type`): a type's
  `PGType` member name, and its name as PostgreSQL spells it in SQL, such as
  `timestamp with time zone` or `"char"`, for DDL.
- **`Transaction.transaction()`**: code generic over the query context opens a
  unit of work the same way on a `Connection` (a transaction) and on a
  `Transaction` (a savepoint). `hasTransaction!Ctx` tells whether a context
  offers it.

### Changed

- **`toPGText`, `toPGBinary` and `pgType` are hook names** (breaking). A type
  that declares `toPGValue` and a method with one of these names no longer
  compiles. If `toPGValue` only wraps `toPGText`, delete it; otherwise rename
  the method. A `pgType` member must be a `PGType` member known at compile
  time, other than `GUESS`.
- **`Links.set` applies whole or not at all, in a transaction or not**
  (`peque:orm`). It ran two statements, so outside a transaction a failure
  between them could leave links removed but the new ones missing. It is now
  one statement.

### Fixed

- **`Migrator.status()` failed for a role without CREATE on the schema**
  (`peque:migrate`), even once the version table existed: it ran
  `CREATE TABLE IF NOT EXISTS`, which PostgreSQL checks against that privilege.
  It now only reads: it takes no lock, creates nothing, and reports every
  migration as pending when the table does not exist yet.
- **A lost connection inside `transaction()` or `savepoint()` hid the error
  that reported it.** The failure cleanup sent `ROLLBACK` on the dead
  connection, and its "no connection to the server" error replaced the
  original. The cleanup now sends nothing when the connection is lost: the
  server has already rolled the transaction back.
- **A query larger than the socket's send buffer crashed or hung under
  vibe.d** (`peque:vibe`, with `makeVibePool` or a non-blocking connection).
  vibe-core cannot wait for a socket to become writable: the wait failed an
  assertion in debug builds and never returned in release builds.
  `VibeWaitStrategy` now polls the socket until it can send, letting other
  fibers run in between.
- **Running out of file descriptors during a query under vibe.d crashed the
  process** (`peque:vibe`). The wait now throws `ConnectionError`.
- **The duplicate of libpq's socket that `VibeWaitStrategy` holds during a wait
  is close-on-exec**, like libpq's socket (`peque:vibe`).
- **A binary parameter from a custom `toPGValue` is sent as exactly its bytes.**
  `PGValue` required a NUL terminator for every format and sent it as data, and
  an empty binary value could not be sent. The terminator is now for text
  values only. An array of such a type throws `ConversionError`: array
  parameters are text.
- **An array parameter with a NULL element failed with a range error**, such as
  `[Nullable!int(1), Nullable!int.init]`. The element is now sent as NULL.
- **`PGValue.fromText` refuses text containing a NUL character** with
  `ConversionError`. libpq would have cut the value at it.

---

## [0.4.0] - 2026-11-06

### Added

- **`links!"field"(parentId)` writes a `@many2many` relation** (`peque:orm`):
  `add`, `remove`, `clear` (one statement each) and `set` (two: unlink then
  link, so atomic only inside a transaction; returns a `RelationChange` naming
  what was really linked and unlinked). Inputs are target ids
  (`const(TargetKey)[]`) or a `SubQuery`; `within(subquery)` bounds all four,
  so a link outside it is neither added nor removed. Unknown ids and parents
  are ignored. See the README's *links!* section.

- **`@many2many!(T, JunctionModel)`** names a junction model instead of a
  table and two columns. Its keys are D field names, inferred from the model's
  two `@many2one` fields unless both point at one model, and its DDL comes from
  the model. `links!` refuses at compile time a junction model with no
  `@uniqueTogether` (or a `@uniqueIndexTogether` without a `where`) on the pair.

- **`Nullable!(T[])` as the type of a `@one2many` or `@many2many` field.** Null
  until `prefetch!` fills it, empty afterwards when there are no rows.

### Changed

- **DMD 2.113 or newer is required** (breaking for older DMD; LDC unaffected).
  DMD before 2.113 miscompiles a function returning a struct through the hidden
  return slot when its return expression leaves a temporary with a destructor;
  `repo.insert(r).id` could read freed stack memory. `dub.sdl` declares
  `toolchainRequirements dmd=">=2.113.0"`, so DUB refuses those compilers.

- **`orderBy(string)` takes column names only; raw SQL moves to
  `orderByRaw`** (breaking, `peque:orm`). A comma-separated list of names, bare
  or double-quoted, optionally qualified, each with optional `ASC`/`DESC` and
  `NULLS FIRST`/`LAST`; anything else throws `QueryClientError`, so a sort
  column taken from a request cannot inject SQL. A bare name that is one of the
  model's columns is emitted as `_m.col`; a qualified name, or one the statement
  outputs (an annotation, a `select!DTO` member), is emitted as written. A bare
  value keyword such as `user` or `current_date` is refused, since PostgreSQL
  would sort by the constant; quote it to name such a column.
  `@defaultOrder` strings follow the same grammar at compile time. Migration:
  `orderBy("lower(name)")` becomes `orderByRaw("lower(name)")`.

- **The repository-level `enum string defaultOrder` override is removed**
  (breaking, `peque:orm`). It applied to `findAll()` only, so one repository had
  two default orders depending on the method called, and it could not express
  `F!` terms. `findAll()` is `query().all()`.

- **`prefetch!` orders each parent's children by the target's `@defaultOrder`**,
  as the target's own `all()` would; a target without one arrives in server
  order.

- **`schemaSQL` creates the junction table of every string-form `@many2many`**
  (breaking for a registry whose junction exists under a different shape: pass
  `Junction.external` as the fifth UDA argument to keep it yours). The table is
  emitted after all model tables with both foreign keys `ON DELETE CASCADE`, a
  primary key on the pair and a reverse-order index; a relation declared from
  both sides is emitted once, and two declarations disagreeing on the columns
  are a compile error.

- **`@many2many`'s key columns are required** (breaking). The empty defaults
  emitted `j.""` and failed at the first `prefetch!`; leaving one out is now a
  compile error naming both.

- **`delete_()` and `update()` without a `where()` are refused** (breaking:
  they now throw `QueryClientError`). A filter applied conditionally that ended
  up absent deleted or rewrote every row. Affecting the whole table is spelled
  `repo.query().where(Predicate.all).delete_()`.

- **`fromPGText`'s parameter decides who owns the text.** A reader taking
  `scope const(char)[]` is lent libpq's result buffer for the call, with no
  allocation. Any other reader — `string`, `const(char)[]` without `scope`, or
  `return scope` — is handed an immutable copy it may keep; a `string` reader
  stores it without copying again. A non-`scope` or `return scope` slice used
  to be lent memory freed with the `Result`, so a reader that kept it dangled.
  A reader declared with mutable `char[]` is now a compile error naming the two
  accepted signatures instead of "not callable". Existing readers keep working;
  an unscoped `const(char)[]` reader now pays one allocation per value.

- **`SubQuery`'s `sql` and `params` are no longer public** (breaking for code
  that read them). Only `asSubquery!"field"()` builds one, so a hand-written
  multi-column SELECT cannot reach the EXISTS membership test, which names a
  single column.

- **`listen()` refuses a pooled connection** (breaking: `QueryClientError`,
  nothing reaches the server). It passes to other borrowers and is replaced
  when a notification arrives while idle, so a subscription on it never
  delivered; LISTEN on a dedicated `Connection`. A raw `exec("LISTEN …")` is
  not caught.

### Fixed

- **Non-ASCII column names collided in generated index names and `load!`
  aliases.** Only ASCII bytes were kept, so two Cyrillic columns produced one
  index name and one join alias. Bytes above 0x7F are now identifier
  characters, as PostgreSQL's lexer treats them; `orderBy(string)` and
  `@defaultOrder` accept a bare non-ASCII name and fold only ASCII letters, as
  the server does.

- **A `load!` alias over 63 bytes was truncated by the server**, so hydration
  missed the joined column, or left the relation empty when it was the primary
  key. The alias is the relation field plus the column; one that long is now a
  compile error naming both.

- **A failed rollback at pool release was silent.** If the ROLLBACK of a
  transaction a borrow left open could not be sent, the release returned
  quietly and the borrow never learned its writes were gone. The connection is
  now replaced and the failure reported as `QueryClientError`, like the open
  transaction itself.

- **`~F!(M, "f").inSubquery(sub)` returned no rows once the subquery yielded a
  NULL** (breaking: NULL rows now land in the complement). It emitted SQL
  `NOT IN`, which is never true when the set contains a NULL. Membership is now
  `EXISTS` / `NOT EXISTS`, so `p` and `~p` split the rows exactly: a NULL is
  simply not in the set, and a row whose own column is NULL is in the
  complement, as Django's `exclude()` and EF Core return it.

- **`whereIn!"f"([])` and `.contains([])` did not compile.** The literal `[]` is
  a `void[]`; it now matches no rows, as an empty typed slice already did.

## [0.3.2] - 2026-10-29

### Added

- **`peque:migrate`: migrations that take an application context** — a
  migration declaring `up(ref Transaction tx, ref C ctx)` receives the value
  passed to `Migrator.migrate(ctx)`, inside the transaction that records it, for
  data migrations that need keys or configuration. Plain `migrate()` on a list
  containing one is a compile error, as are a context-taking `down()` and
  `enum transactional = false` on such a migration.

### Changed

- **`Migrator.migrate` is now a template** (breaking only for code taking its
  address: `&m.migrate` no longer compiles). Calls are unaffected.

---

## [0.3.1] - 2026-10-17

### Added

- **Custom types** — a type declaring
  `static T fromPGText(scope const(char)[] text, PGType oid)` and
  `PGValue toPGValue() const` works everywhere a built-in does, including as
  `Nullable!T` and `T[]`; build the value with `PGValue.fromText`. Covers
  extension types such as PostGIS `geometry`. See *Custom types* in the README.

- **`pgTypeName(PGType)`** — a type's name without `std.format`, which
  `to!string` on the enum pulls in at a noticeable compile-time cost. Returns
  `"UNKNOWN"` for an OID that is not a member.

### Fixed

- **The pool lent connections the server had already terminated** — after a
  server restart, `pg_terminate_backend` or `idle_session_timeout`, the next
  borrower's first statement failed with `FATAL: terminating connection`. The
  pre-use check now also replaces a connection with unread input on its socket.

- **Binding one model twice in a `Registry` is now a compile error** (breaking),
  including through `MergeRegistries`. It compiled silently, and `schemaSQL`
  emitted the model's `CREATE TABLE` twice.

- **`getPgTypeInfo` crashed on an OID it did not know** — `SwitchError`, or
  SIGILL under `-release`, for any user-defined, extension or newer type in a
  result. Its array type is now reported as `GUESS`.

---

## [0.3.0] - 2026-09-04

### Added

- **`peque:orm`** — compile-time ORM: model registry, schema generation,
  QuerySets and CRUD. `select!DTO` projects into a flat struct whose members are
  columns on the queried table; `@field(related: "partner.name")` projects a
  value reached through a relation, sharing its `LEFT JOIN` with
  `where`/`orderBy`/`load!`. Relation paths and the field names in
  `@uniqueTogether` / `@indexTogether` / `@uniqueIndexTogether` are validated at
  compile time. **Experimental** — the API may break on a minor version bump.
- **`peque:migrate`** — file-based migration runner with rollback and opt-in
  checksum pinning. **Experimental**, on the same terms.
- **Struct hydration** in the core package, usable without `peque:orm`:
  `ResultRow.as!T` / `Result.as!(T[])`, with a documented dispatch chain (user
  constructor, `fromRow` factory, `@model` strict mapping, annotated-fields
  mapping, `@autoHydrate` convention mapping). Column names come from one
  resolver shared by DDL, CRUD, QuerySet and hydration: `camelToSnake` of the D
  member name with runs of capitals kept whole (`myURL` is `my_url`), or
  `@field("col")` for an exact name. Table names are never derived — `@model`
  always takes the name, so renaming a struct cannot rename a table.
- **`timezone` on `Connection`** — pins the session `TimeZone` at connect via
  `set_config()`, so an unknown zone fails the connection. It is its own
  argument on every constructor rather than a key in the libpq `string[string]`
  map, and `makeVibePool` / `connectViaEnvParams` forward it. It governs only
  what the *server* renders; values peque sends and reads are
  session-independent regardless.

  **Breaking**: `timezone` precedes `ws`, so a `WaitStrategy` passed as the
  sixth positional argument must now be named — `ws: myStrategy`.
- **`groupByRaw!("name", "SQL expr")`** on `QuerySet` / `GroupedQuerySet` — an
  expression as a GROUP BY key, emitted into both `GROUP BY` and the SELECT
  list, which `annotate!` alone cannot do. Embedded verbatim, so trusted
  literals only. `groupBy!` now also works on `GroupedQuerySet`, so column and
  expression keys compose in either order.
- **`select!DTO` rejects a partly-annotated DTO** — without `@autoHydrate` the
  unannotated members were SELECTed and then left at `.init`. Now a compile
  error: annotate every member, or add `@autoHydrate`.
- **`@pgType` may not contradict the D type about time zones** —
  `@pgType("TIMESTAMPTZ") DateTime` and the like are now a `static assert`. The
  cast would run in the session `TimeZone`, storing a server-dependent instant.

### Changed

- **Temporal conversions no longer guess a time zone** (breaking). One rule
  covers all of them: peque returns what the value contains, possibly less, but
  never more. `timestamp` → `Date` still drops the time, while `timestamptz` →
  `DateTime`/`Date` and `timestamp` → `SysTime` now throw `ConversionError`
  naming the fix. Each was previously a silently different answer per server.
  The check follows the value's rendering rather than its OID, so array elements
  are covered too.
- **Every `SysTime` is returned in UTC.** The attached zone used to follow two
  rules, so two rows of one result set could print in different zones. Render
  with `.toLocalTime()` / `.toOtherTZ(tz)`; instants and comparisons are
  unaffected.
- **Exception tree redesigned** (breaking). Everything peque throws derives from
  `PequeException`, so a single `catch` covers the library. New types:
  `QueryClientError` and `QueryServerError` under `QueryError`; `IntegrityError`
  (SQLSTATE class 23, with an `IntegrityKind`) and `SerializationError`
  (class 40) under that; `NotSupportedError`; `LibpqLoadError`; and
  `ResultError` grouping `RowNotExistsError` and `ColNotExistsError`.
  `QueryEscapingError` moved under `QueryClientError`.

  Reclassified: libpq transport failures (`PQsendQuery`, `PQflush`,
  `PQconsumeInput`, `poll()`) raise `ConnectionError` — the link is broken, not
  the statement. COPY TO/FROM STDOUT, nested `exists!()` and `waitNotifications`
  without a timed `WaitStrategy` raise `NotSupportedError`.

  Exceptions now carry structured fields rather than only a message:
  `QueryServerError` has `sqlstate`, the backend diagnostics and
  `isRetriable()`; `ConversionError` has the source and target types and the
  offending value; the result errors carry the index or name, the result size
  and the columns that were available.
- **A dynamic build that cannot load `libpq` throws `LibpqLoadError`** instead
  of tripping `assert(0)`, which halted with no message under `-release`. It is
  a sibling of `ConnectionError`, not a subclass: no connection can succeed in
  the process, so retrying is pointless.
- **Conversion failures no longer escape peque's hierarchy** (breaking).
  `std.conv.ConvException`, `core.time.TimeException`, `std.json.JSONException`
  and `std.uuid.UUIDParsingException` used to propagate out of value conversion,
  so `catch (PequeException)` missed malformed text for most of the type table.
  All are now translated to `ConversionError`, preserving the original message —
  including `get!byte` on an out-of-range value, previously
  `ConvOverflowException`.
- `ConversionError` now reports `sourceType`, `targetType` and the offending
  `value` at every throw site, in both directions.
- The exception types are now re-exported from `peque` and `peque.orm`;
  `catch (QueryError)` after `import peque;` was previously an undefined
  identifier.

### Fixed

- **A nested `transaction()` silently committed the OUTER transaction** (breaking
  — it now throws `QueryClientError`). PostgreSQL ignores a nested `BEGIN`, so
  the inner `COMMIT` committed the enclosing transaction and the outer rollback
  did nothing: work the caller believed was rolled back was committed instead.
  The check reads libpq's protocol state, so it also catches a transaction
  opened by a bare `exec("BEGIN")`. `savepoint()` remains the way to nest, and
  `Connection.transactionStatus()` is now public.

- **A pooled connection could carry an open transaction into the next
  borrower** — the health check asked only `PQstatus`, which says nothing about
  transaction state. The pool now rolls back before releasing the slot. That
  rollback discards the borrow's writes, so a leak is reported as
  `QueryClientError` rather than losing data silently; when the borrow itself
  threw, the rollback is quiet and the caller's exception propagates unchanged.

- **BC dates and years past 9999 could be read but not written.** PostgreSQL
  rejects D's `-0001-06-15` (it counts BC from 1 and wants `0002-06-15 BC`) and
  reads the leading sign of `+12345-01-01` as the start of a UTC offset. The
  year is now rewritten on the way out for `Date`, `DateTime` and `SysTime`, so
  a value peque can read is one it can write.
- **`SysTime` values were written using the session's time zone, silently
  shifting the instant.** `SysTime.toString` omits the UTC offset for
  `LocalTime()` values — what `Clock.currTime` returns — so PostgreSQL received
  a naked wall clock and read it in the *session* `TimeZone`: a host in
  `Europe/Kyiv` writing to a session in `UTC` stored everything three hours in
  the future, with no error. Values are now normalised with `.toUTC` first.
- **`infinity` / `-infinity` timestamps crashed.** The parser sliced these
  8-9 byte values as if they were `YYYY-MM-DD` — an `ArraySliceError` in a debug
  build and a **segfault under `-release`**. They now map to the D type's
  `.max`/`.min`.
- **`BC` dates silently returned the wrong year** for `Date`, `DateTime` and
  naive `timestamp` → `SysTime`: the suffix was dropped, so `0044-03-15 BC` read
  back as year 44 instead of -43. All timestamp paths now map PostgreSQL's BC
  years to D's astronomical numbering (1 BC = year 0).
- **`timestamptz` values rendered in local mean time could not be read at all.**
  Timestamps predating a zone's adoption of standard time carry a UTC offset
  with *seconds* (`+02:02:04`), and with a negative offset year 1 is pushed into
  the `BC` era — both rejected by `std.datetime`'s parser. Writing `SysTime.init`
  to a column was enough to trigger it, as was any date before the 1880s.
- **Array elements decoded by string length.** They carry no type OID, and the
  zoned/naive choice was made by `length == 19`: a naive value with fractional
  seconds is longer, so it came back in the *client's* local time, and
  `infinity` is shorter, so it was rejected as "too short". The decision now
  follows the rendering.
- **`const` / `immutable` values could not be passed as query parameters.**
  `is(T == DateTime)` is false for `immutable(DateTime)`, so such a value
  matched no `convertToPG` overload at all. `Date`, `DateTime`, `SysTime`,
  `JSONValue`, `UUID` and `Nullable!T` now match through qualifiers.
- A year outside D's representable range (it stores a year in a `short`, while
  PostgreSQL reaches 294276) now reports that plainly instead of `Invalid
  format`. A malformed UTC offset such as `+0230` is rejected rather than
  silently read as `+02:00`.

### Documentation

- **Which name goes where** — peque takes the D field name wherever it names a
  model member, and a SQL name only where no D name exists. `Target.columns!`'s
  error suggests the D field and lists the available ones, mirroring the schema
  UDAs' message.
- **Fields named after D keywords** — `@field("version") int version_;`. The D
  side keeps the underscore everywhere; only the emitted SQL drops it.
- **Where a column default belongs** — a D field initialiser for compile-time
  constants, `applyDefaults()` for computed values, and `@pgDefault` for
  database-level declarations only. `@pgDefault` never affects what peque
  inserts, which was undocumented and led to `@pgDefault("now()")` silently
  storing `SysTime.init`.

---

## [0.2.0]

### Added

- **LISTEN/NOTIFY** support via `Connection.listen`/`unlisten`.
- **Connection pool** (`peque.pool`) — Connection pool implementation.
- **Prepared statements** — `Connection.prepare(name, sql)` registers a
  server-side prepared statement and returns a move-only `PreparedStatement`
  handle; its destructor issues `DEALLOCATE` automatically.
- **`Connection.execMulti`** — execute multiple `;`-separated statements in a
  single call, checking each result.
- **`escapeIdentifier`** — safe quoting of SQL identifiers (also used
  internally by `listen`/`unlisten`).
- **`UUID` support** — `std.uuid.UUID` values round-trip as PostgreSQL `uuid`.
- **`Nullable!U[]` array conversion** — 1-D arrays with `Nullable!U` elements
  now round-trip; SQL NULL elements decode to empty `Nullable`s.
- **`ResultRow.nfields`** — column count on a row (mirrors `Result.nfields`).
- **`peque:vibe`** — vibe.d fiber-aware integration.

### Fixed

- **`Connection.close()` under GC finalization** — `close()` on a
  never-connected or already-finalized handle is now a safe no-op instead of
  throwing `AssertError` (hit when a GC-owned `ConnectionPool` was finalized).
- **Float parameter precision** — float parameters are serialized with
  round-trip-exact significant digits (`%g`-style); fixed-point `%.20f` used
  to zero magnitudes below ~5e-21 and truncate small values. `real`
  parameters are formatted by an exact pure-D decimal engine
  (`peque.converter.decimal`) — full 36-digit precision where `real` is IEEE
  binary128 (AArch64), where Phobos's `%g` silently falls back to double
  precision.
- **Correctly rounded float results** — float8/float4/NUMERIC result values
  are parsed by `peque.converter.decimal.parseExactFloat` (correct rounding,
  half to even, on every platform); `std.conv` could be off by the last ulp
  where `real` has no extra precision over `double` (e.g. AArch64 macOS).
- **Native parameter OIDs** — integer and float parameters are declared as
  `INT2`/`INT4`/`INT8`/`FLOAT4`/`FLOAT8` instead of `NUMERIC` (`ulong` and
  `real` stay `NUMERIC`), so indexed comparisons like `WHERE id = $1` use
  btree indexes again. Arrays inherit the native OIDs.
- **Release-mode safety guards** — the NUL-byte check on string parameters is
  now a runtime `enforce` (`ConversionError`) instead of an `assert` that
  vanished in `-release` builds.
- **Result conversion errors survive `-release`** — data-driven `assert(0)`s
  in `convertTextTypeToD` (bad boolean text, pg type unmappable to the
  requested date/JSON type) now throw `ConversionError` instead of being
  compiled out.
- **Wide-string result conversion** — text columns read into `wstring` /
  `dstring` are now transcoded instead of byte-cast (which yielded garbage).
- **Array NULL elements** — an unquoted `NULL` in an array is a SQL NULL:
  empty element in `Nullable!U[]`, `ConversionError` for non-nullable element
  types. A quoted `"NULL"` stays the literal string.
- **COPY no longer hangs the connection** — `COPY ... TO/FROM STDOUT/STDIN`
  is rejected with `QueryError` instead of spinning at 100% CPU; the
  connection stays usable.
- **Non-blocking protocol edge cases** — the `PQflush` retry loop now waits
  readable-or-writable and consumes input (write-only wait could deadlock),
  and multi-statement `exec` no longer blocks inside `PQgetResult` after the
  first statement.
- **`serverVersion` on PostgreSQL 10.x** — 10.5 was reported as 10.0.5
  (off-by-one in the two-/three-part format cutoff).
- **Float special values** — `NaN`, `Infinity`, and `-Infinity` now round-trip
  correctly through `execParams` and result deserialization.
- **`escapeString`** — empty string no longer panics; null bytes are now
  rejected with `QueryEscapingError` before reaching `PQescapeStringConn`.
- **Row column bounds check** — `row[intIndex]` with an out-of-range index now
  throws `ColNotExistsError`, matching the `row["name"]` overload; previously
  it read silently as NULL.

### Changed

- **Async-only query path** — Use postgresql async infrastructure under the hood.
- **JSON parameters are sent as `jsonb`** — `JSONValue` parameters are now
  declared with the `JSONB` OID instead of `JSON`.

---

## [0.1.0] - 2026-02-22

### Added

- **`Connection.transaction()`** — RAII transaction helper. Calls `BEGIN` before
  the delegate and, on success, commits or rolls back depending on the `OnSuccess`
  template parameter. On exception the transaction is always rolled back
  automatically.

- **`Transaction` struct** — restricted connection handle passed into the
  `Connection.transaction()` delegate. Exposes `exec`, `execParams`, and
  `escapeString` but hides `commit()` and `rollback()`, making accidental early
  transaction termination a compile-time error rather than a silent runtime bug.

- **`OnSuccess` enum** — template parameter on `Connection.transaction()`
  controlling what happens when the delegate returns normally.
  `OnSuccess.commit` (default) commits; `OnSuccess.rollback` rolls back — useful
  for dry-runs and test helpers that must not persist changes.

- **`Transaction.savepoint()`** — RAII savepoint support for partial rollbacks
  within an open transaction. On exception only the savepoint changes are rolled
  back; the enclosing transaction remains intact. Savepoints may be nested
  arbitrarily. The delegate receives the same `ref Transaction` as
  `Connection.transaction()`, so business logic functions work at any nesting
  depth without modification. `OnSuccess.rollback` is supported.

- **Nullable type support** — `value.get!(Nullable!T)` returns `Nullable!T.init`
  for NULL columns instead of throwing `ConversionError`. Works for all supported
  value types.

- **JSON / JSONB support** — PostgreSQL `json` and `jsonb` columns are
  deserialized as `string`.

- **`Transaction` and `OnSuccess` exported** from the top-level `peque` package.

### Fixed

- `ResultRow` and `ResultValue` copyability — ref-count increment on copy now
  works correctly; previously copying could lead to double-free.
- `errorMessage` borrow lifetime — fixed potential dangling reference.
- Date and `DateTime` conversion to PostgreSQL format — edge cases in formatting
  handled correctly.
- `PGValue` conversion — added overflow and null checks when converting D values
  to PostgreSQL parameter format.

### Changed

- `exec` and `execParams` both call `ensureQueryOk()` automatically and
  consistently. `ensureQueryOk()` remains public on `Result` for advanced use
  cases, but normal usage after `exec`/`execParams` no longer requires it.

### Infrastructure

- CI now tests against multiple PostgreSQL server versions.
- Added ARM architecture test coverage.
