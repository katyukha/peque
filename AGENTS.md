# AGENTS.md

This file gives coding agents and human contributors stable guidance for this
repository. It describes the public project state and development conventions,
not a local workstation setup.

## Project overview

Peque is a D PostgreSQL client built around libpq. It provides deterministic
reference-counted connections and results, conversion and hydration, transactions,
connection pools, LISTEN/NOTIFY, and optional ORM, migration and vibe.d subpackages.

The package hierarchy and implemented architecture are documented in
[`ARCHITECTURE.md`](ARCHITECTURE.md). User-facing APIs and examples are in
[`README.md`](README.md). Public changes belong in [`CHANGELOG.md`](CHANGELOG.md).

## Package boundaries

- Core code lives in `source/peque/` and must not depend on `peque:orm`,
  `peque:migrate` or `peque:vibe`.
- `subPackages/orm/` contains the compile-time ORM.
- `subPackages/migrate/` contains the migration runner.
- `subPackages/vibe/` contains vibe.d fiber and pool integration.
- Public imports are controlled by package `package.d` modules and explicit
  re-exports.
- `peque:orm` and `peque:migrate` are experimental: prefer fixing a design over
  keeping compatibility. A breaking change there may ship in a minor release
  and is called out in `CHANGELOG.md`. Core compatibility is held to a higher
  standard.

When a change crosses package boundaries, read both package documentation and
its relevant tests before editing.

## Local versus shared guidance

`CLAUDE.md` files may contain local development context, workstation-specific
notes, and implementation-specific history. They are ignored and must not be
committed.

`AGENTS.md` and `ARCHITECTURE.md` are shared, tracked project documents. They
must describe generic project state and the architecture as it exists now, not
machine-specific commands or private work journals.

Keep `AGENTS.md`, `ARCHITECTURE.md`, `README.md`, `CHANGELOG.md`, public package
documentation and tests consistent. If behavior changes, update the relevant
public documentation in the same change. Do not fix a stale public contract only
in an ignored `CLAUDE.md` file.

## Development workflow

Test-driven development is preferred:

1. Add or update a regression or behavior test first.
2. Verify that the test fails for the defect or missing behavior.
3. Implement the smallest code change that satisfies the test.
4. Run the affected suite, then the broader suite required by the change.
5. Mutation-test important guards when practical, above all SQL validation and
   resource guards.

Prefer a real failing test over a compile-only assertion. When a bug depends on
PostgreSQL behavior, use an integration test with the real server rather than
mocking the SQL contract unless mocking is genuinely the unit under test.

DUB caches builds aggressively. An A/B result that may depend on rebuilding must
use `dub --force` or the equivalent force option. DMD and LDC instantiate
compile-time code differently, so non-trivial template, CTFE or ORM changes
should be checked with both compilers.

The public toolchain floor is DMD 2.113.0 and LDC 1.41.0. DMD before 2.113
miscompiles a struct returned through the hidden return slot when the return
expression leaves a temporary with a destructor: `repo.insert(r).id`, or a
returned `Result` passed straight to a function, reads a freed stack frame.
`toolchainRequirements` in `dub.sdl` rejects such a DMD.

## Build and test commands

DUB is the build system.

```sh
# Static core build and tests
dub build --config=libraryStatic
dub test --config=unittestStatic

# Dynamic libpq build and tests
dub build --config=libraryDynamic
dub test --config=unittestDynamic

# Subpackages
dub test :orm --config=unittestStatic
dub test :migrate --config=unittestStatic
dub test :vibe --config=unittestStatic
```

Dynamic variants replace direct linking with bindbc-loader runtime loading.
`sourceLibraryStatic` and `sourceLibraryDynamic` compile the package into a
consumer instead of producing a standalone library.

There is no supported single-test runner: package test commands run all unit and
integration blocks for that package.

Integration tests require PostgreSQL. Defaults are:

- `POSTGRES_DB=peque-test`
- `POSTGRES_USER=peque`
- `POSTGRES_PASSWORD=peque`
- `POSTGRES_HOST=localhost`
- `POSTGRES_PORT=5432`

A PostgreSQL role and database sufficient for the suite must already exist.
Set `PEQUE_EXPECT_PG_VERSION` to assert a particular server version in tests.
CI covers DMD and LDC, static and dynamic modes, and multiple PostgreSQL versions.

The compiler floor may be raised when a newer feature genuinely requires it.
Bump the minimum in `dub.sdl` and the pinned CI compiler versions in the same
change, and document the reason for the requirement.

## Architecture conventions

- Keep `Connection` independent of concrete wait-strategy template parameters.
- Use `isQueryContext` rather than coupling ORM types to `Connection` directly.
- Quote every SQL identifier at every generated SQL emission point. `reserved_words.d`
  is the repository test that detects omissions.
- `_resolveColName` is the shared D-to-column resolver used by DDL, CRUD,
  QuerySet and hydration, including `select!DTO` aliases. `@field("col")` is
  explicit; otherwise camelCase names use acronym-aware conversion, for example
  `myURL` → `my_url`.
- Table names are never inferred. `@model("table")` always takes an explicit name.
- Refuse rather than guess. A name that could mean two things, such as one
  field's D name and another field's column, or a bare `@related` with several
  candidate foreign keys, is rejected at compile time with an error that names
  the alternatives. Do not resolve at run time what a compile-time check can
  reject. The type-free `F!"field"` is the deliberate exception: it is not
  validated, and `F!(M, "field")` is the checked form.
- Use `final switch` only for closed enums produced by peque itself. Anything
  arriving from PostgreSQL or a caller needs a plain `switch` with `default`.
- An `@trusted` function must not span user-supplied conversion hooks or other
  code Peque did not write; wrap only the narrow unsafe operation.
- Probe compile-time signatures with typed values, never `.init`, because a
  null array `.init` converts to every array type and creates false positives.
- `PequeException` subtypes carry structured error categories. Classify server
  failures using `sqlstate` and SQLSTATE classes, never localized message text.
- Preserve separate semantics for text conversion, binary conversion, hydration
  and custom type handling.
- Throw `enforce`-style runtime guards for caller-controlled states that must
  remain valid under `-release`; an assert is not sufficient.

## SQL and identifier safety

Every generated or raw SQL feature must consider:

- statement separators and comments;
- quotes and dollar quotes;
- NUL or malformed UTF-8 input;
- identifiers named for D or SQL reserved words;
- subqueries and joined table aliases;
- NULL semantics;
- array elements and custom PostgreSQL types;
- server-side or localized error text as non-contractual data.

Parameter values must use `execParams` or a bound predicate/statement API. Raw
SQL is an explicit escape hatch and must validate or quote caller-controlled
identifiers and remain outside ordinary ORM filtering when it accepts expressions.

## Resource and lifetime safety

New APIs must state and test ownership and lifetime explicitly:

- `Connection` and `Result` resources are reference counted;
- `Transaction` and `PreparedStatement` must not outlive their scope;
- `ResultRow` text may borrow libpq-owned memory;
- custom converter ownership is determined by the `fromPGText` parameter:
  `scope const(char)[]` borrows libpq text for the call, while `string` or
  a non-scope `const(char)[]` receives owned data that may outlive the result.
  `return scope` counts as non-scope: it says the slice may be kept, so the
  reader gets a copy;
- repository and QuerySet contexts borrow the caller's connection or transaction;
- pool borrowers must not leak open transactions or pooled-only session state;
- a pooled LISTEN/NOTIFY subscription is not reliable and must be rejected.

## Security pass for every iteration

Each iteration or change must include at least one explicit security pass before
completion. The pass should examine both new code and its interactions with existing
code.

Minimum checks:

- Does any caller-controlled value enter SQL as text or an identifier?
- Are parameter counts and placeholder numbering correct?
- Are identifiers quoted or grammatically validated?
- Does conversion preserve ownership and prevent dangling slices?
- Does NULL, NaN, infinity, timezone or array handling expose a correctness bug
  that could become a security or availability issue?
- Can malformed input trigger a server transaction, resource or pool state leak?
- Can a compile-time template infer an unsafe value or silently default?
- Are custom types and `@trusted` boundaries narrowly scoped?
- Does a release build remove an essential guard?
- Did tests cover malformed input and mutation of the guard itself?

Record a security finding in the code or tests only where it describes a stable
constraint. Do not add dates or session/process history to implementation code.

## Testing conventions

- Test public behavior and regression outcomes, not what the framework, tooling
  or a lower-level dependency already guarantees, unless that interaction is
  the behavior under test.
- Cover static and dynamic libpq loading for changes in core loading or conversion.
- Cover DMD and LDC for compile-time ORM, migration or template changes.
- Add external-consumer tests when public visibility or mixin instantiation can
  differ from tests inside a package namespace.
- When a scope guard can throw during exception unwinding, check both the
  exception's type and `ex.next is null`, not `ex.msg`: a throwing `scope(exit)`
  or `finally` attaches its exception to the in-flight one as `ex.next`, leaving
  `ex.msg` unchanged, while a throwing `scope(failure)` replaces it.
- Every ORM example in `README.md` must remain mirrored in
  `subPackages/orm/tests/peque/orm/tests/doc_examples.d`.

## Documentation consistency

Before completing a change, check:

- `README.md` for public API usage;
- `ARCHITECTURE.md` for structural invariants;
- `AGENTS.md` for contributor workflow changes;
- `CHANGELOG.md`, placing pending public behavior under `[Unreleased]`;
- package `package.d` modules for public re-export changes;
- relevant tests for the behavior and security contract;
- DUB and CI configuration when support matrices or build modes change;
- all three CI workflow files when adding or changing a subpackage test matrix.
