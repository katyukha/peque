/** Integration tests for the vibe.d fiber path.
  *
  * These are the only tests that exercise VibeWaitStrategy — the main-package
  * async tests run on MockWS/PollWaitStrategy and never touch
  * FileDescriptorEvent, the per-call fd dup, the polling write waits, or the
  * timed overload.
  *
  * Every test body runs inside a vibe.d task via runVibeTest, which converts
  * fiber-side failures into ordinary unittest failures and guards against
  * hangs with a watchdog timer.
  **/
module peque.vibe.tests.integration;

version (unittest):

import core.time;
import std.conv: text;
import std.process: environment;
import std.datetime: SysTime, DateTime, UTC;

import vibe.core.core;
import vibe.core.task: Task;

import peque;
import peque.vibe;


string[string] testParams() {
    return [
        "dbname":   environment.get("POSTGRES_DB", "peque-test"),
        "user":     environment.get("POSTGRES_USER", "peque"),
        "password": environment.get("POSTGRES_PASSWORD", "peque"),
        "host":     environment.get("POSTGRES_HOST", "localhost"),
        "port":     environment.get("POSTGRES_PORT", "5432"),
    ];
}


Connection vibeConnect() {
    auto conn = Connection(testParams(), ws: VibeWaitStrategy());
    conn.setNonBlocking(true);
    return conn;
}


/** Run testBody inside a vibe.d task.
  *
  * A Throwable thrown in the fiber (including failed asserts) is captured and
  * rethrown on the unittest thread after the event loop exits — without this,
  * a fiber-side assert would not fail the test. The watchdog exits the event
  * loop on hang so CI fails fast instead of freezing.
  **/
void runVibeTest(void delegate() testBody, Duration timeout = 30.seconds) {
    Throwable failure;
    bool timedOut;
    bool finished;

    auto watchdog = setTimer(timeout, () nothrow @safe {
        timedOut = true;
        exitEventLoop();
    });

    runTask(() nothrow {
        try {
            testBody();
            finished = true;
        } catch (Throwable t) failure = t;
        exitEventLoop();
    });

    runEventLoop();
    watchdog.stop();

    if (failure !is null)
        throw failure;
    assert(!timedOut, "vibe test timed out");
    assert(finished, "vibe test body did not run to completion");
}


/// Event-loop liveness: quick queries complete while another fiber's slow
/// query is in flight — the OS thread is not blocked inside libpq waits.
unittest {
    runVibeTest({
        auto pool = makeVibePool(2, testParams());
        scope (exit) pool.close();

        Throwable slowErr;
        auto slowTask = runTask(() nothrow {
            try
                pool.borrow((ref Connection c) { c.exec("SELECT pg_sleep(0.5)"); });
            catch (Throwable t)
                slowErr = t;
        });

        // Let the slow task start and send its query.
        sleep(50.msecs);

        foreach (i; 0 .. 5)
            pool.borrow((ref Connection c) {
                auto r = c.execParams("SELECT $1::int", i);
                assert(r[0][0].get!int == i);
            });

        assert(slowTask.running,
            "event loop was blocked: quick queries did not overlap the slow query");

        slowTask.join();
        assert(slowErr is null, slowErr is null ? "" : slowErr.msg);
    });
}


/// Pool contention: more fibers than connections — excess fibers yield on
/// LocalTaskSemaphore until a connection is returned, and all complete.
unittest {
    runVibeTest({
        auto pool = makeVibePool(2, testParams());
        scope (exit) pool.close();

        int done;
        Throwable err;
        Task[] tasks;
        foreach (i; 0 .. 6)
            tasks ~= runTask(() nothrow {
                try {
                    pool.borrow((ref Connection c) { c.exec("SELECT pg_sleep(0.05)"); });
                    ++done;
                } catch (Throwable t)
                    err = t;
            });

        foreach (t; tasks)
            t.join();

        assert(err is null, err is null ? "" : err.msg);
        assert(done == 6, text("expected 6 completed fibers, got ", done));
    });
}


/// LISTEN/NOTIFY through the timed overload (FileDescriptorEvent.wait with
/// timeout): timeout returns empty, a real notification is delivered.
unittest {
    runVibeTest({
        auto listener = vibeConnect();
        auto publisher = vibeConnect();

        listener.listen("peque_vibe_test");

        // Timeout path: nothing pending → empty after ~100ms.
        auto none = listener.waitNotifications(100.msecs);
        assert(none.length == 0);

        publisher.execParams("SELECT pg_notify($1, $2)", "peque_vibe_test", "hello");

        auto got = listener.waitNotifications(5.seconds);
        assert(got.length == 1);
        assert(got[0].channel == "peque_vibe_test");
        assert(got[0].payload == "hello");
    });
}


/// A query larger than the socket's send buffer: PQflush returns 1 and the
/// connection waits for the socket to become readable or writable, which
/// vibe-core cannot wait for.
unittest {
    import core.sys.posix.sys.socket: setsockopt, SOL_SOCKET, SO_SNDBUF;
    import std.array: replicate;

    static struct CountingWS {
        int* sendWaits;
        VibeWaitStrategy inner;

        void wait(int fd, WaitMask mask) {
            if (mask != WaitMask.read) ++*sendWaits;
            inner.wait(fd, mask);
        }
    }

    runVibeTest({
        int sendWaits;
        auto conn = Connection(testParams(), ws: CountingWS(&sendWaits));
        conn.setNonBlocking(true);

        // The default buffer can hold the whole query, and its size depends on
        // the machine. A few KB fill on any of them.
        int sndbuf = 4096;
        assert(setsockopt(conn.socketFd(), SOL_SOCKET, SO_SNDBUF,
                &sndbuf, sndbuf.sizeof) == 0);

        immutable payload = "x".replicate(1 << 20);
        auto r = conn.execParams(`SELECT length($1)`, payload);

        assert(r[0][0].get!int == payload.length);
        assert(sendWaits > 0,
            "the send buffer never filled, so the write wait did not run");
    });
}


/// A non-blocking Unix socket pair whose first socket has a full send buffer.
int[2] fullSocketPair() {
    import core.sys.posix.fcntl: fcntl, F_SETFL, O_NONBLOCK;
    import core.sys.posix.sys.socket: socketpair, AF_UNIX, SOCK_STREAM;
    import core.sys.posix.unistd: write;

    int[2] sv;
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
    foreach (fd; sv)
        assert(fcntl(fd, F_SETFL, O_NONBLOCK) == 0);
    ubyte[4096] buf;
    while (write(sv[0], buf.ptr, buf.length) > 0) {}
    return sv;
}

void drain(int fd) nothrow {
    import core.sys.posix.unistd: read;
    ubyte[4096] buf;
    while (read(fd, buf.ptr, buf.length) > 0) {}
}


/// A write wait that outlasts its first spin must still let other fibers run:
/// here the only one that can free the socket starts reading after 20 ms.
unittest {
    import core.sync.event: Event;
    import core.sys.posix.unistd: close, write;
    import core.thread: Thread;

    runVibeTest({
        auto sv = fullSocketPair();
        scope (exit) { close(sv[0]); close(sv[1]); }

        bool drained;
        auto reader = runTask(() nothrow {
            try sleep(20.msecs); catch (Exception) {}
            drain(sv[1]);
            drained = true;
        });

        // A wait that blocks the thread never lets the reader run. This thread
        // then makes the socket readable, so the test fails instead of hanging.
        Event waited;
        waited.initialize(true, false);
        auto rescue = new Thread({
            if (!waited.wait(5.seconds)) write(sv[1], "x".ptr, 1);
        }).start();

        VibeWaitStrategy().wait(sv[0], WaitMask.readWrite);
        immutable drainedInTime = drained;
        waited.setIfInitialized();
        rescue.join();
        reader.join();

        assert(drainedInTime, "the wait blocked the thread: the reader fiber never ran");
    });
}


/// The timed wait for writability: on a full send buffer it times out no
/// earlier than asked, and it reports ready once the peer has read.
unittest {
    import core.sys.posix.unistd: close;

    runVibeTest({
        auto sv = fullSocketPair();
        scope (exit) { close(sv[0]); close(sv[1]); }

        VibeWaitStrategy ws;
        immutable start = MonoTime.currTime;
        assert(!ws.wait(sv[0], WaitMask.write, 30.msecs));
        assert(MonoTime.currTime - start >= 30.msecs);

        drain(sv[1]);
        assert(ws.wait(sv[0], WaitMask.write, 5.seconds));
    });
}


/// Every wait dups the libpq fd and hands it to eventcore, which must close
/// it. A leak here grows /proc/self/fd by one per wait cycle, so a long-lived
/// vibe.d process eventually runs out of descriptors.
version (linux)
unittest {
    runVibeTest({
        import std.file: dirEntries, SpanMode;
        import core.memory: GC;

        static size_t fdCount() {
            GC.collect();
            size_t n;
            foreach (e; dirEntries("/proc/self/fd", SpanMode.shallow))
                ++n;
            return n;
        }

        auto conn = vibeConnect();

        // Warm up lazily-created descriptors (eventcore queues, output buffers).
        foreach (i; 0 .. 5) {
            conn.exec("SELECT 1");
            conn.waitNotifications(1.msecs);
        }

        immutable before = fdCount();
        foreach (i; 0 .. 200) {
            conn.execParams("SELECT $1::int", cast(int) i);
            conn.waitNotifications(1.msecs);  // timed wait → dup + event per call
        }
        immutable after = fdCount();

        assert(after <= before + 5,
            text("fd leak: ", before, " fds before, ", after, " after 200 wait cycles"));
    }, 60.seconds);
}


/// The duplicate a read wait holds is close-on-exec, like libpq's socket.
version (linux)
unittest {
    runVibeTest({
        import std.conv: to;
        import std.file: dirEntries, readLink, SpanMode;
        import std.path: baseName;
        import core.sys.posix.fcntl: fcntl, F_GETFD, FD_CLOEXEC;

        auto conn = vibeConnect();
        auto pconn = &conn;
        immutable sock = readLink(text("/proc/self/fd/", conn.socketFd()));

        auto waiter = runTask(() nothrow {
            try pconn.exec("SELECT pg_sleep(0.3)");
            catch (Exception) {}
        });
        sleep(50.msecs);   // the waiter is in its read wait by now

        // Both descriptors of the socket name the same kernel object.
        size_t ofSocket, inheritable;
        foreach (e; dirEntries("/proc/self/fd", SpanMode.shallow)) {
            string target;
            try target = readLink(e.name);
            catch (Exception) continue;   // the listing's own fd, closed by now
            if (target != sock) continue;
            ++ofSocket;
            if (!(fcntl(e.name.baseName.to!int, F_GETFD) & FD_CLOEXEC))
                ++inheritable;
        }
        waiter.join();

        assert(ofSocket == 2,
            text(ofSocket, " descriptors of the socket during a wait, expected 2"));
        assert(inheritable == 0,
            text(inheritable, " descriptors of the socket are not close-on-exec"));
    });
}


/// A read wait that cannot duplicate libpq's fd, because the process is out
/// of descriptors, throws ConnectionError.
unittest {
    import core.sys.posix.sys.resource: getrlimit, setrlimit, rlimit, RLIMIT_NOFILE;
    import core.sys.posix.unistd: close, dup;

    runVibeTest({
        auto conn = vibeConnect();

        // A duplicate takes the lowest free number, so a soft limit equal to
        // it makes the strategy's duplicate fail. The limit is process-wide:
        // no other thread may open descriptors while it is lowered.
        immutable lowestFree = dup(conn.socketFd());
        assert(lowestFree >= 0);
        close(lowestFree);

        rlimit saved;
        assert(getrlimit(RLIMIT_NOFILE, &saved) == 0);
        rlimit lowered = saved;
        lowered.rlim_cur = lowestFree;
        assert(setrlimit(RLIMIT_NOFILE, &lowered) == 0);
        scope (exit) setrlimit(RLIMIT_NOFILE, &saved);

        bool thrown;
        try conn.exec("SELECT pg_sleep(0.01)");
        catch (ConnectionError) thrown = true;
        assert(thrown, "the wait did not report the failed duplicate");
    });
}


// makeVibePool forwards `timezone` to every connection it creates — the path
// where it is most likely to be dropped unnoticed, since the pool builds its
// connections inside a factory delegate.
unittest {
    runVibeTest({
        auto pool = makeVibePool(2, testParams(), "Asia/Kolkata");

        // Every connection in the pool, not just the first one handed out.
        foreach (_; 0 .. 4)
            pool.borrow((ref Connection c) {
                assert(c.exec(`SHOW TimeZone`).getValue!string(0, 0) == "Asia/Kolkata");
            });

        // Omitted, the pool leaves the zone to the server — and the connection
        // still round-trips an instant unchanged, which is the invariant that
        // must not depend on the setting.
        auto plain = makeVibePool(1, testParams());
        plain.borrow((ref Connection c) {
            auto instant = SysTime(DateTime(2026, 8, 26, 9, 0, 0), UTC());
            assert(c.execParams(`SELECT $1::timestamptz`, instant)
                    .getValue!SysTime(0, 0) == instant);
        });
    });
}
