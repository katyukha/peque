# Peque — PostgreSQL client for D

Peque is a PostgreSQL client for the D programming language: a lightweight
[libpq](https://www.postgresql.org/docs/current/libpq.html) wrapper, plus
optional subpackages providing a compile-time ORM, a migration runner and
vibe.d integration.

It uses `SafeRefCounted` (from `std.typecons`) to manage libpq objects
deterministically — connections and results are freed as soon as they go out of
scope, without depending on the GC. The ORM and migration layers are separate
subpackages, so a project that only wants the binding pays nothing for them.

## Features

- Reference-counted `Connection` and `Result` — deterministic cleanup, no GC dependency
- Parameterized queries via `execParams` — SQL injection safe by design
- Automatic bidirectional type conversion between PostgreSQL text format and D types
- `Nullable!T` support for NULL columns
- RAII transaction helper with auto-commit / auto-rollback on exception
- Configurable transaction isolation level (`readCommitted`, `repeatableRead`, `serializable`, `serverDefault`)
- Savepoint support for partial rollbacks within a transaction
- Static or dynamic (`bindbc-loader`) loading of `libpq`
- **`peque:orm`** — compile-time ORM with type-safe WHERE predicates, QuerySet, and schema generation
- **`peque:migrate`** — compile-time D-struct migration runner with rollback and opt-in checksum pinning
- **`peque:vibe`** — vibe.d fiber-aware integration (`VibeWaitStrategy` + `VibeConnectionPool`)

## Status of the subpackages

`peque:orm` and `peque:migrate` are **experimental**. They are used and tested,
but their APIs are still moving: expect breaking changes on a **minor** version
bump, not only a major one. Pin an exact version if that matters to you. The
core package (`Connection`, `Result`, the converters, the pool) is stable by
comparison — breaking changes there are rare and called out in the changelog.

The `peque:orm`, `peque:migrate` and `peque:vibe` subpackages were implemented
with heavy use of AI coding assistants running in an autonomous mode. Every
change is covered by the test suite described in [Running tests](#running-tests)
and reviewed before merging, but the volume of generated code is large, so treat
these subpackages with the scrutiny you would give any young dependency.

## Supported types

| D type | PostgreSQL type |
|---|---|
| `string` | `text`, `varchar`, `char`, … |
| `JSONValue` | `json`, `jsonb` |
| `int`, `long`, `short` | `integer`, `bigint`, `smallint` |
| `float`, `double` | `real`, `double precision` (incl. `NaN`, `Infinity`, `-Infinity`) |
| `bool` | `boolean` |
| `UUID` | `uuid` |
| `Bytea` | `bytea`, see [Binary data](#binary-data-bytea) |
| `Date` | `date` |
| `DateTime` | `timestamp` |
| `SysTime` | `timestamptz` |
| `T[]` | one-dimensional arrays |
| `Nullable!T` | any nullable column |
| your own type | see [Custom types](#custom-types) |

### Custom types

A type peque does not know, such as an extension type like PostGIS `geometry`
or an application's own value type, plugs in by declaring how it is written
and read:

```d
import std.conv      : to;
import peque.pg_type : PGType;

struct Money {
    private long cents;
    this(long c) { cents = c; }

    enum pgType = PGType.INT8;

    string toPGText() const {
        return cents.to!string;
    }

    static Money fromPGText(scope const(char)[] text, PGType oid) {
        return Money(text.to!long);
    }
}
```

`Money` then works everywhere a built-in does: `execParams` parameters, model
fields, hydration, `select!DTO` and QuerySet predicates, and also as
`Nullable!Money` and `Money[]`.

Writing:

- **`toPGText`** returns the value's text form; `string`, `char[]` or
  `const(char)[]` will do. peque adds the terminator libpq needs, and refuses
  a NUL inside the text, where libpq would cut the value.
- **`toPGBinary`**, optional, returns the bytes of the type's binary
  representation, as `const(ubyte)[]`, or as `immutable(ubyte)[]`, which is
  sent without a copy. A parameter of such a type is sent in binary, and the
  type must declare `pgType`: PostgreSQL decodes binary by the parameter's
  type, so untyped bytes would be read as whatever type the query implies. An
  array parameter is sent as text, so an array of a type without `toPGText`
  does not compile.
- **`pgType`** names the PostgreSQL type at compile time: a built-in type, a
  member of `PGType` other than `GUESS`. It types every value, also a NULL
  `Nullable!Money` and an empty `Money[]`, and in `peque:orm` it is the column
  type of a `Money` field, which the field's own `@pgType("...")` overrides.
  Without it, values go out as `PGType.GUESS` (oid 0)
  and PostgreSQL infers the type from the query, which is right for
  `INSERT INTO t (geom) VALUES ($1)`. An extension type relies on that, since
  its oid is assigned at `CREATE EXTENSION` time and differs between
  databases; where inference is not enough, such as `ST_Distance($1, $2)`, cast
  in the SQL (`$1::geometry`).
- **`PGValue toPGValue() const`** builds the parameter itself, for full
  control such as an oid resolved at runtime. It cannot be combined with
  `toPGText` or `toPGBinary`. A text value is `PGValue.fromText(oid, text)`, a
  binary one `PGValue(oid, PGFormat.BINARY, bytes)` with no terminator
  (`PGValue` is in `peque.converter`, `PGFormat` in `peque.pg_format`). An
  array of a type whose `toPGValue` returns binary throws `ConversionError`.

Reading:

- **The parameter says who owns the text.** With `scope const(char)[]`, as
  above, the reader borrows libpq's result buffer for the call: it parses the
  text, and nothing is allocated. A reader that keeps the text declares
  `fromPGText(string text, PGType oid)` instead and is handed an immutable copy
  it can store as is. A `const(char)[]` without `scope` makes no promise, so it
  gets the copy too.
- **`oid` is `PGType.GUESS` for array elements**, so a reader cannot tell types
  apart by oid inside an array.
- **Results are always read as text**, so a type with `toPGBinary` still reads
  with `fromPGText`.

**Attributes are inferred.** `@safe` hooks give a `@safe` conversion, also
through `Nullable!T` and `T[]`; peque neither requires nor vouches for it.

### Binary data (`bytea`)

`Bytea` holds the bytes of a `bytea` column in its `bytes` field, an
`immutable(ubyte)[]`:

```d
import std.base64 : Base64;

auto avatar = Bytea(Base64.decode(encoded));   // keeps a copy of the bytes
conn.execParams("UPDATE res_partner SET avatar = $1 WHERE id = $2", avatar, id);

const(ubyte)[] bytes = conn.execParams(
    "SELECT avatar FROM res_partner WHERE id = $1", id)[0][0].get!Bytea.bytes;
```

- **Use `Bytea`, not `ubyte[]`.** `ubyte[]` converts like any other integer
  array, to `smallint[]`, and a model field declared `ubyte[]` gets a
  `SMALLINT[]` column.
- **It is an ordinary custom type**: `toPGBinary` sends a parameter in binary,
  the bytes as they are, so no byte needs escaping; `toPGText` writes an array
  element in bytea's hex form; `pgType` is `PGType.BYTEA`.
- **It is read from bytea's hex text form**, which the server sends while
  `bytea_output` is `hex`, the default. Under `escape`, reading throws
  `ConversionError`.
- **Empty is not NULL.** `Bytea(null)` is an empty bytea; a nullable column is
  `Nullable!Bytea`.
- **Arrays work both ways.** In the ORM, a `Bytea` field maps to `BYTEA`; a
  `Bytea[]` field needs `@pgType("BYTEA[]")`, as other arrays do.

### Time zones

`SysTime` is an **instant**; `DateTime` is a **wall clock**. Which one you pick
decides whether the value survives a change of server, and the two are not
interchangeable.

A `SysTime` is normalised to UTC on the way out, so what you write means the same
thing whatever the server's session `TimeZone` is set to. This matters more than
it sounds: `SysTime.toString` omits the UTC offset for values in `LocalTime()` —
what `Clock.currTime` returns — so without the normalisation PostgreSQL would
read a naked wall clock and apply its own session zone.

```d
partner.createdAt = Clock.currTime;   // stored as the instant it names
```

Reading a `timestamptz` into a `DateTime` is refused with a `ConversionError`:
`DateTime` has nowhere to keep the offset, so the value would silently become
whatever wall clock the server's `TimeZone` renders — a different answer on a
different server. Use `SysTime`, or `string` for the raw text.

### Pinning the session zone

Nothing above depends on the server's `TimeZone` — that is the point of the
normalisation. What *does* depend on it is anything **PostgreSQL renders**:
`now()::text`, `to_char`, a `timestamptz` cast to text in a raw query. That
setting comes from the server's configuration or the client's `PGTZ`, so the same
code can print different times on two machines. Pin it at connect:

```d
auto c = Connection(
    dbname: "mydb", user: "myuser", password: "secret",
    host: "localhost", port: "5432",
    timezone: "UTC",              // applied once, on connect
);
```

Every constructor takes it, as a separate argument that sits between the
connection parameters and the wait strategy — connection *parameters* go to libpq
untouched, and `timezone` is peque's setting, not libpq's:

```d
auto c = Connection(params, "UTC");              // string[string] params
auto c = Connection(connStr, "UTC");             // conninfo string
auto pool = makeVibePool(8, params, "UTC");      // every connection in the pool
auto c = connectViaEnvParams(defaults, "UTC");
```

An unknown zone fails the connection rather than leaving one whose rendering
quietly differs from what you asked for.

Deliberately connect-time only: a pooled connection keeps its session state
across borrows, so setting the zone per request would leak one request's zone
into whoever borrows that connection next. For a per-user zone, convert at the
edges or say `AT TIME ZONE $1` in the query.

Two libpq mechanisms do the same job from outside the code, and work with peque
without any of the above: the **`PGTZ`** environment variable, and libpq's
`options` connection keyword (`options=-c timezone=UTC`). Both travel in the
startup packet — `pg_settings.source` reads `client` rather than `session` — so
they are useful for pinning a zone you do not want to hard-code. `timezone` is
not a libpq keyword itself; passing one to libpq is an "invalid connection
option" error, which is why peque strips its own key before connecting.

### Reading values back

Values always come back in **UTC**, whatever offset the server rendered — one
rule, so two rows of a result set cannot print in different zones. The instant is
what peque guarantees; to display one, convert explicitly:

```d
auto ts = row["created_at"].get!SysTime;
ts.toUTC;                                              // canonical form
ts.toOtherTZ(PosixTimeZone.getTimeZone("Europe/Kyiv"));  // for display
```

For an application serving users in several zones: store instants as
`timestamptz`/`SysTime`, keep each user's zone as an **IANA name**
(`"Europe/Kyiv"`, not `"+03:00"` — offsets change with DST), and convert only
when rendering. Grouping by a user's local day belongs in SQL, where the zone
database does the work — including the DST transitions that make a local day 23
or 25 hours long. `groupByRaw!` takes an expression as a group key:

```d
@autoHydrate
struct DayCount { DateTime localDay; long n; }

auto rows = repo.query()
    .where!"userId"(userId)
    .groupByRaw!("localDay",
                 `date_trunc('day', _m.created_at AT TIME ZONE 'Europe/Kyiv')`)
    .annotate!("n", "COUNT(*)")
    .orderBy("local_day")
    .select!DayCount();
```

Use a named zone rather than a bare offset: `AT TIME ZONE '-05:00'` follows POSIX
sign conventions and shifts the *opposite* way from what the string suggests,
while `'America/New_York'` applies the real rules for that date.

A `groupByRaw!` expression is embedded verbatim and cannot carry bound
parameters, so it must be a trusted literal. When the zone itself is a runtime
value — each user's own — bind it through `execParams` instead of building the
SQL by concatenation:

```d
auto rows = c.execParams(`
    SELECT date_trunc('day', created_at AT TIME ZONE $1) AS local_day,
           count(*)                                      AS n
      FROM visits
     WHERE user_id = $2
     GROUP BY 1 ORDER BY 1`, userTz, userId).as!(DayCount[]);
```

Two things `timestamp` (without a zone) is still right for: a **future local
event** — "09:00 in Kyiv on 2027-03-15" must keep its wall clock plus a zone
name, because the zone's rules may change before then and a precomputed instant
would silently become the wrong local time — and values that are not instants at
all, such as a business date, which belongs in `Date`.

## Installation

`dub.json`:
```json
"dependencies": {
    "peque": "~>0.6.0"
}
```

`dub.sdl`:
```
dependency "peque" version="~>0.6.0"
```

Sub-packages are opt-in:

```
dependency "peque:orm"     version="~>0.6.0"   // ORM layer
dependency "peque:migrate" version="~>0.6.0"   // migration runner
dependency "peque:vibe"    version="~>0.6.0"   // vibe.d integration
```

Choose a configuration depending on how you want to link `libpq`:

| Configuration | Description |
|---|---|
| `libraryStatic` | Static library — links `libpq` directly |
| `libraryDynamic` | Dynamic library — loads `libpq` at runtime via `bindbc-loader` |

Compilers: DMD 2.113 or newer, or LDC 1.41 or newer. DMD before 2.113
miscompiles struct returns such as `repo.insert(r)`, so `.id` on the result can
read freed memory; DUB refuses to build peque with it.

## Quick start

```d
import peque;
import std.stdio;

auto c = Connection(
    dbname: "mydb",
    user:   "myuser",
    password: "secret",
    host:   "localhost",
    port:   "5432",
);

// Raw SQL — fine for DDL or trusted input
c.exec("
    CREATE TABLE IF NOT EXISTS items (id serial, name text, qty int);
    INSERT INTO items (name, qty) VALUES ('apple', 5), ('banana', 3);
");

// Parameterized query — SQL-injection safe
auto res = c.execParams(
    "SELECT name, qty FROM items WHERE qty > $1", 2);

foreach (row; res)
    writeln(row["name"].get!string, ": ", row["qty"].get!int);

// Nullable column
auto maybeQty = res[0]["qty"].get!(Nullable!int);
if (!maybeQty.isNull)
    writeln(maybeQty.get);
```

## Prepared statements

`Connection.prepare()` registers a server-side prepared statement and returns a
move-only `PreparedStatement` handle. Its destructor issues `DEALLOCATE`
automatically when it goes out of scope.

```d
auto stmt = conn.prepare("find_user",
    "SELECT id, name FROM users WHERE id = $1");

auto result = stmt.exec(42);
// stmt goes out of scope → DEALLOCATE find_user sent automatically
```

Useful when the same query runs many times in the same connection session — the
server parses and plans it once.

## Transactions

`Connection.transaction()` runs a delegate inside a `BEGIN`/`COMMIT` block.
On exception the transaction is always rolled back. If the connection was lost,
the server has already rolled it back, so peque sends nothing and you get the
error that reported the loss. The delegate receives a
`ref Transaction` handle that exposes `exec`, `execParams`, and `escapeString`
but intentionally hides `commit()` and `rollback()` — making accidental early
termination of the transaction a **compile-time error** rather than a silent
runtime bug.

```d
c.transaction((ref tx) {
    tx.execParams("INSERT INTO items (name, qty) VALUES ($1, $2)", "cherry", 10);
    tx.execParams("UPDATE items SET qty = qty - 1 WHERE name = $1", "apple");
});
```

`transaction()` can return a value:

```d
auto newQty = c.transaction((ref tx) {
    tx.execParams("UPDATE items SET qty = qty - 1 WHERE name = $1", "apple");
    return tx.execParams(
        "SELECT qty FROM items WHERE name = $1", "apple")[0][0].get!int;
});
```

Use `OnSuccess.rollback` for dry-runs or test helpers that must not persist
changes:

```d
c.transaction!(OnSuccess.rollback)((ref tx) {
    tx.execParams("DELETE FROM items");
    auto count = tx.execParams("SELECT count(*) FROM items")[0][0].get!long;
    assert(count == 0);
    // transaction is rolled back after the delegate returns
});
```

### Savepoints

`Transaction.savepoint()` creates a PostgreSQL savepoint. On exception, only
the savepoint changes are rolled back — the enclosing transaction remains open
and intact.

```d
c.transaction((ref tx) {
    tx.execParams("INSERT INTO items (name, qty) VALUES ($1, $2)", "date", 7);

    try {
        tx.savepoint((ref tx) {
            tx.execParams(
                "INSERT INTO items (name, qty) VALUES ($1, $2)", "elderberry", 2);
            throw new Exception("changed my mind");
            // only the elderberry insert is rolled back
        });
    } catch (Exception e) {}

    // date is still in the transaction and will be committed
});
```

### Units of work in generic code

`Transaction` also has `transaction()`, which creates a savepoint. A function
generic over the query context can then make its work atomic whatever it is
given: on a `Connection` it runs its own transaction, inside a caller's
transaction it nests as a savepoint, and a failure undoes only its own
statements.

```d
void transfer(Ctx)(ref Ctx ctx, string from, string to, int qty)
if (isQueryContext!Ctx && hasTransaction!Ctx) {
    ctx.transaction((ref tx) {
        tx.execParams("UPDATE items SET qty = qty - $2 WHERE name = $1", from, qty);
        tx.execParams("UPDATE items SET qty = qty + $2 WHERE name = $1", to, qty);
    });
}

transfer(c, "apple", "cherry", 2);       // its own transaction

c.transaction((ref tx) {
    transfer(tx, "apple", "cherry", 2);  // a savepoint in this transaction
});
```

`hasTransaction` is optional: a wrapper that only forwards queries still
satisfies `isQueryContext`. The `Transaction` version takes no isolation level,
because a savepoint runs at the level of the transaction around it.

### Isolation levels

```d
// Read committed (default)
c.transaction((ref tx) { ... });

// Repeatable read
c.transaction!(OnSuccess.commit, IsolationLevel.repeatableRead)((ref tx) { ... });

// Serializable — may abort; application must be prepared to retry
c.transaction!(OnSuccess.commit, IsolationLevel.serializable)((ref tx) { ... });

// Server default — defers to postgresql.conf / ALTER ROLE / ALTER DATABASE
c.transaction!(OnSuccess.commit, IsolationLevel.serverDefault)((ref tx) { ... });
```

---

## ORM (`peque:orm`)

> **Experimental.** The API is still moving — expect breaking changes on a
> minor version bump. Implemented with heavy use of AI coding assistants in
> autonomous mode; see [Status of the subpackages](#status-of-the-subpackages).

`peque:orm` is a compile-time ORM that generates SQL from model UDA metadata.
Nothing is reflected at runtime — all column names, table names, and SELECT
lists are computed by the compiler.

### Model definition

```d
import peque.orm;

@model("res_partner")
struct Partner {
    @primaryKey int    id;
    @field      string name;
    @field      string email;
    @field      bool   active;
}
```

A bare `@field` maps the member to its `snake_case` column: `createdAt` is the
column `created_at`. Runs of capitals stay whole, so `myURL` is `my_url`, not
`my_u_r_l`. Only ASCII letters take part: a non-ASCII member such as `назва`
maps to the column `назва` as written, which is also how PostgreSQL treats an
unquoted non-ASCII name — an identifier character, case kept. Name the column
explicitly whenever the conversion is not what you want — that is also how you
address a legacy or mixed-case schema:

```d
@model("res_partner")
struct Partner {
    @primaryKey          int     id;
    @field               string  name;        // -> name
    @field               SysTime createdAt;   // -> created_at
    @field("XMLPayload") string  payload;     // -> XMLPayload, exactly
}
```

Table names are never derived — `@model` always takes the name, so renaming a D
struct cannot silently rename a table.

### Column constraints and indexes

```d
@model("products")
@uniqueTogether!("name", "tenantId")
@checkConstraint("chk_price", "price > 0")
@indexTogether!("categoryId", "active")
@uniqueIndexTogether!("tenantId", "slug")
struct Product {
    @primaryKey                                int    id;
    @field @unique @index                      string sku;
    @field @check("price > 0")                 double price;
    @field @pgDefault("true")                  bool   active;
    @field @pgDefault("0") @pgNotNull          Nullable!int stock;
    @field @pgType("NUMERIC(10,2)")            double cost;
    @field @uniqueIndex                        string slug;
    @field @uniqueIndex(where: "active = true") string externalId;
    @field @ginIndex                           JSONValue metadata;
    @field @hashIndex                          string sessionToken;
    @field @gistIndex                          string location;
}
```

Index name convention (all checked against PostgreSQL's 63-byte limit at compile time):

| UDA | Prefix | Method |
|---|---|---|
| `@index` | `idx_` | btree (default, no `USING`) |
| `@uniqueIndex` | `uniq_` | btree |
| `@ginIndex` | `gin_` | `USING gin` |
| `@gistIndex` | `gist_` | `USING gist` |
| `@hashIndex` | `hash_` | `USING hash` |
| `@indexTogether` | `idx_` | btree |
| `@uniqueIndexTogether` | `uniq_` | btree |

A `@many2one` column gets a btree index as well, named as `@index` would name
it (`idx_{table}_{column}`), unless an index already serves it: the primary
key, `@unique`, `@index`, `@uniqueIndex`, or the first column of
`@uniqueTogether`, `@indexTogether` or `@uniqueIndexTogether`. A partial, hash,
GIN or GiST index does not count. PostgreSQL indexes only the referenced side
of a foreign key, so without one, deleting a parent row and `prefetch!` both
scan the whole child table. A partial `@index(where:)` on such a column needs
its own `name:`, since the default index takes the derived one; a derived name
over 63 bytes is a compile error, answered the same way.

### Which name goes where

**Anywhere peque names a model member, it takes the D field name** — `where!`,
`orderBy!`, `groupBy!`, `set!`, `load!`, `prefetch!`, `F!(M, "field")`,
`upsert!`, `Target.columns!`, `@one2many!(Line, "orderId")`, `@defaultOrder`, and
the column lists of `@uniqueTogether!` / `@indexTogether!` /
`@uniqueIndexTogether!`. Those are resolved to columns, so the emitted SQL and
the generated index names are unaffected by the spelling.

SQL names appear only where **no D name exists**:

- raw SQL expressions — `@check`, `@pgDefault`, `@checkConstraint`, and the
  `where:` predicate on the index UDAs;
- names of database objects — `@model("table")`, `@field("col")`,
  `@pgType("…")`, an index's `name:`;
- the junction table and its key columns in `@many2many`, which belong to a
  table that is not a model.

Reaching for the wrong spelling is a compile error that names the mistake and
suggests the other one.

The boundary is sharp, and a single declaration can sit on both sides of it —
**the column list is D, the predicate is SQL**:

```d
@(indexTogether!("queue", "runAt")(where: "state = 'pending'"))
//                        ^^^^^ D field          ^^^^^ SQL column
```

`runAt` is a member peque resolves to `run_at`; `state` is inside an expression
peque passes to PostgreSQL untouched, so it has to be the column. The rule
answers it every time: peque resolves names *of your model*, and only what has
no D name stays SQL.

### Fields named after D keywords

A column may be named `version`, `default`, `module` or any other D keyword,
which no member can be. Name the member with a trailing underscore and give
`@field` the real column:

```d
@model("release")
struct Release {
    @primaryKey       int    id;
    @field("version") int    version_;   // column "version"
    @field("default") string default_;   // column "default"
}
```

The D-side spelling stays `version_` everywhere — `where!"version_"(7)`,
`orderBy!("version_")`, the struct member itself — and only the emitted SQL says
`version`. The underscore is a D convention, not a peque one: `camelToSnake`
keeps it, so without the explicit `@field` the column would be `version_` too.

### Identifier quoting

Every identifier peque emits — table, column, junction table and its keys,
constraint names — is double-quoted in the generated SQL. That means a field
called `order`, `end`, `user` or `check` just works, with no keyword list to
fall out of date as PostgreSQL reserves new words:

```d
@model("order")                       // reserved word, fine
struct Order {
    @primaryKey int    id;
    @field      string check;         // reserved word, fine
    @field      int    end;           // reserved word, fine
}
// CREATE TABLE IF NOT EXISTS "order" ("id" SERIAL PRIMARY KEY, "check" TEXT …)
```

The consequence to know: **quoted identifiers are case-exact**, so the string
you write in `@model`/`@field` *is* the identifier. Converted names are all
lowercase, so quoting them changes nothing. It matters when mapping a table you
did not create:

```sql
-- Written by someone else, unquoted, so PostgreSQL folded it to lowercase:
CREATE TABLE SaleOrder (OrderDate date);   -- actually stored as saleorder / orderdate
```

```d
@model("saleorder")                        // the folded name, not "SaleOrder"
struct SaleOrder {
    @field("orderdate") Date orderDate;
}
```

Getting this wrong fails loudly with `column "OrderDate" does not exist` rather
than silently reading the wrong data. peque's own synthetic identifiers — table
aliases, joined-column aliases, generated index names — are left unquoted, since
they cannot collide with a keyword.

### Column defaults

peque's `insert` always names **every** column and binds the D field's value.
That has one consequence worth knowing before you reach for `@pgDefault`: a
database-level `DEFAULT` never fires on the peque path, because peque always
supplies a value for the column.

So a default belongs in one of three places, depending on what it is:

| Kind of default | Where it goes |
|---|---|
| Compile-time constant | a D field initialiser — `bool active = true;` |
| Computed per insert | `applyDefaults()` on the model |
| Database-level only | `@pgDefault("…")` |

```d
@model("res_partner")
struct Partner {
    @primaryKey int     id;
    @field      string  name;
    @field      bool    active = true;      // sent on every insert
    @field      SysTime createdAt;

    // Runtime values: called by insert() before the row is written.
    void applyDefaults() {
        if (createdAt == SysTime.init) createdAt = Clock.currTime;
    }
}
```

`@pgDefault` is a **schema declaration**, not an insert behaviour. It puts a
`DEFAULT` in the generated DDL for the benefit of other applications writing to
the table, a later `ALTER TABLE … ADD COLUMN`, and anyone reading the schema —
peque itself overrides it every time.

The trap that follows from this:

```d
@field @pgDefault("now()") SysTime createdAt;   // does NOT give you now()
```

peque sends `SysTime.init`, so the row gets year 1 rather than the server's
clock. Use `applyDefaults` for that, and treat `@pgDefault` as documentation of
what the *database* does when someone else inserts.

(This mirrors how SQLAlchemy splits `default=` from `server_default=`, and
Django `default=` from `db_default=` — a client-side default and a
database-side default are different features.)

### Registry and schema

A `Registry` maps models to repository templates. `schemaSQL` generates
`CREATE TABLE` statements for every model in the registry, followed by the
junction tables its string-form `@many2many` fields name (see
[The junction table](#the-junction-table)).

```d
alias AppReg = Registry!(Bind!(Partner, ModelRepo!Partner));

// On first run / migration:
conn.exec(schemaSQL!AppReg());
```

Its `CREATE TABLE` and `CREATE INDEX` statements are `IF NOT EXISTS`, so
re-running `schemaSQL` creates what is missing, such as a new table or a new
index, and leaves the rest alone. It cannot add a column to a table that
already exists; `addColumnSQL` emits that one column, with the definition
`modelDDL` uses:

```d
// A migration adding Partner.email to a table created without it:
conn.exec(addColumnSQL!(Partner, "email")());  // ALTER TABLE … ADD COLUMN IF NOT EXISTS
conn.exec(schemaSQL!AppReg());                  // then its indexes
```

It takes the D field name. Inline `UNIQUE`, `CHECK` and `REFERENCES` get the
names PostgreSQL gives them in `CREATE TABLE`, so a database upgraded this way
and one created fresh agree. A `NOT NULL` column without `@pgDefault` fails on
a table that already has rows (SQLSTATE 23502). `IF NOT EXISTS` keeps a column
of that name whatever its definition. Since the SQL comes from the current
model, a migration naming a field that is later removed stops compiling.

`Bind!(M, RepoTpl)` associates a model with a repository *template* — one taking
a single query-context parameter. `ModelRepo!M` is the ready-made one for models
needing no custom methods; write your own where they do:

```d
struct PartnerRepo(Ctx) {
    private Ctx* _ctx;
    this(Ctx* ctx) { _ctx = ctx; }
    mixin CRUDMixin!(Partner, Ctx);

    Partner[] findActive() { return query().where!"active"(true).all(); }
}

alias AppReg = Registry!(Bind!(Partner, PartnerRepo));
```

### Getting a repository

peque provides no global session or environment object on purpose. When you know
the model — which is nearly always — name its repository directly:

```d
auto partners = PartnerRepo!Connection(&conn);
auto active   = partners.findActive();

// Inside a transaction, the same repository against a different context:
conn.transaction((ref Transaction tx) {
    PartnerRepo!Transaction(&tx).insert(p);
});
```

That is the ordinary path, and a registry adds nothing to it. What a registry
gives you is the *other* direction: code generic over the model, which cannot
name a repository type because it does not know one yet.

```d
struct AppEnv {
    Connection* conn;

    auto repo(M)() {
        // D cannot chain `!` instantiations, so RegistryRepoFor!(AppReg, M)!Connection
        // does not parse. Resolve the lookup into an alias first.
        alias RepoTpl = RegistryRepoFor!(AppReg, M);
        return RepoTpl!Connection(conn);
    }
}

// Worth it when M is a template parameter — a generic CRUD endpoint, an
// import routine, an admin view — not when you could have written the type.
void deleteAny(M)(ref AppEnv env, int id) { env.repo!M.deleteById(id); }
```

The lookup is compile time: a model with no binding is a compile error naming the
model and the registry, never a runtime null.

The borrowing rule in the next section applies to both forms: a repository — and
an `AppEnv` holding a `Connection*` — does not own its context and must not
outlive it.

### Splitting a registry across modules

`MergeRegistries` concatenates registries, so each module can declare the
bindings for the models it owns and the application assembles the whole:

```d
// crm/models.d
alias CrmReg = Registry!(Bind!(Partner, PartnerRepo));

// billing/models.d
alias BillingReg = Registry!(Bind!(Invoice, ModelRepo!Invoice));

// app.d
alias AppReg = MergeRegistries!(CrmReg, BillingReg);

conn.exec(schemaSQL!AppReg());   // every table, from both modules
```

Merging is a plain concatenation and does not check for duplicates. Binding one
model in two merged registries compiles, and `schemaSQL` then emits its
`CREATE TABLE` twice; `RegistryRepoFor!(AppReg, M)` is what reports it, as a
"Duplicate binding" compile error.

### Repository CRUD

A repository **borrows** its context: it holds a bare `Connection*` (or
`Transaction*`) and neither owns it nor keeps it alive. Build one where you use
it rather than storing it in a long-lived object — returning a repository built
from a local `Connection`, or keeping one past the end of a `transaction()`
delegate, leaves it pointing at something gone. `query()` passes the same
borrowed pointer to the QuerySet it returns, so the same limit applies there.

```d
auto repo = Repository!(Partner, Connection)(&conn);

// Insert — returns the row with server-assigned id. It takes a variable, by
// ref: applyDefaults() (see Column defaults) may change it.
auto acme = Partner(0, "Acme Corp", "info@acme.com", true);
auto p = repo.insert(acme);

// Fetch by primary key — returns Nullable!Partner
auto found = repo.findById(p.id);

// Update entire row
p.name = "Acme Ltd";
repo.update(p);

// Delete by primary key
repo.deleteById(p.id);

// Check existence without fetching the row
bool here = repo.existsById(p.id);

// Insert multiple records in a single round-trip
auto many = repo.insertMany([
    Partner(0, "Acme Corp", "info@acme.com", true),
    Partner(0, "Beta Ltd",  "hi@beta.com",   true),
]);

// Upsert by primary key — plain INSERT when PK is 0/init, ON CONFLICT UPDATE otherwise
auto saved = repo.upsert(p);

// Upsert by natural key — conflict on any UNIQUE column(s).
// The target column must actually carry a unique constraint, or PostgreSQL
// rejects the ON CONFLICT clause. For the model above that means:
//     @field @unique string email;
auto saved2 = repo.upsert!"email"(p);

// Ignore the conflict instead of updating. DO NOTHING writes no row when one
// already exists, so this returns Nullable!M — empty means "already there".
Nullable!Partner ins = repo.insert!(OnConflict.doNothing)(p);              // any conflict
Nullable!Partner ins2 = repo.insert!(OnConflict.doNothing,
                                     Target.columns!("email"))(p);         // targeted

// The long spelling of upsert, when you want to name the target explicitly.
Partner up = repo.insert!(OnConflict.doUpdate, Target.columns!("email"))(p);

// The row with this email, inserted when there is none. got.record is the
// stored row: when got.created is false, its values rather than p's.
GetOrCreateResult!Partner got = repo.getOrCreate!(Target.columns!("email"))(p);

```

`getOrCreate` is `INSERT … ON CONFLICT DO NOTHING` followed, on a conflict, by
a read of the existing row by the target fields, so a concurrent insert of
the same key cannot make it fail. It takes `Target.columns!` only, since the
read needs the columns. A NULL key field is matched with `IS NULL`, which is
what conflicts under a `NULLS NOT DISTINCT` index. When the read finds nothing,
it throws `QueryClientError`: either the row was deleted between the two
statements, and calling again creates it, or a row-level security policy hides
it from this role.

`Target.columns!` takes **D field names**, like `upsert!` and `where!`.

A `@uniqueIndex(where: …)` creates a *partial* unique index, which PostgreSQL
can only infer when the statement repeats the index predicate. peque emits it
for you in every conflict form, `upsert!`, `insert!(OnConflict…)` and
`getOrCreate`, whose read of the existing row carries it too:

```d
@field @uniqueIndex(where: "NOT deleted") string slug;

repo.upsert!"slug"(doc);
// INSERT … ON CONFLICT ("slug") WHERE NOT deleted DO UPDATE SET …
```

Without that predicate PostgreSQL answers *"there is no unique or exclusion
constraint matching the ON CONFLICT specification"*, so a model declaring one
would otherwise have no usable upsert.

```d
// Delete a record by value (extracts PK internally)
repo.deleteByRec(p);

// Bulk delete — single IN-clause round-trip; returns count deleted
long n = repo.deleteByRec(many);
```

### QuerySet

`repo.query()` returns a lazy `QuerySet`. Filters accumulate without touching
the database; a terminal method sends the query.

```d
// All active partners
auto active = repo.query().where!"active"(true).all();

// Filtered, ordered, paginated. orderBy(string) admits column names only
// (with ASC/DESC, NULLS FIRST/LAST), so a sort column from a request is safe.
auto page = repo.query()
    .where!"active"(true)
    .orderBy("name ASC")
    .limit(10).offset(20)
    .all();

// Count
long n = repo.query().where!"active"(true).count();

// Exists
bool any = repo.query().where!"active"(true).exists();

// First match — returns Nullable!Partner
auto first = repo.query().where!"name"("Acme Ltd").first();
// When nothing else orders the query, first() falls back to ORDER BY <pk> so
// the answer is stable. Use .limit(1).all() if you genuinely do not care.

// One row per email: DISTINCT ON. The ORDER BY must start with the same
// fields, and the terms after them pick the row kept, here the newest. Without
// such an ORDER BY it is refused with QueryClientError: PostgreSQL would keep
// an arbitrary row. delete_()/update() refuse distinctOn! too.
auto newest = repo.query().distinctOn!"email".orderBy!("email", "-id").all();

// Delete matching rows — returns count deleted.
// delete_()/update() affect exactly the rows all() would return, including
// relation-path predicates like F!"partner.name".isNull (LEFT JOIN semantics).
long deleted = repo.query().where!"active"(false).delete_();

// Without a where() both are refused with QueryClientError, so a filter applied
// conditionally that ends up absent cannot empty the table. Affecting every row
// is spelled out: repo.query().where(Predicate.all).delete_().
// Neither accepts limit()/offset(): PostgreSQL has no row bound on DELETE or
// UPDATE, so peque rejects the combination rather than silently ignoring it.

// Expression assignment — a column computed from its own current value.
// Operands are bound, never inlined, so the expression is injection-safe.
repo.query().where!"state"("queued")
    .set!"attempts"(F!"attempts" + 1)
    .set!"backoff"((F!"backoff" + 10) * 2)
    .update();

// setRaw!() for anything arithmetic cannot express — a function call, a CASE.
long claimed = repo.query().where!"state"("queued")
    .setRaw!"attempts"("attempts + 1")
    .setRaw!"lockedAt"("now()")
    .setRaw!"backoff"("LEAST(backoff * $1, $2)", 4, 3600)   // $n are this call's args
    .update();

// Partial update — set only named fields
long updated = repo.query()
    .where!"active"(false)
    .set!"name"("Archived")
    .update();

// none() — force empty result (useful when building conditional filters)
auto qs = allowedIds.empty ? repo.query().none()
                           : repo.query().whereIn!"id"(allowedIds);

// select!DTO() — project into a different struct.
// The DTO needs @autoHydrate (or @model) so its fields can be mapped.
@autoHydrate
struct PartnerSummary { int id; string name; }
PartnerSummary[] summaries = repo.query()
    .where!"active"(true)
    .select!PartnerSummary();
```

Every DTO member is a column on the queried table. To project a value reached
through a relation, say so with `@field(related: "rel.field")` — peque never
infers a join from a member name:

```d
@autoHydrate
struct InvoiceSummary {
    int    id;
    string number;
    @field(related: "partner.name")         Nullable!string partnerName;
    @field(related: "partner.country.code") Nullable!string partnerCountry;
}

InvoiceSummary[] rows = invoiceRepo.query().select!InvoiceSummary();
```

Paths may cross up to two relations. peque adds whatever join is needed, reusing
one you already asked for with `load!` and sharing it across members of the same
relation. Since those are `LEFT JOIN`s, a member reached through a nullable
foreign key should be `Nullable!T` — a NULL arriving in a plain `string` is a
`ConversionError`.

The path is a directive for *building* the query, not for decoding it: peque
selects it and aliases it to the member's own column name, so the DTO also
hydrates from hand-written SQL that aliases the same way (`p.name AS
partner_name`). It must name a relation *and* a field on it — `related:
"partner"` is rejected, since a scalar member cannot hold the whole related
object.

The path is checked against the model when `select!DTO` is instantiated, so an
unknown relation or field is a compile error listing what is available — not a
runtime failure:

```
Error: No column 'nam' on Partner (@field(related: "partner.nam") on member
'partnerName'). Columns available: id, name, email, active.
```

A member that names neither a column nor a relation path is a compile error
rather than a PostgreSQL one:

```
Error: select!InvoiceSummary: member 'partnerName' is not a column on Invoice.
Name the column with @field("col"), or, if the value comes through a relation,
@field(related: "rel.field") — peque does not infer a join from the member name.
```

### Relations

Relations are declared with UDAs and loaded explicitly — peque never fetches a
relation you did not ask for, so there is no lazy-loading N+1 surprise.

```d
@model("res_partner")
struct Partner {
    @primaryKey int       id;
    @field      string    name;

    // Inverse side of Invoice.partnerId. No column of its own; filled by
    // prefetch!, empty otherwise.
    @one2many!(Invoice, "partnerId") Invoice[] invoices;

    // Many-to-many through a junction table, which schemaSQL creates.
    @many2many!(Tag, "partner_tag_rel", "partner_id", "tag_id") Tag[] tags;
}

@model("account_invoice")
struct Invoice {
    @primaryKey           int              id;
    @field                string           number;

    // The foreign key itself — an ordinary column.
    @many2one!(Partner)   Nullable!int     partnerId;

    // The object it points at. Not a column; filled by load!.
    @related              Nullable!Partner partner;
}
```

| UDA | Side | Column? | Filled by |
|---|---|---|---|
| `@many2one!(T)` | many | yes — the FK | always (it is a column) |
| `@related` | many | no | `load!` / `joinOne!` |
| `@one2many!(T, "fk")` | one | no | `prefetch!` |
| `@many2many!(T, "junction", "self_key", "target_key")` | — | no | `prefetch!`; written by `links!` |
| `@many2many!(T, JunctionModel)` | — | no | same, through a junction model |

A to-many field declared `Nullable!(T[])` instead of `T[]` is null until a
`prefetch!` fills it, and empty afterwards when there are no rows — so code
can refuse to act on a record nobody loaded instead of mistaking "not loaded"
for "none":

```d
@many2many!(Tag, "partner_tag_rel", "partner_id", "tag_id") Nullable!(Tag[]) tags;
```

#### `load!` — one query, LEFT JOIN

`load!"field"` adds a `LEFT JOIN` and hydrates the `@related` object in the same
round trip. Use it for to-one relations.

```d
auto invoices = invoiceRepo.query()
    .load!"partner"()
    .where!"number"("INV-001")
    .all();

// invoices[0].partner is populated; .isNull when the FK is NULL
```

Because it is a `LEFT JOIN`, rows with a NULL foreign key are still returned —
their `@related` field is simply null. Relation paths in `where` and `orderBy`
work whether or not you called `load!`; peque adds whatever join the predicate
needs:

```d
invoiceRepo.query().where(F!"partner.name"("Acme")).all();
invoiceRepo.query().orderBy(F!"partner.name".asc).all();
```

If a model has two foreign keys to the same table, each `@related` must name its
backing field, or the join is ambiguous and peque rejects it at compile time:

```d
@many2one!(Partner)           Nullable!int     invoiceAddressId;
@related("invoiceAddressId")  Nullable!Partner invoiceAddress;

@many2one!(Partner)           Nullable!int     deliveryAddressId;
@related("deliveryAddressId") Nullable!Partner deliveryAddress;
```

#### `prefetch!` — a second query, no row multiplication

To-many relations cannot be joined without duplicating parent rows, so
`prefetch!` runs one extra query after the main one and stitches the results
together — two queries total, regardless of how many parents matched.

```d
auto partners = partnerRepo.query()
    .where!"active"(true)
    .prefetch!"invoices"()
    .prefetch!"tags"()
    .all();

// partners[0].invoices and .tags are filled
```

Each parent's children follow the child model's `@defaultOrder`, as the child's
own `all()` would. A child model without one arrives in whatever order
PostgreSQL returns, which may change between runs; sort the array yourself if
it matters.

#### `links!` — writing a many-to-many

A repository hands out a handle for one parent's links on one `@many2many`
field. It takes target ids rather than records, which is what a form holds:

```d
auto l = partnerRepo.links!"tags"(partner.id);

l.add([vip.id, gold.id]);          // rows really inserted: 2, then 0 on a repeat
l.remove([gold.id]);               // rows really deleted
auto change = l.set([vip.id, new_.id]);
change.added;                      // [new_.id] — only what was really linked
change.removed;                    // []        — vip was already there
change.changed;                    // true
l.clear();

// Server-side inputs: the ids never leave the database.
auto active = tagRepo.query().where!"active"(true).asSubquery!"id"();
l.add(active);
l.remove(active);

// Bounded: only rows the universe contains can be linked or unlinked — not
// even set or clear touch a link outside it.
l.within(active).set(ids);
```

The rules:

- An id that names no target row, or a row outside `within`, is ignored, not an
  error: an option deleted between rendering a form and submitting it must not
  fail the save. An unknown parent id is a no-op with an empty change.
- A link outside `within` is never removed, not even by `set([])` or `clear()`.
  A form cannot show a link its user may not see, so an id missing from its
  submission is one that could never be ticked, not one that was unticked.
- Duplicates in `ids` count once. `set([])` unlinks everything in the universe.
- Another parent's links are never touched.

`add`, `remove` and `clear` are one statement each, idempotent, and safe under
concurrency: two callers racing on one parent end with every link both asked
for, none twice. `set` is one statement too — it unlinks what `ids` lacks and
links what it adds — so it applies whole or not at all, in a transaction or
not. Two concurrent `set`s on one parent can still leave a mix of both lists
(never a duplicate or a dangling link). A caller who needs more runs it under `IsolationLevel.serializable` and
retries on `isRetriable()`.

#### The junction table

A string-form `@many2many` names a table no model describes, so `schemaSQL`
creates it — after every model table, since its foreign keys point at two of
them:

```sql
CREATE TABLE IF NOT EXISTS "partner_tag_rel" (
    "partner_id" INTEGER NOT NULL REFERENCES "res_partner"("id") ON DELETE CASCADE,
    "tag_id"     INTEGER NOT NULL REFERENCES "tag"("id")         ON DELETE CASCADE,
    PRIMARY KEY ("partner_id", "tag_id")
);
CREATE INDEX IF NOT EXISTS idx_partner_tag_rel_tag_id_partner_id
    ON "partner_tag_rel" ("tag_id", "partner_id");
```

The composite primary key is the unique constraint `links!` relies on and the
index a `prefetch!` from this side uses; the reverse index serves a `prefetch!`
from the other side. A relation declared from both sides over one junction is
emitted once; two declarations that disagree on its columns are a compile
error. Pass `Junction.external` as a fifth argument when the table exists
already — created elsewhere, or an updatable view — and keeping it unique on
the pair is then your job:

```d
@many2many!(Tag, "partner_tag_view", "partner_id", "tag_id", Junction.external) Tag[] tags;
```

When the junction carries columns of its own, make it a model and name that
model instead. Its DDL, indexes and constraints then come from the model like
any other, the keys are D field names resolved like every other column, and
`links!` refuses at compile time a junction model with no
`@uniqueTogether` (or `@uniqueIndexTogether`) on the pair. `links!` inserts
only the two keys, so every other column needs a default — a membership
table with a required `role` is not a many-to-many case:

```d
@model("partner_group_rel")
@uniqueTogether!("partnerId", "groupId")
@indexTogether!("groupId", "partnerId")
struct PartnerGroup {
    @primaryKey                            int id;
    @many2one!(Partner, OnDelete.cascade)  int partnerId;
    @many2one!(Group,   OnDelete.cascade)  int groupId;
}

// Keys inferred from the two @many2one fields …
@many2many!(Group, PartnerGroup) Group[] groups;

// … unless both point at the same model, as in a self-referential relation.
@many2many!(Person, Friendship, "personId", "friendId") Person[] friends;
```

### Aggregation

Scalar aggregates run through `aggregate!()` with a typed field builder.
The result is `Nullable` — `SUM`/`AVG`/`MIN`/`MAX` over zero rows is SQL `NULL`:

```d
// SELECT SUM(_m.amount) FROM invoices _m WHERE (_m.status = $1)
Nullable!double total = repo.query()
    .where!"status"("open")
    .aggregate!(F!(Invoice, "amount").sum);

auto avgQty  = repo.query().aggregate!(F!(Invoice, "qty").avg);      // Nullable!double
auto maxDate = repo.query().aggregate!(F!(Invoice, "createdAt").max); // field's own type
```

Grouped reports use `groupBy!` + `annotate!` + `select!DTO`. Every DTO member
must be a group key or an annotation alias — checked at compile time, so
PostgreSQL's "column must appear in the GROUP BY clause" is a build error, not
a runtime one:

```d
@autoHydrate
struct OrderTotalsDTO { int orderId; long invoiceCount; double totalAmount; }

auto totals = invoiceRepo.query()
    .where!"status"("open")
    .groupBy!"orderId"
    .annotate!("invoiceCount", F!(Invoice, "id").count)
    .annotate!("totalAmount",  F!(Invoice, "amount").sum)
    .having(F!(Invoice, "amount").sum.gt(100.0))       // filter groups
    .orderBy(F!(Invoice, "amount").sum.desc)           // order by aggregate
    .select!OrderTotalsDTO();

// Raw-SQL annotation escape hatch (trusted, compile-time strings only):
.annotate!("amountSpread", "MAX(_m.amount) - MIN(_m.amount)")
```

Group keys are main-table columns; aggregating across a one2many is done by
querying from the "many" side (as above: invoices grouped by `orderId`).

### Type-safe predicates

`F!(Model, "field")` builds a compile-time field reference. Unknown field names
are compile-time errors.

```d
import peque.orm;

// Comparison operators
repo.query().where(F!(Partner, "id").gte(100)).all();
repo.query().where(F!(Partner, "name").like("Acme%")).all();
repo.query().where(F!(Partner, "name").ne("Ghost")).all();

// IN
repo.query().where(F!(Partner, "id").contains([1, 2, 3])).all();
// or sugar:
repo.query().whereIn!"id"([1, 2, 3]).all();

// IS NULL
repo.query().where(F!(Partner, "email").isNull).all();

// OR / AND / NOT composition
auto pred = F!(Partner, "active")(true) & F!(Partner, "id").gte(10);
repo.query().where(pred).all();

auto orPred = F!(Partner, "name")("Acme") | F!(Partner, "name")("Beta");
repo.query().where(orPred).all();

repo.query().where(~F!(Partner, "active")(false)).all();

// Compare two columns — pass another F! instead of a value. Nothing is bound;
// both sides are emitted as column expressions.
repo.query().where(F!(Invite, "useCount").lt(F!(Invite, "maxUses"))).all();
// WHERE (_m."use_count" < _m."max_uses")

// Arithmetic works here too — the same expressions that drive update()'s SET.
repo.query().where((F!(Job, "attempts") + 1).lte(F!(Job, "maxAttempts"))).all();
// WHERE ((_m."attempts" + $1) <= _m."max_attempts")
```

`opCall` (equality), `ne`, `lt`, `lte`, `gt` and `gte` all take either a value
or another `F!`. Both sides must be the same kind of reference — two plain
fields, or two relation paths (`F!"a.b".lt(F!"a.c")`); comparing a plain field
against a relation path is a compile error.

SQL three-valued logic applies: if either column is NULL the comparison is NULL
and the row does not match. No type-compatibility check is imposed, because D's
own comparability is the wrong test for SQL — `Nullable!int < int` and
`Date < SysTime` are both rejected by D and both accepted by PostgreSQL.

The type-free variant `F!"fieldName"` converts the name the same way but
without model validation. Two things follow: field-name typos become PostgreSQL
runtime errors rather than compile-time failures, and — because it never
consults the model — it cannot see an `@field("col")` rename:

```d
@field("uses_n") int useCount;          // column is uses_n

F!(Invite, "useCount")   //  _m."uses_n"    — consults the model
F!"useCount"             //  _m."use_count" — converts the name, misses the rename
```

If the typed form is too wordy, partially apply the model once. This keeps
compile-time checking and `@field` awareness, and still allows aggregates:

```d
alias I(string f) = F!(Invite, f);

repo.query().where(I!"useCount".lt(I!"maxUses")).all();
```

```d
repo.query().where(F!"active"(true)).all();
repo.query().where(F!"id".gte(10)).all();
```

### Raw SQL escape hatch

`whereRaw` embeds a SQL fragment verbatim — placeholders use local `$1`/`$2`
numbering and are renumbered automatically relative to prior filters. Its
columns are not qualified for you: once the query joins another table (`load!`,
`F!"rel.field"`), write the model's own columns as `_m.col`, or a name both
tables have is ambiguous. `orderByRaw` is the same hatch for ORDER BY.

```d
repo.query().whereRaw("tsv @@ to_tsquery($1)", "acme & corp").all();
repo.query().orderByRaw("lower(name), id DESC").all();
```

**Security:** both fragments are embedded verbatim — never pass user-controlled
input to them. Runtime values go through `whereRaw`'s variadic args; a sort
column chosen at run time goes through `orderBy(string)`, which admits column
names only (bare or double-quoted, optionally qualified, with `ASC`/`DESC` and
`NULLS FIRST`/`LAST`) and refuses anything else with `QueryClientError`. A bare
name that is one of the model's columns is qualified as `_m.col`, so a join
cannot make it ambiguous; a name the statement outputs (an annotation, a
`select!DTO` member) is left to SQL. `@defaultOrder` strings follow the same
grammar at compile time.

### EXISTS subqueries

```d
@model("invoices")
struct Invoice {
    @primaryKey int    id;
    @field      int    partnerId;
    @field      string status;
}

alias InvoiceRepo = Repository!(Invoice, Connection);

// Partners that have at least one open invoice
partnerRepo.query()
    .where(
        exists!(Invoice)(
            SF!(Invoice, "partnerId")(F!(Partner, "id")) &
            SF!(Invoice, "status")("open")
        )
    )
    .all();

// Partners with NO invoices at all
partnerRepo.query()
    .where(~exists!(Invoice)(
        SF!(Invoice, "partnerId")(F!(Partner, "id"))
    ))
    .all();
```

Note: single-level `exists!()` only. Nested `exists!()` calls conflict on the
`_sq` alias and throw `NotSupportedError` at serialisation time.

### IN subqueries

`asSubquery!"field"()` captures a QuerySet as a single-column subquery atom
without hitting the database. Pass it to `F!(M,"field").inSubquery()` to
match rows in that set, or negate with `~` for the rows outside it. The two
split the table exactly, which SQL's `IN` / `NOT IN` do not: a single NULL in
the subquery makes `NOT IN` match nothing, and a row whose own column is NULL
falls out of both. peque emits `EXISTS` / `NOT EXISTS` instead, so a NULL is
simply not in the set — "owners with no items" stays correct when some item has
no owner, and that orphan item counts as outside every set. Note the asymmetry
with literal values: `~F!"col".contains([1, 2])` and `~F!"col"(x)` keep SQL's
three-valued logic and drop rows whose column is NULL, so swapping a literal id
list for an equivalent subquery changes what a negated filter returns. The
subquery keeps the QuerySet's ORDER BY (explicit or `@defaultOrder`), so
`orderBy(F!"amount".desc).limit(5).asSubquery!"id"()` really is "ids of the
top 5 by amount", not 5 arbitrary rows.

```d
// IDs of active categories — no DB call yet
auto activeCatIds = catRepo.query()
    .where!"active"(true)
    .asSubquery!"id"();

// Products whose category is in that set
auto products = prodRepo.query()
    .where(F!(Product, "categoryId").inSubquery(activeCatIds))
    .all();

// Products whose category is NOT in that set
auto rest = prodRepo.query()
    .where(~F!(Product, "categoryId").inSubquery(activeCatIds))
    .all();
```

---

## Migrations (`peque:migrate`)

> **Experimental.** The API is still moving — expect breaking changes on a
> minor version bump. Implemented with heavy use of AI coding assistants in
> autonomous mode; see [Status of the subpackages](#status-of-the-subpackages).

Migrations are plain D structs compiled into the application binary. Each
struct has `up()` and optionally `down()`. Version numbers are assigned by
position in `MigrationList` — never reorder migrations.

`up()`/`down()` take `ref Transaction`: each migration runs inside its own
transaction together with the row that records it, so the two commit or roll back
as one. `ref Connection` is still accepted for compatibility, but it lets a
migration end that transaction early and break the guarantee.

```d
import peque;
import peque.migrate;

struct V1_CreateUsers {
    enum description = "create users table";
    void up(ref Transaction tx) {
        tx.exec(`CREATE TABLE users (
            id    serial PRIMARY KEY,
            name  text   NOT NULL,
            email text   NOT NULL DEFAULT ''
        )`);
    }
    void down(ref Transaction tx) {
        tx.exec(`DROP TABLE users`);
    }
}

struct V2_AddIndex {
    enum description = "index users.email";
    void up(ref Transaction tx) {
        tx.exec(`CREATE INDEX ON users (email)`);
    }
    // no down() — irreversible; rollback throws MigrationError
}

alias AppMigrations = MigrationList!(V1_CreateUsers, V2_AddIndex);
```

### Running migrations

```d
auto m = Migrator!(AppMigrations)(&conn, "myapp");

m.migrate();          // apply all pending (advisory-locked, each in its own transaction)
m.rollback(1);        // roll back the last applied migration (requires down())
m.status();           // returns MigrationStatus[] with applied / pending info
```

`status()` only reads: it takes no lock and never creates the version table, so
a role that can merely read `__peque_migrations` may call it, for example from a
health check.

### Integration with `peque:orm`

The first migration can reuse `schemaSQL` to create all ORM-managed tables:

```d
struct V1_InitSchema {
    enum description = "create all tables";
    void up(ref Connection conn) {
        conn.exec(schemaSQL!AppReg());
    }
}
```

### Multiple namespaces

Libraries and applications can share a database with independent version
sequences:

```d
Migrator!(LibMigrations)(&conn, "mylib").migrate();
Migrator!(AppMigrations)(&conn, "myapp").migrate();
```

### Checksum verification

Checksums are **opt-in**. A migration that declares one:

```d
struct M3_AddIndex {
    enum description = "index sale_order.partner_id";
    enum checksum    = "2024-06-01a";   // bump when the SQL below changes
    void up(ref Transaction tx) { tx.exec("CREATE INDEX ..."); }
}
```

has that value stored on first apply, and any later run — `migrate()` **or**
`rollback()` — throws `MigrationError` if the declared value no longer matches
what the database recorded.

The checksum is a value *you* declare, not a hash of the SQL: `up()` is ordinary
D code and D offers no way to read a function body, so peque cannot compute one
for you. Bump it whenever you change the migration's effect. A migration that
declares no checksum is simply not checked, which means renaming its module or
struct, or editing its description, can never brick a deployed database.

### Migrations the runner refuses to run

`migrate()`, `status()` and `rollback()` all reject a database state the compiled
list cannot describe:

- a recorded version beyond the end of the list — the database was migrated by a
  newer build, so this one would mis-attribute versions;
- a gap, e.g. v2 recorded while v1 is not — since versions are list positions,
  that means the list was reordered or extended in the middle, and applying the
  missing one now would run it out of order.

### Statements that cannot run in a transaction

Each migration runs inside its own transaction. For statements PostgreSQL refuses
there — `CREATE INDEX CONCURRENTLY`, `ALTER TYPE ... ADD VALUE` — opt out:

```d
struct M4_ConcurrentIndex {
    enum description   = "concurrent index";
    enum transactional = false;
    void up(ref Connection conn) {
        conn.exec("CREATE INDEX CONCURRENTLY ... ");
    }
}
```

Such a migration is not atomic with its own bookkeeping row, so write it
idempotently (`IF NOT EXISTS`): a crash between the two leaves the change applied
but unrecorded, and the next run retries it.

### Migrations that need application state

A data migration sometimes needs something only the application holds: an
encryption key, configuration, a service. Give `up()` a second parameter and run
the list with `migrate(ctx)`:

```d
struct MigrationEnv {
    SecretKey key;
}

struct V5_EncryptTokens {
    enum description = "encrypt api_tokens.token";
    void up(ref Transaction tx, ref MigrationEnv env) {
        foreach (row; tx.exec(`SELECT id, token FROM api_tokens`))
            tx.execParams(`UPDATE api_tokens SET token = $1 WHERE id = $2`,
                          env.key.seal(row["token"].get!string),
                          row["id"].get!long);
    }
}

auto env = MigrationEnv(loadKey());
Migrator!(AppMigrations)(&conn, "myapp").migrate(env);
```

The context is whatever you pass, and peque never looks inside it. A variable is
passed by reference, so a migration taking `ref` sees the caller's own object; a
temporary such as `migrate(MigrationEnv(loadKey()))` works too. Such
a migration is ordered, recorded and run once like any other, so a later
migration can rely on its result. If the list contains one, plain `migrate()` is a
compile error rather than a skipped migration. It must stay transactional, and its
`down()`, if any, takes no context, since `rollback()` has none to pass.

Do all of its database work through `tx`. A query on another connection, such as
one borrowed from a pool the context holds, is outside the migration's
transaction. It cannot see the migration's uncommitted writes, its own writes
commit even if the migration fails, and it can block forever on a lock the
migration holds while still holding the migration lock.

---

## vibe.d (`peque:vibe`)

> Implemented with heavy use of AI coding assistants in autonomous mode; see
> [Status of the subpackages](#status-of-the-subpackages).

`peque:vibe` provides a fiber-aware wait strategy and connection pool for
vibe.d applications. Instead of blocking the OS thread while waiting for
PostgreSQL, control yields to the vibe.d event loop.

```d
dependency "peque:vibe" version="~>0.6.0"
```

```d
import peque;
import peque.vibe;

// Single connection with fiber-aware I/O
auto conn = Connection(params, VibeWaitStrategy());

// Connection pool — makeVibePool injects VibeWaitStrategy and non-blocking mode
auto pool = makeVibePool(8, [
    "dbname": "myapp",
    "user":   "app",
    "host":   "localhost",
    "port":   "5432",
]);

// Borrow a connection for the duration of a delegate; returned automatically
auto result = pool.borrow((ref Connection conn) {
    return conn.execParams("SELECT name FROM users WHERE id = $1", userId);
});
```

A release undoes one thing: a transaction left open is rolled back and
reported as `QueryClientError`. Any other session state a borrow sets —
`SET ROLE`, `search_path`, advisory locks, temp tables, prepared statements —
stays on the connection and reaches the next borrower, so undo it before
returning, or scope it to a transaction with `SET LOCAL`. peque does not
`DISCARD ALL` on release: that is a round trip per borrow, and it would reset
the session time zone the connection pinned. The same holds for
`ThreadConnectionPool`.

---

## LISTEN / NOTIFY

peque exposes PostgreSQL's notification bus: `listen()`/`unlisten()` subscribe
a connection to channels, and `waitNotifications(Duration)` delivers
`Notification { channel, payload, backendPid }` values with a bounded wait —
the shape a server-sent-events hub or cache invalidator needs.

```d
import core.time: seconds;
import peque;

// The listening connection must be DEDICATED: autocommit (no open
// transactions — the server delivers notifications only between
// transactions), never pooled, owned by a single consumer loop.
auto conn = Connection(params);            // or Connection(params, VibeWaitStrategy())
conn.listen("events");                     // channel name is identifier-quoted

bool running = true;
while (running) {
    // Bounded wait doubles as the heartbeat tick: empty result on timeout.
    foreach (n; conn.waitNotifications(30.seconds))
        dispatch(n.channel, n.payload);
    // ...check stop flag, send SSE heartbeat, verify conn.status() here...
}
```

Publishing needs no dedicated API — `pg_notify` is a regular parameterized
query, and NOTIFY is transactional (delivered on COMMIT, discarded on
ROLLBACK):

```d
conn.execParams("SELECT pg_notify($1, $2)", "events", payload);
```

`getNotifications()` is the non-blocking variant (drain only, never waits).
`waitNotifications` drains libpq's buffer *before* waiting, so notifications
that arrived during earlier traffic are returned immediately; a zero timeout
makes it a pure non-blocking check.

Caveats worth knowing:

- **Delivery happens only between transactions** — keep the listening
  connection out of transactions and out of pools. `listen()` on a pooled
  connection throws `QueryClientError`: the connection would pass to other
  borrowers, and the pool replaces it when a notification arrives on it while
  idle, so nothing would deliver reliably.
- **Subscriptions do not survive reconnect.** On a dead connection
  (`conn.status() != CONNECTION_OK`), build a fresh `Connection` and re-issue
  `listen()` for every channel (peque deliberately has no `PQreset` wrapper).
- The server **deduplicates identical `(channel, payload)`** notifications
  sent within one transaction.
- Payloads are limited to **~8000 bytes** — send an ID, not a document.
- `waitNotifications` requires the connection's `WaitStrategy` to provide the
  optional timed overload `bool wait(int fd, WaitMask mask, Duration timeout)`.
  `PollWaitStrategy` (default) and `VibeWaitStrategy` both do; a custom
  strategy without it keeps working for queries and `getNotifications()`.

---

## Error handling

Every peque exception derives from `PequeException`, and each carries structured
fields — acting on an error never requires parsing its message. That matters
because PostgreSQL localises its messages via `lc_messages`, which a
non-superuser cannot override, so text matching is unsound in principle.

```
PequeException                  root — never thrown directly
├── LibpqLoadError              libpq itself could not be loaded (dynamic builds)
├── ConnectionError             the link is unusable
├── NotSupportedError           peque will not do this, in any context
├── ConversionError             a value could not be converted, either direction
├── QueryError                  category — scoped to running a query
│   ├── QueryClientError        your call is wrong
│   │   └── QueryEscapingError  …an identifier/JSON key that cannot be escaped
│   └── QueryServerError        PostgreSQL rejected it — carries SQLSTATE
│       ├── IntegrityError      SQLSTATE class 23
│       └── SerializationError  SQLSTATE class 40
└── ResultError                 the result has no such row or column
    ├── RowNotExistsError
    └── ColNotExistsError
```

### Constraint violations

`QueryServerError` carries the backend's diagnostics, captured as the exception
is built — the underlying result is freed while the stack unwinds, so they
cannot be read afterwards.

```d
try {
    repo.insert(user);
} catch (IntegrityError e) {
    final switch (e.kind) {
        case IntegrityKind.unique:     return conflict(e.constraintName);
        case IntegrityKind.foreignKey: return badReference(e.constraintName);
        case IntegrityKind.notNull:    return missingField(e.columnName);
        case IntegrityKind.check:
        case IntegrityKind.exclusion:
        case IntegrityKind.restrict:
        case IntegrityKind.other:      return unprocessable(e.messagePrimary);
    }
}
```

Which fields the server populates depends on the violation, and the asymmetry is
PostgreSQL's, not peque's:

| SQLSTATE | violation | `constraintName` | `columnName` |
|---|---|:--:|:--:|
| 23502 | not null | — | ✓ |
| 23503 | foreign key | ✓ | — |
| 23505 | unique | ✓ | — |

For unique and foreign-key violations the offending columns appear only inside
the localised `DETAIL` text, which peque deliberately does not parse. Map the
constraint name to your own fields instead. A field the server did not supply is
an empty string.

### Retrying

Retry-ability cuts across SQLSTATE classes, so it is a predicate rather than a
branch of the tree:

```d
import core.thread: Thread;
import core.time: msecs;
import std.random: uniform;

enum attempts = 3;
foreach (attempt; 1 .. attempts + 1) {
    try {
        // Borrow inside the loop: the pool replaces a connection whose borrow
        // threw, so every attempt runs on a working one.
        pool.borrow((ref Connection conn) {
            conn.transaction!(OnSuccess.commit, IsolationLevel.serializable)((ref tx) { … });
        });
        break;
    } catch (QueryServerError e) {
        if (!e.isRetriable() || attempt == attempts) throw e;
    } catch (ConnectionError e) {
        if (attempt == attempts) throw e;
    }
    // Transactions that collided once collide again if they retry together,
    // so wait a random time whose bound doubles with each attempt. Under
    // vibe.d use vibe.core.core.sleep: Thread.sleep blocks every fiber.
    Thread.sleep(uniform(0, 10 << attempt).msecs);
}
```

`ConnectionError` is a sibling of `QueryError`, not a subclass, so a loop that
catches only `QueryServerError` will not see a dropped connection.

A retry runs the whole delegate again, so anything it does outside the
database, such as sending an email or calling another service, happens again
too; making that safe is up to the caller. A connection lost during `COMMIT`
is the same problem inside the database: the transaction may have committed
before the link dropped, so retrying a `ConnectionError` is safe only for work
that is safe to apply twice.

`isRetriable()` covers serialization failures, deadlocks and lock timeouts,
which can be retried on the same connection, plus connection-class failures,
which need a fresh one. Codes with an unknown outcome — `40003`, and `57014`
for a cancellation you requested — are deliberately excluded.

`sqlstate` is always populated on a `QueryServerError`, and the exception type is
chosen from the SQLSTATE *class*, never the full code — so an unrecognised
class-23 code still arrives as an `IntegrityError` with `kind == other` rather
than falling back to the base type.

## Running tests

Integration tests require a running PostgreSQL instance. Configure via
environment variables (defaults shown):

```sh
POSTGRES_DB=peque-test \
POSTGRES_USER=peque \
POSTGRES_PASSWORD=peque \
POSTGRES_HOST=localhost \
POSTGRES_PORT=5432 \
dub test --config=unittestStatic
```

Sub-package tests:

```sh
dub test :orm     --config=unittestStatic
dub test :migrate --config=unittestStatic
dub test :vibe    --config=unittestStatic
```

Substitute `unittestDynamic` to exercise the runtime-loaded `libpq` path. CI
runs all four suites on every push, across dmd and ldc, both linking modes, and
PostgreSQL 15–18.

## License

[Mozilla Public License 2.0](https://www.mozilla.org/en-US/MPL/2.0/)
