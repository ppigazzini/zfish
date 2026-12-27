// Run Zig-owned thread jobs.
//
// Provide the idle_loop / run_custom_job / wait_for_search_finished handshake for
// worker threads. Stay self-contained (std only): own a std.Thread and execute
// opaque jobs (a callback plus context pointer).
//
// Build the blocking primitives directly on a wait/wake-on-address seam, since std.Thread
// has no Mutex / Condition / Futex (removed in 0.16, absent in 0.17): a canonical three-state
// (Drepper) mutex and a sequence-counter condition variable. Exercise both in the
// tests at the bottom, which spawn the thread and round-trip jobs, so the
// concurrency handshake is verified here.
//
// Keep the seam (futexWait/futexWakeOne/futexWakeAll) as the ONLY OS-specific code
// here; the Mutex/Condition logic on top stays platform-independent. Implement it
// per owned OS: Linux futex(2), Windows RtlWaitOnAddress/RtlWakeAddress (ntdll),
// macOS __ulock_wait/__ulock_wake. Treat spurious wakeups as harmless -- every
// caller re-checks a predicate.

const std = @import("std");
const builtin = @import("builtin");

const Atomic = std.atomic.Value(u32);

/// Block while *ptr == expect. Return on wake, on a value mismatch, or spuriously.
fn futexWait(ptr: *const Atomic, expect: u32) void {
    switch (builtin.target.os.tag) {
        .linux => {
            // Pass FUTEX_WAIT's 4th (timeout) syscall argument explicitly as NULL (wait
            // indefinitely) -- FUTEX_WAIT reads it, so it MUST be present. futex_3arg
            // leaves the timeout register undefined -> the kernel dereferences garbage ->
            // EFAULT, so the wait returns immediately and the predicate loop busy-spins
            // (and valgrind flags "futex(timeout) points to unaddressable byte(s)").
            _ = std.os.linux.futex_4arg(&ptr.raw, .{ .cmd = .WAIT, .private = true }, expect, null);
        },
        .windows => {
            // Pass Timeout = null to wait indefinitely. Return STATUS_SUCCESS on wake or
            // if the value already differs from CompareAddress.
            var compare: u32 = expect;
            _ = std.os.windows.ntdll.RtlWaitOnAddress(&ptr.raw, &compare, @sizeOf(u32), null);
        },
        .macos, .ios, .tvos, .watchos, .visionos => {
            // UL_COMPARE_AND_WAIT: block while the u32 at addr == val. Treat timeout 0 as
            // forever. NO_ERRNO returns -errno instead of setting errno; ignore it.
            _ = std.c.__ulock_wait(.{ .op = .COMPARE_AND_WAIT, .NO_ERRNO = true }, &ptr.raw, expect, 0);
        },
        else => @compileError("thread_runtime: unsupported OS (owned: linux, windows, macos)"),
    }
}

fn futexWakeOne(ptr: *const Atomic) void {
    switch (builtin.target.os.tag) {
        .linux => _ = std.os.linux.futex_3arg(&ptr.raw, .{ .cmd = .WAKE, .private = true }, 1),
        .windows => std.os.windows.ntdll.RtlWakeAddressSingle(&ptr.raw),
        .macos, .ios, .tvos, .watchos, .visionos => {
            _ = std.c.__ulock_wake(.{ .op = .COMPARE_AND_WAIT }, &ptr.raw, 0);
        },
        else => @compileError("thread_runtime: unsupported OS (owned: linux, windows, macos)"),
    }
}

fn futexWakeAll(ptr: *const Atomic) void {
    switch (builtin.target.os.tag) {
        .linux => _ = std.os.linux.futex_3arg(&ptr.raw, .{ .cmd = .WAKE, .private = true }, std.math.maxInt(u32)),
        .windows => std.os.windows.ntdll.RtlWakeAddressAll(&ptr.raw),
        .macos, .ios, .tvos, .watchos, .visionos => {
            _ = std.c.__ulock_wake(.{ .op = .COMPARE_AND_WAIT, .WAKE_ALL = true }, &ptr.raw, 0);
        },
        else => @compileError("thread_runtime: unsupported OS (owned: linux, windows, macos)"),
    }
}

/// Implement a three-state futex mutex (0 = unlocked, 1 = locked, 2 = locked with waiters).
pub const Mutex = struct {
    state: Atomic = Atomic.init(0),

    pub fn lock(m: *Mutex) void {
        // Take the fast path: uncontended acquire.
        if (m.state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null)
            return;

        // Contended: mark waiters and block until the holder hands it over.
        var current = m.state.swap(2, .acquire);
        while (current != 0) {
            futexWait(&m.state, 2);
            current = m.state.swap(2, .acquire);
        }
    }

    pub fn unlock(m: *Mutex) void {
        // Wake exactly one waiter if there were any (state was 2).
        if (m.state.fetchSub(1, .release) != 1) {
            m.state.store(0, .release);
            futexWakeOne(&m.state);
        }
    }
};

/// Implement a sequence-counter condition variable. Callers use predicate loops, so
/// spurious wakeups are harmless.
pub const Condition = struct {
    seq: Atomic = Atomic.init(0),

    pub fn wait(cv: *Condition, mutex: *Mutex) void {
        const observed = cv.seq.load(.monotonic);
        mutex.unlock();
        futexWait(&cv.seq, observed);
        mutex.lock();
    }

    pub fn signal(cv: *Condition) void {
        _ = cv.seq.fetchAdd(1, .monotonic);
        futexWakeOne(&cv.seq);
    }

    pub fn broadcast(cv: *Condition) void {
        _ = cv.seq.fetchAdd(1, .monotonic);
        futexWakeAll(&cv.seq);
    }
};

pub const ThreadJobFn = *const fn (?*anyopaque) void;

pub const ThreadRuntime = struct {
    handle: ?std.Thread = null,
    mutex: Mutex = .{},
    cond: Condition = .{},
    job_fn: ?ThreadJobFn = null,
    job_ctx: ?*anyopaque = null,
    // Start 'searching' true; idle_loop drives it to false once the thread
    // parks.
    searching: bool = true,
    exit: bool = false,

    pub fn start(self: *ThreadRuntime) std.Thread.SpawnError!void {
        self.handle = try std.Thread.spawn(.{}, idleLoop, .{self});
        self.waitForSearchFinished();
    }

    fn idleLoop(self: *ThreadRuntime) void {
        while (true) {
            self.mutex.lock();
            self.searching = false;
            self.cond.broadcast(); // wake anyone waiting for search-finished
            // Include `exit` in the predicate: deinit may set exit+searching and
            // broadcast while this loop is between iterations (just past a job). If
            // we then re-enter here, set searching=false, and waited on `searching`
            // alone, we would re-park and never observe the exit -- nothing sets
            // searching=true again after deinit's single broadcast. Waiting on
            // `!searching and !exit` makes the exit signal impossible to miss.
            while (!self.searching and !self.exit) self.cond.wait(&self.mutex);

            if (self.exit) {
                self.mutex.unlock();
                return;
            }

            const job_fn = self.job_fn;
            const job_ctx = self.job_ctx;
            self.job_fn = null;
            self.mutex.unlock();

            if (job_fn) |run| run(job_ctx);
        }
    }

    pub fn runCustomJob(self: *ThreadRuntime, job_fn: ThreadJobFn, job_ctx: ?*anyopaque) void {
        self.mutex.lock();
        while (self.searching) self.cond.wait(&self.mutex);
        self.job_fn = job_fn;
        self.job_ctx = job_ctx;
        self.searching = true;
        self.mutex.unlock();
        self.cond.broadcast();
    }

    pub fn waitForSearchFinished(self: *ThreadRuntime) void {
        self.mutex.lock();
        while (self.searching) self.cond.wait(&self.mutex);
        self.mutex.unlock();
    }

    pub fn deinit(self: *ThreadRuntime) void {
        self.mutex.lock();
        self.exit = true;
        self.searching = true;
        self.mutex.unlock();
        self.cond.broadcast();
        if (self.handle) |handle| handle.join();
        self.handle = null;
    }
};

const TestCtx = struct {
    counter: Atomic = Atomic.init(0),

    fn job(raw: ?*anyopaque) void {
        const self: *TestCtx = @ptrCast(@alignCast(raw.?));
        _ = self.counter.fetchAdd(1, .monotonic);
    }
};

test "mutex provides mutual exclusion under contention" {
    const Shared = struct {
        mutex: Mutex = .{},
        value: u64 = 0,

        fn bump(self: *@This()) void {
            for (0..100_000) |_| {
                self.mutex.lock();
                self.value += 1;
                self.mutex.unlock();
            }
        }
    };

    var shared = Shared{};
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Shared.bump, .{&shared});
    for (&threads) |*t| t.join();
    try std.testing.expectEqual(@as(u64, 400_000), shared.value);
}

test "thread runtime round-trips jobs in order" {
    var ctx = TestCtx{};
    var runtime = ThreadRuntime{};
    try runtime.start();

    for (0..1000) |_| {
        runtime.runCustomJob(TestCtx.job, &ctx);
        runtime.waitForSearchFinished();
    }

    runtime.deinit();
    try std.testing.expectEqual(@as(u32, 1000), ctx.counter.load(.monotonic));
}

test "thread runtime exits cleanly when idle" {
    var runtime = ThreadRuntime{};
    try runtime.start();
    // Submit no jobs; deinit must wake the parked thread and join it.
    runtime.deinit();
    try std.testing.expect(runtime.handle == null);
}
