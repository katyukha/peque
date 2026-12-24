/** getOrCreate: the row with a key, inserted when there is none.
  *
  * The insert is `ON CONFLICT … DO NOTHING`, and a conflict is answered by
  * reading the existing row back by the target fields. These tests pin what
  * that read must agree with: a partial unique index's predicate, a NULL key
  * under NULLS NOT DISTINCT, and the record as applyDefaults() left it.
  **/
module peque.orm.tests.get_or_create;

private import std.exception: assertThrown;
private import std.process: environment;
private import std.string: toLower;
private import std.typecons: Nullable, nullable;

private import peque.connection: Connection;
private import peque.model: model, field, primaryKey, unique, uniqueIndex;
private import peque.orm;
private import peque.orm.sql: ormTableNameRaw;


@model("goc_user")
private struct GocUser {
    @primaryKey    int    id;
    @field @unique string email;
    @field         string name;
}

// Only live rows must have distinct slugs.
@model("goc_doc")
private struct GocDoc {
    @primaryKey                               int    id;
    @field @uniqueIndex(where: "NOT deleted") string slug;
    @field                                    bool   deleted;
    @field                                    int    n;
}

// The unique index is created by hand, NULLS NOT DISTINCT.
@model("goc_pair")
private struct GocPair {
    @primaryKey int             id;
    @field      int             tenantId;
    @field      Nullable!string code;
    @field      int             n;
}

// The key is normalised before the insert.
@model("goc_norm")
private struct GocNorm {
    @primaryKey    int    id;
    @field @unique string email;

    void applyDefaults() { email = email.toLower; }
}

private Connection makeConn() {
    return Connection(
        dbname:   environment.get("POSTGRES_DB",       "peque-test"),
        user:     environment.get("POSTGRES_USER",     "peque"),
        password: environment.get("POSTGRES_PASSWORD", "peque"),
        host:     environment.get("POSTGRES_HOST",     "localhost"),
        port:     environment.get("POSTGRES_PORT",     "5432"),
    );
}

private void recreate(M)(ref Connection c) {
    c.exec(`DROP TABLE IF EXISTS "` ~ ormTableNameRaw!M ~ `"`);
    c.exec(modelDDL!M());
}


// The first call inserts; the second returns the stored row, not its own values.
unittest {
    auto c = makeConn();
    recreate!GocUser(c);
    auto repo = Repository!(GocUser, Connection)(&c);

    auto a = GocUser(0, "a@x.org", "first");
    auto first = repo.getOrCreate!(Target.columns!"email")(a);
    assert(first.created && first.record.id > 0 && first.record.name == "first");

    auto b = GocUser(0, "a@x.org", "second");
    auto again = repo.getOrCreate!(Target.columns!"email")(b);
    assert(!again.created);
    assert(again.record.id == first.record.id && again.record.name == "first");
    assert(repo.query().count() == 1);
}

// The read-back carries the partial index's predicate: a deleted row with the
// same slug is not the one returned.
unittest {
    auto c = makeConn();
    recreate!GocDoc(c);
    auto repo = Repository!(GocDoc, Connection)(&c);

    auto gone = GocDoc(0, "a", true, 1);
    repo.insert(gone);

    auto live = GocDoc(0, "a", false, 2);
    auto created = repo.getOrCreate!(Target.columns!"slug")(live);
    assert(created.created && !created.record.deleted);

    auto other = GocDoc(0, "a", false, 3);
    auto found = repo.getOrCreate!(Target.columns!"slug")(other);
    assert(!found.created);
    assert(found.record.id == created.record.id && found.record.n == 2, "the live row");
}

// A NULL key conflicts under NULLS NOT DISTINCT, so the read-back must match it
// with IS NULL: `code = NULL` finds nothing.
unittest {
    auto c = makeConn();
    if (c.serverVersion.major < 15) return;   // NULLS NOT DISTINCT is PostgreSQL 15+
    recreate!GocPair(c);
    c.exec(`CREATE UNIQUE INDEX goc_pair_key ON goc_pair (tenant_id, code) NULLS NOT DISTINCT`);
    auto repo = Repository!(GocPair, Connection)(&c);

    auto a = GocPair(0, 1, Nullable!string.init, 1);
    auto first = repo.getOrCreate!(Target.columns!("tenantId", "code"))(a);
    assert(first.created);

    auto b = GocPair(0, 1, Nullable!string.init, 2);
    auto again = repo.getOrCreate!(Target.columns!("tenantId", "code"))(b);
    assert(!again.created && again.record.id == first.record.id && again.record.n == 1);

    auto d = GocPair(0, 1, "x".nullable, 3);
    auto withCode = repo.getOrCreate!(Target.columns!("tenantId", "code"))(d);
    assert(withCode.created && withCode.record.id != first.record.id);
}

// The read-back uses the key applyDefaults() produced, which is what was inserted.
unittest {
    auto c = makeConn();
    recreate!GocNorm(c);
    auto repo = Repository!(GocNorm, Connection)(&c);

    auto a = GocNorm(0, "A@X.org");
    assert(repo.getOrCreate!(Target.columns!"email")(a).created);
    auto b = GocNorm(0, "A@X.org");
    auto again = repo.getOrCreate!(Target.columns!"email")(b);
    assert(!again.created && again.record.email == "a@x.org");
}

// A row deleted between the insert and the read-back is an error, not a result
// built from a row nobody read, and calling again creates it. The statement
// trigger stands in for the concurrent delete: it fires after an insert that
// DO NOTHING skipped.
unittest {
    auto c = makeConn();
    recreate!GocUser(c);
    auto repo = Repository!(GocUser, Connection)(&c);
    auto old = GocUser(0, "v@x.org", "vanishing");
    repo.insert(old);
    c.exec(`CREATE OR REPLACE FUNCTION goc_user_vanish() RETURNS trigger
            LANGUAGE plpgsql AS $$
            BEGIN DELETE FROM goc_user WHERE name = 'vanishing'; RETURN NULL; END $$`);
    c.exec(`CREATE TRIGGER goc_user_vanish AFTER INSERT ON goc_user
            FOR EACH STATEMENT EXECUTE FUNCTION goc_user_vanish()`);

    auto rec = GocUser(0, "v@x.org", "new");
    assertThrown!QueryClientError(repo.getOrCreate!(Target.columns!"email")(rec));
    auto again = repo.getOrCreate!(Target.columns!"email")(rec);
    assert(again.created && again.record.name == "new");
}

// Only a column target says how to find the existing row.
unittest {
    alias Repo = Repository!(GocUser, Connection);
    static assert( __traits(compiles, (ref Repo r, ref GocUser u) => r.getOrCreate!(Target.columns!"email")(u)));
    static assert(!__traits(compiles, (ref Repo r, ref GocUser u) => r.getOrCreate!(Target.none)(u)));
    static assert(!__traits(compiles, (ref Repo r, ref GocUser u) => r.getOrCreate!(Target.constraint!"goc_user_email_key")(u)));
    static assert(!__traits(compiles, (ref Repo r, ref GocUser u) => r.getOrCreate!(Target.columns!"mail")(u)));
}
