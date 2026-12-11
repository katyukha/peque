/** VibeWaitStrategy — vibe.d fiber-aware WaitStrategy for peque.
  *
  * Satisfies the isWaitStrategy concept from peque.wait_strategy.
  * Pass it as the WS constructor parameter when creating a Connection
  * inside a vibe.d application:
  *
  * ---
  * auto conn = Connection(params, ws: VibeWaitStrategy());
  * ---
  *
  * Or let makeVibePool inject it automatically (recommended).
  **/
module peque.vibe.wait_strategy;

private import core.stdc.errno : errno, EINTR;
private import core.stdc.string : strerror;
private import core.sys.posix.poll : poll, pollfd, POLLIN, POLLOUT;
private import core.sys.posix.fcntl : fcntl;
private import core.time : Duration, MonoTime, msecs, usecs;
private import std.string : fromStringz;

private import vibe.core.core : createFileDescriptorEvent, FileDescriptorEvent, sleep, yield;

private import peque.exception : ConnectionError;
private import peque.wait_strategy : isWaitStrategy, hasTimedWait, WaitMask;

// druntime defines F_DUPFD_CLOEXEC for only some systems; these are the
// values of the C headers.
version (linux)        private enum F_DUPFD_CLOEXEC = 1030;
else version (OSX)     private enum F_DUPFD_CLOEXEC = 67;
else version (FreeBSD) private enum F_DUPFD_CLOEXEC = 17;
else private import core.sys.posix.fcntl : F_DUPFD_CLOEXEC;

/** WaitStrategy that yields the current vibe.d fiber until the libpq socket
  * is ready, allowing other tasks to run in the meantime.
  *
  * Read waits go through vibe.d's FileDescriptorEvent on a duplicate of libpq's
  * fd. FileDescriptorEvent adopts the fd and closes it when released, so it
  * must not get libpq's own. The duplicate shares the kernel socket, so it
  * turns readable together with the original, and it is close-on-exec, like
  * libpq's socket. Duplicate and event are made per call: a cached pair would
  * have to be closed with the connection, and wait strategies have no hook for
  * that.
  *
  * Waits that include writability (`write`, `readWrite`) cannot use
  * FileDescriptorEvent, which waits only for reads (it asserts so), and
  * eventcore has no write-readiness wait for an adopted socket. These waits
  * check the socket with a zero-timeout poll(2). Until it is ready, the fiber
  * yields and checks again for up to 300 µs, then sleeps in steps growing from
  * 1 to 16 ms. The spin comes first because vibe.d's Linux event loop (epoll)
  * rounds timers up to whole milliseconds, while a small send buffer, such as
  * a Unix socket's, drains in well under one: sleeping at once would leave the
  * socket idle for most of each wait. These waits happen only while the kernel send buffer is full,
  * that is, for a query larger than the buffer. A `readWrite` wait notices
  * data from the server at its next check, which is enough for libpq's rule
  * that a sender must consume input while it waits.
  **/
struct VibeWaitStrategy {
    /// Yield the current fiber until the socket is ready for `mask`.
    void wait(int fd, WaitMask mask) @trusted {
        if (mask == WaitMask.read) {
            auto evt = _readEvent(fd);
            evt.wait(FileDescriptorEvent.Trigger.read);
        } else
            _pollUntilReady(fd, mask, false, Duration.zero);
    }

    /** Yield the current fiber until the socket is ready or timeout elapses.
      *
      * Returns: true = ready, false = timed out.
      **/
    bool wait(int fd, WaitMask mask, Duration timeout) @trusted {
        if (mask == WaitMask.read) {
            auto evt = _readEvent(fd);
            return evt.wait(timeout, FileDescriptorEvent.Trigger.read);
        }
        return _pollUntilReady(fd, mask, true, timeout);
    }

    private static FileDescriptorEvent _readEvent(int fd) @trusted {
        // dup(2) would clear close-on-exec, which libpq sets on its socket.
        immutable dupFd = fcntl(fd, F_DUPFD_CLOEXEC, 0);
        if (dupFd < 0)
            throw new ConnectionError("Cannot duplicate the socket while waiting "
                ~ "for the server: " ~ strerror(errno).fromStringz.idup);
        return createFileDescriptorEvent(dupFd, FileDescriptorEvent.Trigger.read);
    }

    private static bool _pollUntilReady(int fd, WaitMask mask,
            bool timed, Duration timeout) @trusted {
        pollfd pfd = {fd: fd};
        if (mask & WaitMask.read)  pfd.events |= POLLIN;
        if (mask & WaitMask.write) pfd.events |= POLLOUT;
        immutable start = MonoTime.currTime;
        immutable deadline = timed ? start + timeout : MonoTime.init;
        immutable spinUntil = start + 300.usecs;
        auto step = 1.msecs;
        while (true) {
            immutable r = poll(&pfd, 1, 0);
            if (r > 0) return true;
            if (r < 0) {
                if (errno == EINTR) continue;
                throw new ConnectionError("poll() failed while waiting to send");
            }
            immutable now = MonoTime.currTime;
            if (timed && now >= deadline) return false;
            if (now < spinUntil) {
                yield();
                continue;
            }
            auto nap = step;
            if (timed && deadline - now < nap) nap = deadline - now;
            sleep(nap);
            if (step < 16.msecs) step *= 2;
        }
    }
}


static assert(isWaitStrategy!VibeWaitStrategy);
static assert(hasTimedWait!VibeWaitStrategy);
