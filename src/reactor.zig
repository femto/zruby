const std = @import("std");
const builtin = @import("builtin");
const ThreadState = @import("thread.zig").ThreadState;

pub const Wants = enum { read, write };

const Backend = switch (builtin.os.tag) {
    .linux => @import("reactor/epoll.zig"),
    else => @import("reactor/kqueue.zig"),
};

pub const Reactor = struct {
    pub const Watch = struct {
        fd: i32,
        wants: Wants,
    };

    const PerKey = struct {
        first: *ThreadState,
        rest: std.ArrayList(*ThreadState) = .empty,

        fn contains(self: *const PerKey, ts: *ThreadState) bool {
            if (self.first == ts) return true;
            for (self.rest.items) |w| if (w == ts) return true;
            return false;
        }
    };

    const FdSlot = struct {
        read: ?PerKey = null,
        write: ?PerKey = null,

        fn slot(self: *FdSlot, wants: Wants) *?PerKey {
            return switch (wants) {
                .read => &self.read,
                .write => &self.write,
            };
        }
    };

    backend: Backend = .{},
    /// How many threads are parked on an fd. The scheduler reads this to tell "nothing
    /// to run *yet*" (poll and wait) from "nothing to run, ever" (deadlock).
    parked: usize = 0,
    /// O(1) fd-indexed table of threads parked on `(fd, wants)`.
    slots: std.ArrayList(FdSlot) = .empty,
    /// Multi-fd watches per thread for `IO.select` (`waiting_fd == -2`).
    multi_watches: std.AutoHashMapUnmanaged(*ThreadState, std.ArrayList(Watch)) = .empty,
    /// Threads parked on each child's exit. Only `first` has the backend's watch:
    /// kqueue has one knote per pid, so a second `armExit` would take it over.
    exits: std.AutoHashMapUnmanaged(std.c.pid_t, PerKey) = .empty,

    wake_r: i32 = -1,
    wake_w: std.atomic.Value(i32) = .init(-1),

    fn ensureSlot(self: *Reactor, mem: std.mem.Allocator, fd: i32) !*FdSlot {
        const idx: usize = @intCast(fd);
        if (idx >= self.slots.items.len) {
            const old_len = self.slots.items.len;
            const new_len = idx + 1;
            try self.slots.ensureTotalCapacity(mem, new_len);
            self.slots.appendNTimesAssumeCapacity(.{}, new_len - old_len);
        }
        return &self.slots.items[idx];
    }

    fn slotPtr(self: *Reactor, fd: i32, wants: Wants) ?*?PerKey {
        if (fd < 0) return null;
        const idx: usize = @intCast(fd);
        if (idx >= self.slots.items.len) return null;
        return self.slots.items[idx].slot(wants);
    }

    fn addWaiter(self: *Reactor, mem: std.mem.Allocator, fd: i32, wants: Wants, ts: *ThreadState) !void {
        const fd_slot = try self.ensureSlot(mem, fd);
        const s = fd_slot.slot(wants);
        if (s.* == null) {
            s.* = .{ .first = ts };
            return;
        }
        try s.*.?.rest.append(mem, ts);
    }

    const RemoveResult = union(enum) {
        /// `ts` was not the armed (`first`) waiter (or not registered); backend unchanged.
        unchanged,
        /// `ts` was `first` and another waiter took its place; backend must re-arm for it.
        promoted: *ThreadState,
        /// `ts` was the last waiter; backend must disarm `(fd, wants)`.
        empty,
    };

    fn removeWaiter(self: *Reactor, mem: std.mem.Allocator, fd: i32, wants: Wants, ts: *ThreadState) RemoveResult {
        const s = self.slotPtr(fd, wants) orelse return .unchanged;
        const pk = &(s.* orelse return .unchanged);
        if (pk.first == ts) {
            if (pk.rest.pop()) |next| {
                pk.first = next;
                return .{ .promoted = next };
            }
            pk.rest.deinit(mem);
            s.* = null;
            return .empty;
        }
        for (pk.rest.items, 0..) |w, i| {
            if (w == ts) {
                _ = pk.rest.swapRemove(i);
                return .unchanged;
            }
        }
        return .unchanged;
    }

    fn detachWaiter(self: *Reactor, mem: std.mem.Allocator, fd: i32, wants: Wants, ts: *ThreadState) void {
        switch (self.removeWaiter(mem, fd, wants, ts)) {
            .unchanged => {},
            .promoted => |other| {
                const ok = self.backend.arm(fd, wants, other, mem) catch false;
                if (!ok) {
                    self.backend.disarmFd(fd, wants);
                    self.wakeKey(mem, fd, wants);
                }
            },
            .empty => self.backend.disarmFd(fd, wants),
        }
    }

    /// Arm a one-shot readiness watch on `fd` for `ts`, which is about to park.
    /// Returns false when `fd` is always ready, so there is nothing to park on.
    pub fn register(self: *Reactor, mem: std.mem.Allocator, fd: i32, wants: Wants, ts: *ThreadState) !bool {
        try self.backend.open(mem);
        const existing = if (self.slotPtr(fd, wants)) |s| s.* != null else false;
        if (!existing) {
            if (!try self.backend.arm(fd, wants, ts, mem)) return false;
        }
        errdefer if (!existing) self.backend.disarmFd(fd, wants);
        try self.addWaiter(mem, fd, wants, ts);

        ts.waiting_fd = fd;
        ts.waiting_wants = wants;
        ts.interruptible = true;
        self.parked += 1;
        return true;
    }

    /// Arm one-shot readiness watches on all `watches` for `ts` (multi-fd `IO.select`).
    /// Returns false if any fd is always ready, rolling back watches armed in this call.
    pub fn registerMany(self: *Reactor, mem: std.mem.Allocator, watches: []const Watch, ts: *ThreadState) !bool {
        try self.backend.open(mem);
        var list: std.ArrayList(Watch) = .empty;
        errdefer {
            self.rollbackWatches(mem, ts, list.items);
            list.deinit(mem);
        }
        try list.ensureTotalCapacity(mem, watches.len);

        for (watches) |w| {
            const armed_here = if (self.slotPtr(w.fd, w.wants)) |s| blk: {
                if (s.*) |*pk| {
                    if (pk.contains(ts)) continue;
                    break :blk false;
                }
                break :blk true;
            } else true;
            if (armed_here) {
                if (!try self.backend.arm(w.fd, w.wants, ts, mem)) {
                    self.rollbackWatches(mem, ts, list.items);
                    list.deinit(mem);
                    return false;
                }
            }
            errdefer if (armed_here) self.backend.disarmFd(w.fd, w.wants);
            try self.addWaiter(mem, w.fd, w.wants, ts);
            list.appendAssumeCapacity(w);
        }

        try self.multi_watches.put(mem, ts, list);
        ts.waiting_fd = -2;
        ts.interruptible = true;
        self.parked += 1;
        return true;
    }

    fn rollbackWatches(self: *Reactor, mem: std.mem.Allocator, ts: *ThreadState, watches: []const Watch) void {
        for (watches) |w| self.detachWaiter(mem, w.fd, w.wants, ts);
    }

    /// Take back the registration `ts` parked on, so it can be woken early. Its event
    /// may still be armed, and would otherwise wake it again later and count it twice.
    pub fn cancel(self: *Reactor, mem: std.mem.Allocator, ts: *ThreadState) void {
        std.debug.assert(ts.interruptible);
        if (ts.waiting_pid > 0) {
            self.cancelExit(mem, ts);
            return;
        }
        if (ts.waiting_fd == -2) {
            self.cancelAllFor(mem, ts);
            return;
        }
        const fd = ts.waiting_fd;
        const wants = ts.waiting_wants;
        ts.waiting_fd = -1;
        ts.interruptible = false;
        self.parked -= 1;
        self.detachWaiter(mem, fd, wants, ts);
    }

    fn cancelAllFor(self: *Reactor, mem: std.mem.Allocator, ts: *ThreadState) void {
        const entry = self.multi_watches.fetchRemove(ts);
        ts.waiting_fd = -1;
        ts.interruptible = false;
        self.parked -= 1;
        if (entry) |kv| {
            var list = kv.value;
            defer list.deinit(mem);
            for (list.items) |w| self.detachWaiter(mem, w.fd, w.wants, ts);
        }
    }

    /// Wake every thread parked on `fd` (both read and write), e.g. when `fd` is closed.
    pub fn wakeFd(self: *Reactor, mem: std.mem.Allocator, fd: i32) void {
        self.disarmAndWake(mem, fd, .read);
        self.disarmAndWake(mem, fd, .write);
    }

    fn disarmAndWake(self: *Reactor, mem: std.mem.Allocator, fd: i32, wants: Wants) void {
        const s = self.slotPtr(fd, wants) orelse return;
        if (s.* == null) return;
        self.backend.disarmFd(fd, wants);
        self.wakeKey(mem, fd, wants);
    }

    /// Make every thread parked on `(fd, wants)` runnable.
    fn wakeKey(self: *Reactor, mem: std.mem.Allocator, fd: i32, wants: Wants) void {
        const s = self.slotPtr(fd, wants) orelse return;
        var pk = s.* orelse return;
        s.* = null;
        defer pk.rest.deinit(mem);

        self.wakeWaiter(mem, pk.first);
        for (pk.rest.items) |w| {
            self.wakeWaiter(mem, w);
        }
    }

    fn wakeWaiter(self: *Reactor, mem: std.mem.Allocator, w: *ThreadState) void {
        if (!w.interruptible) return;
        if (w.waiting_fd == -2) {
            self.cancelAllFor(mem, w);
        } else {
            w.waiting_fd = -1;
            w.interruptible = false;
            self.parked -= 1;
        }
        w.setStatus(.runnable);
    }

    /// Open the wakeup pipe and register its read end. Idempotent.
    pub fn enableWakeup(self: *Reactor, mem: std.mem.Allocator) !void {
        if (self.wake_r >= 0) return;
        try self.backend.open(mem);
        var fds: [2]std.c.fd_t = undefined;
        if (std.c.pipe(&fds) != 0) return error.ReactorOpenFailed;
        errdefer for (fds) |fd| {
            _ = std.c.close(fd);
        };
        for (fds) |fd| {
            try @import("io.zig").setNonblock(fd);
            if (std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC)) < 0) return error.ReactorOpenFailed;
        }

        try self.backend.armWakeup(fds[0]);

        self.wake_r = fds[0];
        self.wake_w.store(fds[1], .release);
    }

    /// Wake a `poll` that is asleep, or make the next one return at once. Safe from a
    /// signal handler: one `write`, with `errno` put back the way it was found.
    pub fn poke(self: *Reactor) void {
        const fd = self.wake_w.load(.acquire);
        if (fd < 0) return;
        const saved = std.c._errno().*;
        defer std.c._errno().* = saved;
        const byte: u8 = 0;
        // A full pipe already has a wakeup in it.
        _ = std.c.write(fd, @ptrCast(&byte), 1);
    }

    fn drainWakeup(self: *Reactor) void {
        var buf: [64]u8 = undefined;
        while (std.c.read(self.wake_r, &buf, buf.len) > 0) {}
    }

    /// Arm a one-shot watch for child `pid` exiting, for `ts`, which is about to park.
    /// Returns false when there is nothing to wait for
    pub fn registerExit(self: *Reactor, mem: std.mem.Allocator, pid: std.c.pid_t, ts: *ThreadState) !bool {
        try self.backend.open(mem);
        if (self.exits.getPtr(pid)) |pk| {
            try pk.rest.append(mem, ts);
        } else {
            try self.exits.ensureUnusedCapacity(mem, 1);
            if (!try self.backend.armExit(pid, ts)) return false;
            self.exits.putAssumeCapacity(pid, .{ .first = ts });
        }
        ts.waiting_pid = pid;
        ts.interruptible = true;
        self.parked += 1;
        return true;
    }

    fn cancelExit(self: *Reactor, mem: std.mem.Allocator, ts: *ThreadState) void {
        const pid = ts.waiting_pid;
        if (self.exits.getPtr(pid)) |pk| {
            if (pk.first == ts) {
                self.backend.disarmExit(pid, ts);
                if (pk.rest.pop()) |next| {
                    pk.first = next;
                    // The child may have exited since, taking the event with the old
                    // watch; then the others probe again rather than park on nothing.
                    const ok = self.backend.armExit(pid, next) catch false;
                    if (!ok) self.wakeExit(mem, pid);
                } else {
                    pk.rest.deinit(mem);
                    _ = self.exits.remove(pid);
                }
            } else {
                for (pk.rest.items, 0..) |w, i| if (w == ts) {
                    _ = pk.rest.swapRemove(i);
                    break;
                };
            }
        }
        ts.waiting_pid = 0;
        ts.waiting_fd = -1;
        ts.interruptible = false;
        self.parked -= 1;
    }

    /// Make every thread parked on `pid`'s exit runnable.
    fn wakeExit(self: *Reactor, mem: std.mem.Allocator, pid: std.c.pid_t) void {
        var kv = self.exits.fetchRemove(pid) orelse return;
        defer kv.value.rest.deinit(mem);
        wakeExitWaiter(self, kv.value.first);
        for (kv.value.rest.items) |w| wakeExitWaiter(self, w);
    }

    fn wakeExitWaiter(self: *Reactor, w: *ThreadState) void {
        w.waiting_pid = 0;
        w.waiting_fd = -1;
        w.interruptible = false;
        self.parked -= 1;
        w.setStatus(.runnable);
    }

    /// Collect ready fds and mark their threads runnable, returning how many woke.
    ///
    /// Waits up to `timeout_ns` for one to be ready or the reactor to be poked, forever
    /// when null; that's what the scheduler does when it has nothing else to run. A
    /// poke or a timeout wakes nobody, so this can return 0 either way.
    pub fn poll(self: *Reactor, mem: std.mem.Allocator, timeout_ns: ?u64) !usize {
        if (!self.backend.isOpen()) {
            if (timeout_ns == 0) return 0;
            // Only a sleeping thread gets here without fds: the wait is its timer.
            try self.backend.open(mem);
        }

        var ready: [Backend.max_ready]*ThreadState = undefined;
        var wakeup = false;
        const n = try self.backend.wait(timeout_ns, &ready, &wakeup);
        if (wakeup) self.drainWakeup();

        for (ready[0..n]) |ts| {
            if (ts.waiting_pid > 0) {
                self.wakeExit(mem, ts.waiting_pid);
            } else if (ts.interruptible) {
                if (ts.waiting_fd == -2) {
                    self.cancelAllFor(mem, ts);
                    ts.setStatus(.runnable);
                } else {
                    // The one-shot watch is gone, so everyone it stood for goes: each
                    // retries its syscall, and whoever loses the race parks again.
                    self.wakeKey(mem, ts.waiting_fd, ts.waiting_wants);
                }
            }
        }
        return n;
    }

    fn clearWaiters(self: *Reactor, mem: std.mem.Allocator) void {
        for (self.slots.items) |*sl| {
            if (sl.read) |*pk| pk.rest.deinit(mem);
            if (sl.write) |*pk| pk.rest.deinit(mem);
        }
        self.slots.deinit(mem);
        self.slots = .empty;

        var mit = self.multi_watches.valueIterator();
        while (mit.next()) |list| list.deinit(mem);
        self.multi_watches.deinit(mem);
        self.multi_watches = .empty;

        var eit = self.exits.valueIterator();
        while (eit.next()) |pk| pk.rest.deinit(mem);
        self.exits.deinit(mem);
        self.exits = .empty;
    }

    pub fn deinit(self: *Reactor, mem: std.mem.Allocator) void {
        self.clearWaiters(mem);
        if (self.wake_r >= 0) {
            _ = std.c.close(self.wake_r);
            _ = std.c.close(self.wake_w.swap(-1, .acq_rel));
            self.wake_r = -1;
        }
        self.backend.deinit(mem);
    }

    pub fn afterForkChild(self: *Reactor, mem: std.mem.Allocator) void {
        const had_wakeup = self.wake_r >= 0;
        if (self.wake_r >= 0) {
            _ = std.c.close(self.wake_r);
            _ = std.c.close(self.wake_w.swap(-1, .acq_rel));
            self.wake_r = -1;
        }
        self.backend.deinit(mem);
        self.backend = .{};
        self.parked = 0;
        self.clearWaiters(mem);
        if (had_wakeup) {
            self.enableWakeup(mem) catch {};
        }
    }
};

const testing = std.testing;
const Process = @import("process.zig").Process;

fn makeTestPipe() ![2]std.c.fd_t {
    var fds: [2]std.c.fd_t = undefined;
    if (std.c.pipe(&fds) != 0) return error.PipeFailed;
    return fds;
}

fn makeDummyWaiter(mem: std.mem.Allocator, rt: *@import("runtime.zig").Runtime) !*ThreadState {
    const ts = try mem.create(ThreadState);
    ts.* = .{
        .rt = rt,
        .vm = undefined,
        .root_fiber = undefined,
        .fiber = undefined,
        .status = .io_wait,
        .in_run_queue = true,
    };
    return ts;
}

test "reactor wakeFd disarms pending watch before close and waiter free" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    var reactor: Reactor = .{};
    defer reactor.deinit(mem);

    const fds = try makeTestPipe();
    var r_open = true;
    defer if (r_open) {
        _ = std.c.close(fds[0]);
    };
    defer _ = std.c.close(fds[1]);

    var ts: ?*ThreadState = try makeDummyWaiter(mem, proc.vm.rt);
    defer if (ts) |w| mem.destroy(w);
    try testing.expect(try reactor.register(mem, fds[0], .read, ts.?));
    try testing.expectEqual(@as(usize, 1), reactor.parked);

    // Do NOT poll first: kqueue still holds the arm in its pending `changes` buffer.
    reactor.wakeFd(mem, fds[0]);
    try testing.expectEqual(@as(usize, 0), reactor.parked);
    try testing.expectEqual(ThreadState.Status.runnable, ts.?.status);

    _ = std.c.close(fds[0]);
    r_open = false;
    mem.destroy(ts.?);
    ts = null;

    // Polling must not deliver an EV_ERROR / stale event referencing freed `ts`.
    try testing.expectEqual(@as(usize, 0), try reactor.poll(mem, 0));
}

test "reactor wakeFd disarms flushed kernel watch on open fd before waiter free" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    var reactor: Reactor = .{};
    defer reactor.deinit(mem);

    const fds = try makeTestPipe();
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);

    var ts: ?*ThreadState = try makeDummyWaiter(mem, proc.vm.rt);
    defer if (ts) |w| mem.destroy(w);
    try testing.expect(try reactor.register(mem, fds[0], .read, ts.?));
    // Flush the watch into the kernel backend.
    try testing.expectEqual(@as(usize, 0), try reactor.poll(mem, 0));

    // Simulates autoclose=false or a dup'd fd where the open file description stays alive.
    reactor.wakeFd(mem, fds[0]);
    try testing.expectEqual(@as(usize, 0), reactor.parked);
    try testing.expectEqual(ThreadState.Status.runnable, ts.?.status);
    mem.destroy(ts.?);
    ts = null;

    const byte: u8 = 'x';
    _ = std.c.write(fds[1], @ptrCast(&byte), 1);

    try testing.expectEqual(@as(usize, 0), try reactor.poll(mem, 0));
}

test "reactor cancel promoted then last waiter disarms pending duplicate changes" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    var reactor: Reactor = .{};
    defer reactor.deinit(mem);

    const fds = try makeTestPipe();
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);

    var ts1: ?*ThreadState = try makeDummyWaiter(mem, proc.vm.rt);
    defer if (ts1) |w| mem.destroy(w);
    var ts2: ?*ThreadState = try makeDummyWaiter(mem, proc.vm.rt);
    defer if (ts2) |w| mem.destroy(w);

    // Do NOT poll first: `ts1` is still in kqueue's pending `changes` buffer.
    // Cancelling `ts1` must update that entry in place rather than append a duplicate.
    try testing.expect(try reactor.register(mem, fds[0], .read, ts1.?));
    try testing.expect(try reactor.register(mem, fds[0], .read, ts2.?));
    reactor.cancel(mem, ts1.?);
    reactor.cancel(mem, ts2.?);
    try testing.expectEqual(@as(usize, 0), reactor.parked);
    mem.destroy(ts1.?);
    ts1 = null;
    mem.destroy(ts2.?);
    ts2 = null;

    const byte: u8 = 'x';
    _ = std.c.write(fds[1], @ptrCast(&byte), 1);

    try testing.expectEqual(@as(usize, 0), try reactor.poll(mem, 0));
}

test "reactor cancel promoted then last waiter disarms shadowed kernel watch" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    var reactor: Reactor = .{};
    defer reactor.deinit(mem);

    const fds = try makeTestPipe();
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);

    var ts1: ?*ThreadState = try makeDummyWaiter(mem, proc.vm.rt);
    defer if (ts1) |w| mem.destroy(w);
    var ts2: ?*ThreadState = try makeDummyWaiter(mem, proc.vm.rt);
    defer if (ts2) |w| mem.destroy(w);

    try testing.expect(try reactor.register(mem, fds[0], .read, ts1.?));
    // Flush `ts1` into the kernel backend.
    try testing.expectEqual(@as(usize, 0), try reactor.poll(mem, 0));

    try testing.expect(try reactor.register(mem, fds[0], .read, ts2.?));
    try testing.expectEqual(@as(usize, 2), reactor.parked);

    // Cancelling `ts1` promotes `ts2` (buffering a re-arm on kqueue while `ts1` is still in kernel).
    reactor.cancel(mem, ts1.?);
    // Cancelling `ts2` before a poll must also delete `ts1`'s kernel watch.
    reactor.cancel(mem, ts2.?);
    try testing.expectEqual(@as(usize, 0), reactor.parked);
    mem.destroy(ts1.?);
    ts1 = null;
    mem.destroy(ts2.?);
    ts2 = null;

    const byte: u8 = 'x';
    _ = std.c.write(fds[1], @ptrCast(&byte), 1);

    try testing.expectEqual(@as(usize, 0), try reactor.poll(mem, 0));
}

test "reactor cancel non-first waiter keeps first waiter armed" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    var reactor: Reactor = .{};
    defer reactor.deinit(mem);

    const fds = try makeTestPipe();
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);

    const ts1 = try makeDummyWaiter(mem, proc.vm.rt);
    defer mem.destroy(ts1);
    var ts2: ?*ThreadState = try makeDummyWaiter(mem, proc.vm.rt);
    defer if (ts2) |w| mem.destroy(w);

    try testing.expect(try reactor.register(mem, fds[0], .read, ts1));
    try testing.expect(try reactor.register(mem, fds[0], .read, ts2.?));
    reactor.cancel(mem, ts2.?);
    mem.destroy(ts2.?);
    ts2 = null;
    try testing.expectEqual(@as(usize, 1), reactor.parked);

    const byte: u8 = 'x';
    _ = std.c.write(fds[1], @ptrCast(&byte), 1);

    try testing.expectEqual(@as(usize, 1), try reactor.poll(mem, 0));
    try testing.expectEqual(@as(usize, 0), reactor.parked);
    try testing.expectEqual(ThreadState.Status.runnable, ts1.status);
}

test "reactor cancel promoted waiter on closed fd clears backend cleanly" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    var reactor: Reactor = .{};
    defer reactor.deinit(mem);

    const fds = try makeTestPipe();
    var r_open = true;
    defer if (r_open) {
        _ = std.c.close(fds[0]);
    };
    defer _ = std.c.close(fds[1]);

    var ts1: ?*ThreadState = try makeDummyWaiter(mem, proc.vm.rt);
    defer if (ts1) |w| mem.destroy(w);
    var ts2: ?*ThreadState = try makeDummyWaiter(mem, proc.vm.rt);
    defer if (ts2) |w| mem.destroy(w);

    try testing.expect(try reactor.register(mem, fds[0], .read, ts1.?));
    try testing.expectEqual(@as(usize, 0), try reactor.poll(mem, 0));
    try testing.expect(try reactor.register(mem, fds[0], .read, ts2.?));

    // Closing the raw fd underneath exercises epoll's failed promoted re-arm fallback
    // (`disarmFd` + `wakeKey`) and kqueue's `disarmFd` cleanup.
    _ = std.c.close(fds[0]);
    r_open = false;

    reactor.cancel(mem, ts1.?);
    mem.destroy(ts1.?);
    ts1 = null;

    if (ts2.?.interruptible) reactor.cancel(mem, ts2.?);
    try testing.expectEqual(@as(usize, 0), reactor.parked);
    mem.destroy(ts2.?);
    ts2 = null;

    try testing.expectEqual(@as(usize, 0), try reactor.poll(mem, 0));
}

test "reactor wakeFd disarms other fds of a multi-fd waiter" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    var reactor: Reactor = .{};
    defer reactor.deinit(mem);

    const p1 = try makeTestPipe();
    defer _ = std.c.close(p1[0]);
    defer _ = std.c.close(p1[1]);
    const p2 = try makeTestPipe();
    defer _ = std.c.close(p2[0]);
    defer _ = std.c.close(p2[1]);

    var ts: ?*ThreadState = try makeDummyWaiter(mem, proc.vm.rt);
    defer if (ts) |w| mem.destroy(w);
    const watches = [_]Reactor.Watch{
        .{ .fd = p1[0], .wants = .read },
        .{ .fd = p2[0], .wants = .read },
    };
    try testing.expect(try reactor.registerMany(mem, &watches, ts.?));
    try testing.expectEqual(@as(usize, 0), try reactor.poll(mem, 0));

    reactor.wakeFd(mem, p1[0]);
    try testing.expectEqual(@as(usize, 0), reactor.parked);
    try testing.expectEqual(ThreadState.Status.runnable, ts.?.status);
    mem.destroy(ts.?);
    ts = null;

    const byte: u8 = 'x';
    _ = std.c.write(p2[1], @ptrCast(&byte), 1);

    try testing.expectEqual(@as(usize, 0), try reactor.poll(mem, 0));
}

test "reactor IO#close and IO#reopen while parked do not leave dangling thread pointers" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    const out = try proc.evalString(mem,
        \\res = []
        \\10.times do
        \\  r, w = IO.pipe
        \\  t = Thread.new do
        \\    begin
        \\      r.read(1)
        \\    rescue IOError
        \\      :closed
        \\    end
        \\  end
        \\  Thread.pass until t.stop?
        \\  r.close
        \\  res << t.value
        \\  w.close
        \\  RubyVM::TestSupport.settle
        \\end
        \\# autoclose=false keeps the OS fd open after IO#close
        \\r, w = IO.pipe
        \\r.autoclose = false
        \\fd = r.fileno
        \\t = Thread.new do
        \\  begin
        \\    r.read(1)
        \\  rescue IOError
        \\    :closed
        \\  end
        \\end
        \\Thread.pass until t.stop?
        \\r.close
        \\res << t.value
        \\w.write("x")
        \\RubyVM::TestSupport.settle
        \\IO.for_fd(fd).close
        \\w.close
        \\# IO#reopen replaces the fd while a reader is parked on it
        \\r1, w1 = IO.pipe
        \\r2, w2 = IO.pipe
        \\w2.write("z")
        \\t = Thread.new { r1.read(1) }
        \\Thread.pass until t.stop?
        \\r1.reopen(r2)
        \\res << (t.value == "z" ? :closed : :bad)
        \\RubyVM::TestSupport.settle
        \\[r1, w1, r2, w2].each(&:close)
        \\res.all?(:closed)
    );
    try testing.expect(out.isTruthy());
}
