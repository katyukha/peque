module peque.tests.transaction;

private import std.process: environment;

private import std.exception: assertThrown, collectException;
private import std.algorithm.searching: canFind;

private import peque.connection: Connection, Transaction, OnSuccess, IsolationLevel;
private import peque.exception: QueryClientError;
private import peque.result: Result;


private Connection makeConn() {
    return Connection(
        dbname:   environment.get("POSTGRES_DB",       "peque-test"),
        user:     environment.get("POSTGRES_USER",     "peque"),
        password: environment.get("POSTGRES_PASSWORD", "peque"),
        host:     environment.get("POSTGRES_HOST",     "localhost"),
        port:     environment.get("POSTGRES_PORT",     "5432"),
    );
}


unittest {
    import std.stdio;
    import std.typecons;
    import std.datetime;

    auto c = Connection(
            dbname: environment.get("POSTGRES_DB", "peque-test"),
            user: environment.get("POSTGRES_USER", "peque"),
            password: environment.get("POSTGRES_PASSWORD", "peque"),
            host: environment.get("POSTGRES_HOST", "localhost"),
            port: environment.get("POSTGRES_PORT", "5432"),
    );

    auto res = c.exec("
        DROP TABLE IF EXISTS peque_transaction;
        CREATE TABLE peque_transaction (
            id      serial,
            code    varchar(5),
            title   varchar(40)
        );
        INSERT INTO peque_transaction (code, title)
        VALUES ('t1', 'Test 1'),
               ('t2', 'Test 2'),
               ('t3', 'Test 3'),
               ('t4', 'Test 4');
    ");
    assert(res.cmdStatus == "INSERT 0 4");
    assert(res.cmdTuples == 4);
    assert(res.ntuples == 0);
    assert(res.nfields == 0);

    res = c.execParams("SELECT ARRAY(SELECT code FROM peque_transaction ORDER BY code ASC)");
    assert(res[0][0].get!(string[]) == ["t1", "t2", "t3", "t4"]);

    // Start transaction
    c.begin;

    // Insert row (via exec)
    res = c.exec("
        INSERT INTO peque_transaction (code, title)
        VALUES ('t5', 'Test 5');
    ");
    assert(res.cmdStatus == "INSERT 0 1");

    // Ensure row inserted
    res = c.execParams("SELECT ARRAY(SELECT code FROM peque_transaction ORDER BY code ASC)");
    assert(res[0][0].get!(string[]) == ["t1", "t2", "t3", "t4", "t5"]);

    // Insert one more (via execParams)
    res = c.execParams("
        INSERT INTO peque_transaction (code, title)
        VALUES ('t6', 'Test 6')
    ");
    assert(res.cmdStatus == "INSERT 0 1");

    // Ensure row inserted
    res = c.execParams("SELECT ARRAY(SELECT code FROM peque_transaction ORDER BY code ASC)");
    assert(res[0][0].get!(string[]) == ["t1", "t2", "t3", "t4", "t5", "t6"]);

    c.rollback;

    // Ensure all changes discarded
    res = c.execParams("SELECT ARRAY(SELECT code FROM peque_transaction ORDER BY code ASC)");
    assert(res[0][0].get!(string[]) == ["t1", "t2", "t3", "t4"]);

    // Start new transaction
    c.begin;

    // Insert row (via exec)
    res = c.exec("
        INSERT INTO peque_transaction (code, title)
        VALUES ('t5', 'Test 5');
    ");
    assert(res.cmdStatus == "INSERT 0 1");

    // Ensure row added
    res = c.execParams("SELECT ARRAY(SELECT code FROM peque_transaction ORDER BY code ASC)");
    assert(res[0][0].get!(string[]) == ["t1", "t2", "t3", "t4", "t5"]);

    // Commit transaction
    c.commit;

    // Ensure row is still in database
    res = c.execParams("SELECT ARRAY(SELECT code FROM peque_transaction ORDER BY code ASC)");
    assert(res[0][0].get!(string[]) == ["t1", "t2", "t3", "t4", "t5"]);
}

// Test transaction() helper — commit on success, rollback on exception
unittest {
    import std.exception: assertThrown;

    auto c = Connection(
            dbname: environment.get("POSTGRES_DB", "peque-test"),
            user: environment.get("POSTGRES_USER", "peque"),
            password: environment.get("POSTGRES_PASSWORD", "peque"),
            host: environment.get("POSTGRES_HOST", "localhost"),
            port: environment.get("POSTGRES_PORT", "5432"),
    );

    c.exec("
        DROP TABLE IF EXISTS peque_transaction2;
        CREATE TABLE peque_transaction2 (code varchar(5));
    ");

    Result res;

    // Successful transaction: changes must be committed
    c.transaction((ref tx) {
        tx.execParams("INSERT INTO peque_transaction2 VALUES ('a')");
        tx.execParams("INSERT INTO peque_transaction2 VALUES ('b')");
    });
    res = c.execParams("SELECT ARRAY(SELECT code FROM peque_transaction2 ORDER BY code)");
    assert(res[0][0].get!(string[]) == ["a", "b"]);

    // Failed transaction: changes must be rolled back
    assertThrown(c.transaction((ref tx) {
        tx.execParams("INSERT INTO peque_transaction2 VALUES ('c')");
        throw new Exception("abort");
    }));
    res = c.execParams("SELECT ARRAY(SELECT code FROM peque_transaction2 ORDER BY code)");
    assert(res[0][0].get!(string[]) == ["a", "b"]);  // 'c' not committed

    // transaction() with return value
    auto count = c.transaction((ref tx) {
        tx.execParams("INSERT INTO peque_transaction2 VALUES ('d')");
        return tx.execParams("SELECT count(*) FROM peque_transaction2")[0][0].get!long;
    });
    assert(count == 3);
}

// Test transaction() with OnSuccess.rollback — dry-run mode
unittest {
    import std.exception: assertThrown;

    auto c = Connection(
            dbname: environment.get("POSTGRES_DB", "peque-test"),
            user: environment.get("POSTGRES_USER", "peque"),
            password: environment.get("POSTGRES_PASSWORD", "peque"),
            host: environment.get("POSTGRES_HOST", "localhost"),
            port: environment.get("POSTGRES_PORT", "5432"),
    );

    c.exec("
        DROP TABLE IF EXISTS peque_transaction3;
        CREATE TABLE peque_transaction3 (code varchar(5));
    ");

    // Successful delegate with OnSuccess.rollback: changes must NOT be persisted
    c.transaction!(OnSuccess.rollback)((ref tx) {
        tx.execParams("INSERT INTO peque_transaction3 VALUES ('x')");
        tx.execParams("INSERT INTO peque_transaction3 VALUES ('y')");
    });
    auto res = c.execParams("SELECT count(*) FROM peque_transaction3");
    assert(res[0][0].get!long == 0);  // nothing committed

    // Failed delegate with OnSuccess.rollback: still rolls back (no change)
    assertThrown(c.transaction!(OnSuccess.rollback)((ref tx) {
        tx.execParams("INSERT INTO peque_transaction3 VALUES ('z')");
        throw new Exception("abort");
    }));
    res = c.execParams("SELECT count(*) FROM peque_transaction3");
    assert(res[0][0].get!long == 0);

    // OnSuccess.rollback with return value
    auto count = c.transaction!(OnSuccess.rollback)((ref tx) {
        tx.execParams("INSERT INTO peque_transaction3 VALUES ('a')");
        return tx.execParams("SELECT count(*) FROM peque_transaction3")[0][0].get!long;
    });
    assert(count == 1);  // visible inside the transaction
    res = c.execParams("SELECT count(*) FROM peque_transaction3");
    assert(res[0][0].get!long == 0);  // rolled back after returning
}

// Test Transaction.savepoint() — partial rollbacks within a transaction
unittest {
    import std.exception: assertThrown;

    auto c = Connection(
            dbname: environment.get("POSTGRES_DB", "peque-test"),
            user: environment.get("POSTGRES_USER", "peque"),
            password: environment.get("POSTGRES_PASSWORD", "peque"),
            host: environment.get("POSTGRES_HOST", "localhost"),
            port: environment.get("POSTGRES_PORT", "5432"),
    );

    c.exec("
        DROP TABLE IF EXISTS peque_transaction4;
        CREATE TABLE peque_transaction4 (code varchar(5));
    ");

    // Successful savepoint: both outer and savepoint changes are committed
    c.transaction((ref tx) {
        tx.execParams("INSERT INTO peque_transaction4 VALUES ('a')");
        tx.savepoint((ref tx) {
            tx.execParams("INSERT INTO peque_transaction4 VALUES ('b')");
        });
    });
    auto res = c.execParams(
        "SELECT ARRAY(SELECT code FROM peque_transaction4 ORDER BY code)");
    assert(res[0][0].get!(string[]) == ["a", "b"]);

    // Failed savepoint: only savepoint changes rolled back; outer transaction survives
    c.transaction((ref tx) {
        tx.execParams("INSERT INTO peque_transaction4 VALUES ('c')");
        assertThrown(tx.savepoint((ref tx) {
            tx.execParams("INSERT INTO peque_transaction4 VALUES ('d')");
            throw new Exception("abort savepoint");
        }));
        // 'd' rolled back to savepoint; 'c' still in the transaction
    });
    res = c.execParams(
        "SELECT ARRAY(SELECT code FROM peque_transaction4 ORDER BY code)");
    assert(res[0][0].get!(string[]) == ["a", "b", "c"]);  // 'd' not committed

    // OnSuccess.rollback savepoint: savepoint changes rolled back even on success
    c.transaction((ref tx) {
        tx.execParams("INSERT INTO peque_transaction4 VALUES ('e')");
        tx.savepoint!(OnSuccess.rollback)((ref tx) {
            tx.execParams("INSERT INTO peque_transaction4 VALUES ('f')");
        });
        // 'f' rolled back by savepoint; 'e' still in the transaction
    });
    res = c.execParams(
        "SELECT ARRAY(SELECT code FROM peque_transaction4 ORDER BY code)");
    assert(res[0][0].get!(string[]) == ["a", "b", "c", "e"]);  // 'f' not committed

    // Savepoint with return value
    auto count = c.transaction((ref tx) {
        return tx.savepoint((ref tx) {
            tx.execParams("INSERT INTO peque_transaction4 VALUES ('g')");
            return tx.execParams(
                "SELECT count(*) FROM peque_transaction4")[0][0].get!long;
        });
    });
    assert(count == 5);  // a, b, c, e, g visible inside savepoint
    res = c.execParams(
        "SELECT ARRAY(SELECT code FROM peque_transaction4 ORDER BY code)");
    assert(res[0][0].get!(string[]) == ["a", "b", "c", "e", "g"]);
}

// Test nested savepoints
unittest {
    import std.exception: assertThrown;

    auto c = Connection(
            dbname: environment.get("POSTGRES_DB", "peque-test"),
            user: environment.get("POSTGRES_USER", "peque"),
            password: environment.get("POSTGRES_PASSWORD", "peque"),
            host: environment.get("POSTGRES_HOST", "localhost"),
            port: environment.get("POSTGRES_PORT", "5432"),
    );

    c.exec("
        DROP TABLE IF EXISTS peque_transaction5;
        CREATE TABLE peque_transaction5 (code varchar(5));
    ");

    // Nested savepoints: inner failure only rolls back inner changes
    c.transaction((ref tx) {
        tx.execParams("INSERT INTO peque_transaction5 VALUES ('a')");
        tx.savepoint((ref tx) {
            tx.execParams("INSERT INTO peque_transaction5 VALUES ('b')");
            assertThrown(tx.savepoint((ref tx) {
                tx.execParams("INSERT INTO peque_transaction5 VALUES ('c')");
                throw new Exception("abort inner savepoint");
            }));
            // 'c' rolled back; 'b' still in outer savepoint
        });
        // 'a' and 'b' in the transaction
    });
    auto res = c.execParams(
        "SELECT ARRAY(SELECT code FROM peque_transaction5 ORDER BY code)");
    assert(res[0][0].get!(string[]) == ["a", "b"]);  // 'c' not committed
}

// A server error inside a savepoint aborts the whole transaction, and
// ROLLBACK TO SAVEPOINT is then the one statement PostgreSQL accepts. The
// enclosing transaction must carry on and commit, and the caller must see the
// server's error alone: a cleanup statement that failed would replace it
// (scope(failure)) or be chained onto it as `next` (scope(exit)).
unittest {
    import peque.exception: QueryServerError;

    auto c = makeConn();
    c.exec(`DROP TABLE IF EXISTS peque_sp_server_error`);
    c.exec(`CREATE TABLE peque_sp_server_error (v text PRIMARY KEY)`);
    scope(exit) c.exec(`DROP TABLE IF EXISTS peque_sp_server_error`);

    c.transaction((ref Transaction tx) {
        tx.exec(`INSERT INTO peque_sp_server_error VALUES ('kept')`);
        auto e = collectException!QueryServerError(
            tx.savepoint((ref Transaction sp) {
                sp.exec(`INSERT INTO peque_sp_server_error VALUES ('discarded')`);
                sp.exec(`INSERT INTO peque_sp_server_error VALUES ('kept')`);
            }));
        assert(e !is null, "the unique violation did not reach the caller");
        assert(e.sqlstate == "23505", "the cleanup replaced the error: " ~ e.msg);
        assert(e.next is null, "the cleanup failed too: " ~ e.next.msg);
        tx.exec(`INSERT INTO peque_sp_server_error VALUES ('after')`);
    });

    auto res = c.exec(
        `SELECT ARRAY(SELECT v FROM peque_sp_server_error ORDER BY v)`);
    assert(res[0][0].get!(string[]) == ["after", "kept"]);
}

// When the connection dies mid-transaction, the caller must get the error the
// failing statement raised, untouched. The cleanup has nothing to do: the
// server ended the transaction with the link. A cleanup statement sent anyway
// throws, and a throwing scope(failure) replaces the caller's exception.
unittest {
    // Run `body` with the connection's backend terminated just before the
    // statement it runs inside, and return what reached the caller.
    static void check(string where,
            void delegate(ref Connection c, void delegate(ref Transaction) stmt) body) {
        auto c = makeConn();
        auto killer = makeConn();
        immutable pid = c.exec(`SELECT pg_backend_pid()`)[0][0].get!int;

        Exception original;
        auto got = collectException(body(c, (ref Transaction tx) {
            // The timeout makes it wait until the backend is gone.
            killer.execParams(`SELECT pg_terminate_backend($1, 5000)`, pid);
            try tx.exec(`SELECT 1`);
            catch (Exception e) { original = e; throw e; }
        }));
        assert(original !is null, where ~ ": the statement did not fail");
        assert(got is original, where ~ ": the cleanup replaced the error: " ~ got.msg);
        assert(got.next is null, where ~ ": the cleanup failed too: " ~ got.next.msg);
    }

    check("transaction()", (ref c, stmt) {
        c.transaction((ref Transaction tx) { stmt(tx); });
    });
    check("savepoint()", (ref c, stmt) {
        c.transaction((ref Transaction tx) {
            tx.savepoint((ref Transaction sp) { stmt(sp); });
        });
    });
}

// Test IsolationLevel template parameter — verify the level is actually applied
unittest {
    auto c = Connection(
            dbname: environment.get("POSTGRES_DB", "peque-test"),
            user: environment.get("POSTGRES_USER", "peque"),
            password: environment.get("POSTGRES_PASSWORD", "peque"),
            host: environment.get("POSTGRES_HOST", "localhost"),
            port: environment.get("POSTGRES_PORT", "5432"),
    );

    // Default (readCommitted) — always set explicitly
    c.transaction((ref tx) {
        auto level = tx.execParams(
            "SELECT current_setting('transaction_isolation')")[0][0].get!string;
        assert(level == "read committed");
    });

    // repeatableRead
    c.transaction!(OnSuccess.commit, IsolationLevel.repeatableRead)((ref tx) {
        auto level = tx.execParams(
            "SELECT current_setting('transaction_isolation')")[0][0].get!string;
        assert(level == "repeatable read");
    });

    // serializable
    c.transaction!(OnSuccess.commit, IsolationLevel.serializable)((ref tx) {
        auto level = tx.execParams(
            "SELECT current_setting('transaction_isolation')")[0][0].get!string;
        assert(level == "serializable");
    });

    // serverDefault — defers to server config; just verify it opens without error
    // and that the session default (read committed on a stock server) is in effect
    c.transaction!(OnSuccess.commit, IsolationLevel.serverDefault)((ref tx) {
        auto level = tx.execParams(
            "SELECT current_setting('transaction_isolation')")[0][0].get!string;
        assert(level == "read committed");  // stock server default
    });

    // OnSuccess.rollback combined with non-default isolation level
    c.transaction!(OnSuccess.rollback, IsolationLevel.repeatableRead)((ref tx) {
        auto level = tx.execParams(
            "SELECT current_setting('transaction_isolation')")[0][0].get!string;
        assert(level == "repeatable read");
    });
}


// ---------------------------------------------------------------------------
// Nested transaction() is refused
// ---------------------------------------------------------------------------

/** A nested BEGIN is ignored by PostgreSQL, so the inner COMMIT would commit
  * the OUTER transaction and the outer rollback would do nothing — work the
  * caller expected to be discarded gets committed. Refused before any of it
  * can happen. **/
unittest {
    auto c = makeConn();
    c.exec(`DROP TABLE IF EXISTS peque_nest_t`);
    c.exec(`CREATE TABLE peque_nest_t (v text)`);
    scope(exit) c.exec(`DROP TABLE IF EXISTS peque_nest_t`);

    bool innerRan = false;
    auto e = collectException!QueryClientError(
        c.transaction((ref Transaction outer_) {
            outer_.exec(`INSERT INTO peque_nest_t VALUES ('outer')`);
            c.transaction((ref Transaction inner) { innerRan = true; });
        }));

    assert(e !is null, "a nested transaction() must be refused");
    assert(!innerRan, "the nested delegate must not run");
    assert(e.msg.canFind("savepoint"), "the error must point at the remedy: " ~ e.msg);

    // The escaping exception rolls the outer transaction back, so the row is
    // gone. This is the guarantee a nested COMMIT would break.
    assert(c.exec(`SELECT count(*) FROM peque_nest_t`).getValue!long(0, 0) == 0,
        "outer transaction must have rolled back");

    // And the connection is still usable afterwards.
    assert(c.exec(`SELECT 1`).getValue!int(0, 0) == 1);
}

/// The guard reads libpq's protocol state, so it also catches a hand-rolled BEGIN.
unittest {
    auto c = makeConn();
    scope(exit) c.exec(`ROLLBACK`);
    c.exec(`BEGIN`);
    assertThrown!QueryClientError(
        c.transaction((ref Transaction tx) { assert(false, "must not run"); }));
}

/// A failed transaction gets its own message: nothing in it could be committed,
/// so "use savepoint" would be wrong advice.
unittest {
    auto c = makeConn();
    scope(exit) c.exec(`ROLLBACK`);
    c.exec(`BEGIN`);
    try c.exec(`SELECT * FROM peque_no_such_table_here`); catch (Exception) {}

    auto e = collectException!QueryClientError(
        c.transaction((ref Transaction tx) { assert(false, "must not run"); }));
    assert(e !is null);
    assert(e.msg.canFind("already"), e.msg);
}

/// savepoint() remains the supported way to nest, and still works.
unittest {
    auto c = makeConn();
    c.exec(`DROP TABLE IF EXISTS peque_nest_sp`);
    c.exec(`CREATE TABLE peque_nest_sp (v text)`);
    scope(exit) c.exec(`DROP TABLE IF EXISTS peque_nest_sp`);

    c.transaction((ref Transaction tx) {
        tx.exec(`INSERT INTO peque_nest_sp VALUES ('kept')`);
        try {
            tx.savepoint((ref Transaction sp) {
                sp.exec(`INSERT INTO peque_nest_sp VALUES ('discarded')`);
                throw new Exception("inner fails");
            });
        } catch (Exception) {}
    });
    auto rows = c.exec(`SELECT v FROM peque_nest_sp`);
    assert(rows.ntuples == 1);
    assert(rows.getValue!string(0, 0) == "kept");
}


// ---------------------------------------------------------------------------
// transaction() on either context
// ---------------------------------------------------------------------------

/** Connection and Transaction both open a unit of work; a context that only
  * forwards queries does not, and the trait must tell them apart. **/
unittest {
    import peque.converter: PGValue;
    import peque.query_context: isQueryContext, hasTransaction;

    static struct QueryOnly {
        Result exec(string);
        Result execParams(string);
        Result execParams(string, in PGValue[]);
    }

    static assert(hasTransaction!Connection);
    static assert(hasTransaction!Transaction);
    static assert(isQueryContext!QueryOnly && !hasTransaction!QueryOnly);
}

/** Code generic over the context opens its unit of work with transaction().
  * Inside a caller's transaction the unit must nest: a failing one undoes only
  * its own statements, an OnSuccess.rollback one undoes them on success, and
  * neither ends the caller's transaction, whose own failure must still undo
  * everything it ran. **/
unittest {
    import peque.query_context: isQueryContext, hasTransaction;

    static void addRow(Ctx)(ref Ctx ctx, string v, bool fail = false)
    if (isQueryContext!Ctx && hasTransaction!Ctx) {
        ctx.transaction((ref tx) {
            tx.execParams(`INSERT INTO peque_unit_t VALUES ($1)`, v);
            if (fail) throw new Exception("the unit fails");
        });
    }

    static string[] rows(Ctx)(ref Ctx ctx) {
        return ctx.exec(`SELECT ARRAY(SELECT v FROM peque_unit_t ORDER BY v)`)
            [0][0].get!(string[]);
    }

    auto c = makeConn();
    c.exec(`DROP TABLE IF EXISTS peque_unit_t`);
    c.exec(`CREATE TABLE peque_unit_t (v text)`);
    scope(exit) c.exec(`DROP TABLE IF EXISTS peque_unit_t`);

    addRow(c, "alone");

    auto e = collectException(c.transaction((ref Transaction tx) {
        tx.exec(`INSERT INTO peque_unit_t VALUES ('outer')`);
        addRow(tx, "nested");
        assertThrown(addRow(tx, "nested-failed", true));
        tx.transaction!(OnSuccess.rollback)((ref Transaction sp) {
            sp.exec(`INSERT INTO peque_unit_t VALUES ('dry-run')`);
        });
        assert(rows(tx) == ["alone", "nested", "outer"]);
        throw new Exception("the caller fails");
    }));

    assert(e !is null && e.msg == "the caller fails", e is null ? "" : e.msg);
    assert(rows(c) == ["alone"], "a nested unit ended the caller's transaction");
}
