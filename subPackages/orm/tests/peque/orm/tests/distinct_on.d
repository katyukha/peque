/** distinctOn!: one row per group, the one the ORDER BY puts first.
  *
  * PostgreSQL rejects an ORDER BY that puts another term before the DISTINCT
  * ON columns (42P10), but accepts one that leaves some of them out, or none,
  * and then keeps an arbitrary row of each group. The QuerySet refuses those
  * too, so these tests pin the check against every ORDER BY spelling it has to
  * recognise, and every terminal that has to carry the DISTINCT ON.
  **/
module peque.orm.tests.distinct_on;

private import std.algorithm.sorting: sort;
private import std.array: array;
private import std.algorithm.iteration: map;
private import std.exception: assertThrown;
private import std.process: environment;
private import std.typecons: Nullable;

private import peque.connection: Connection;
private import peque.model: model, field, primaryKey, defaultOrder, many2one, related;
private import peque.orm;


@model("don_device")
private struct DonDevice {
    @primaryKey int    id;
    @field      string name;
}

@model("don_event")
private struct DonEvent {
    @primaryKey         int                id;
    @many2one!DonDevice int                deviceId;
    @related            Nullable!DonDevice device;
    @field              string             kind;
    @field              int                at;
}

// The same table, ordered by default the way a "latest per device" query needs.
@model("don_event")
@defaultOrder!("device_id, at DESC")
private struct DonEventLatest {
    @primaryKey         int    id;
    @many2one!DonDevice int    deviceId;
    @field              string kind;
    @field              int    at;
}

@autoHydrate
private struct DonDTO {
    int deviceId;
    int at;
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

// Device 1 has events at 1, 2, 3; device 2 at 5 and 4. The latest of each:
// at 3 and at 5.
private void seed(ref Connection c) {
    c.exec(`DROP TABLE IF EXISTS don_event`);
    c.exec(`DROP TABLE IF EXISTS don_device`);
    c.exec(modelDDL!DonDevice());
    c.exec(modelDDL!DonEvent());
    c.exec(`INSERT INTO don_device (id, name) VALUES (1, 'one'), (2, 'two')`);
    c.exec(`INSERT INTO don_event (device_id, kind, at) VALUES
            (1, 'a', 1), (1, 'b', 2), (1, 'a', 3), (2, 'a', 5), (2, 'b', 4)`);
}

private int[] ats(R)(R rows) {
    auto r = rows.map!(e => e.at).array;
    r.sort();
    return r;
}


// The kept row is the one the terms after the DISTINCT ON columns put first.
unittest {
    auto c = makeConn();
    seed(c);
    auto repo = Repository!(DonEvent, Connection)(&c);

    auto latest = repo.query().distinctOn!"deviceId".orderBy!("deviceId", "-at").all();
    assert(ats(latest) == [3, 5]);
    auto earliest = repo.query().distinctOn!"deviceId".orderBy!("deviceId", "at").all();
    assert(ats(earliest) == [1, 4]);

    // Several columns, led by the ORDER BY in another order.
    auto perKind = repo.query().distinctOn!("deviceId", "kind")
                       .orderBy!("kind", "deviceId", "-at").all();
    assert(ats(perKind) == [2, 3, 4, 5]);
}

// Every spelling of the leading ORDER BY terms is recognised as the column.
unittest {
    auto c = makeConn();
    seed(c);
    auto repo = Repository!(DonEvent, Connection)(&c);
    auto q = repo.query().distinctOn!"deviceId";

    assert(ats(q.orderBy("device_id, at DESC").all()) == [3, 5]);
    assert(ats(q.orderBy("DEVICE_ID, at DESC").all()) == [3, 5], "unquoted folds to lower case");
    assert(ats(q.orderBy(`"device_id", at DESC`).all()) == [3, 5]);
    assert(ats(q.orderBy("_m.device_id, at DESC").all()) == [3, 5]);
    assert(ats(q.orderBy(F!"deviceId", F!"at".desc).all()) == [3, 5]);
    assert(ats(q.orderBy(F!(DonEvent, "deviceId"), F!(DonEvent, "at").desc).all()) == [3, 5]);
    assert(ats(q.orderByRaw("device_id, at DESC").all()) == [3, 5]);

    auto byDefault = Repository!(DonEventLatest, Connection)(&c);
    assert(ats(byDefault.query().distinctOn!"deviceId".all()) == [3, 5]);
}

// An ORDER BY that does not start with every DISTINCT ON column is refused.
unittest {
    auto c = makeConn();
    seed(c);
    auto repo = Repository!(DonEvent, Connection)(&c);
    auto q = repo.query().distinctOn!"deviceId";

    assertThrown!QueryClientError(q.all(), "no ORDER BY: an arbitrary row per group");
    assertThrown!QueryClientError(q.orderBy("").all(), "ordering suppressed");
    assertThrown!QueryClientError(q.orderBy!("-at", "deviceId").all());
    assertThrown!QueryClientError(q.orderBy!("device.name", "deviceId").all(),
        "a joined table's column is not M's");
    assertThrown!QueryClientError(q.first(), "the primary key fallback does not lead");
    assertThrown!QueryClientError(
        repo.query().distinctOn!("deviceId", "kind").orderBy!("deviceId", "-at").all(),
        "only some of the columns lead");

    // An orderByRaw clause is the server's to check.
    assertThrown!QueryServerError(q.orderByRaw("at DESC").all());
}

// Each terminal carries the DISTINCT ON.
unittest {
    auto c = makeConn();
    seed(c);
    auto repo = Repository!(DonEvent, Connection)(&c);
    auto q = repo.query().distinctOn!"deviceId".orderBy!("deviceId", "-at");

    assert(q.first().get.at == 3);
    assert(ats(q.load!"device"().all()) == [3, 5]);
    assert(ats(q.select!DonDTO()) == [3, 5]);
    assert(ats(repo.query().distinctOn!"deviceId".orderBy("device_id, at DESC")
                   .select!DonDTO()) == [3, 5],
        "a DTO output name is still the column");
    assert(q.aggregate!(F!(DonEvent, "at").sum).get == 8);

    auto kept = q.asSubquery!"id"();
    assert(ats(repo.query().where(F!(DonEvent, "id").inSubquery(kept)).all()) == [3, 5]);

    // One row per group whichever row it is, so these need no ORDER BY.
    auto groups = repo.query().distinctOn!"deviceId";
    assert(groups.count() == 2);
    assert(groups.limit(1).count() == 1);
    assert(groups.offset(1).exists());
    assert(!groups.offset(2).exists());
}

// A statement that cannot apply it refuses it, and nothing runs.
unittest {
    auto c = makeConn();
    seed(c);
    auto repo = Repository!(DonEvent, Connection)(&c);
    auto q = repo.query().where!"kind"("a").distinctOn!"deviceId".orderBy!("deviceId", "-at");

    assertThrown!QueryClientError(q.delete_());
    assertThrown!QueryClientError(q.set!"kind"("z").update());
    assertThrown!QueryClientError(q.groupBy!"deviceId"());
    assertThrown!QueryClientError(q.groupByRaw!("d", "_m.device_id")());
    assert(repo.query().where!"kind"("a").count() == 3);
}

// Main-table D fields only.
unittest {
    alias Repo = Repository!(DonEvent, Connection);
    static assert( __traits(compiles, (ref Repo r) => r.query().distinctOn!"deviceId"()));
    static assert(!__traits(compiles, (ref Repo r) => r.query().distinctOn!"device_id"()),
        "a column name, not the D field");
    static assert(!__traits(compiles, (ref Repo r) => r.query().distinctOn!"device.name"()));
    static assert(!__traits(compiles, (ref Repo r) => r.query().distinctOn!"device"()),
        "a relation, not a column");
}
