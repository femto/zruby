//! Starts other programs, for `spawn`, `system`, `exec` and `IO.popen`.
//!
//! `std.process.spawn` can only redirect a child's first three descriptors, and has no umask,
//! limits or `close_others`. This does what CRuby does: fork, set the child up as the options
//! say, and exec. Everything the child needs is allocated before the fork, since another
//! thread may have been holding the allocator's lock.

const std = @import("std");
const c = std.c;

/// Makes a terminal the controlling one. `std.c` doesn't have macOS's.
const tiocsctty: c_int = if (@hasDecl(c.T, "IOCSCTTY")) c.T.IOCSCTTY else 0x20007461;

/// Held for as long as this process has the writing end of the pipe that a child reports to, and
/// by `Process.fork`, so that no other child gets a copy of it, which would keep it open.
pub var fork_lock: std.Io.Mutex = .init;

/// `to` in the child is what `from` is in this process.
pub const Redirect = struct { to: c.fd_t, from: c.fd_t };

pub const Limit = struct { resource: c.rlimit_resource, value: c.rlimit };

pub const Options = struct {
    /// Zero for a new group.
    pgroup: ?c.pid_t = null,
    umask: ?c.mode_t = null,
    /// No `to` is in here twice, or in `close` too.
    redirects: []const Redirect = &.{},
    close: []const c.fd_t = &.{},
    /// Close everything from 3 to this that isn't redirected. See `highestFd`.
    close_others: ?c.fd_t = null,
    limits: []const Limit = &.{},
    chdir: ?[*:0]const u8 = null,
    /// A terminal to start a new session on, before anything else. It becomes the first three
    /// descriptors, so `redirects` can copy from those.
    tty: ?c.fd_t = null,

    fn redirectsTo(self: *const Options, fd: c.fd_t) bool {
        for (self.redirects) |redirect| if (redirect.to == fd) return true;
        return false;
    }

    /// A copy of `fd` that nothing here will replace or close, or null with errno set. It isn't
    /// a number to copy from either, since that has to fail if it wasn't open before.
    fn copyAside(self: *const Options, fd: c.fd_t) ?c.fd_t {
        var lowest: c.fd_t = 3;
        while (true) {
            const copy = c.fcntl(fd, c.F.DUPFD_CLOEXEC, lowest);
            if (copy < 0) {
                // What it says if `lowest` is past the limit, though it's for the same reason.
                if (c.errno(copy) == .INVAL) c._errno().* = @backingInt(c.E.MFILE);
                return null;
            }
            if (!self.mentions(copy)) return copy;
            _ = c.close(copy);
            lowest = copy + 1;
        }
    }

    fn mentions(self: *const Options, fd: c.fd_t) bool {
        if (self.tty != null and fd <= 2) return true;
        for (self.redirects) |redirect| if (redirect.to == fd or redirect.from == fd) return true;
        return std.mem.findScalar(c.fd_t, self.close, fd) != null;
    }
};

/// The highest descriptor that is open, for `Options.close_others`.
pub fn highestFd() c.fd_t {
    const dir = c.opendir("/dev/fd") orelse return 1023;
    defer _ = c.closedir(dir);
    var highest: c.fd_t = 2;
    while (c.readdir(dir)) |entry| {
        const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&entry.name)), 0);
        highest = @max(highest, std.fmt.parseInt(c.fd_t, name, 10) catch continue);
    }
    return highest;
}

pub const Command = struct {
    /// Null if there is no such program. That is found out before the fork, but options are
    /// applied first, so that a problem with one is what gets reported.
    path: ?[*:0]const u8,
    /// The arguments start at 1. Zero is room for `sh`, to run a script without a `#!`.
    argv: [:null]?[*:0]const u8,
    env: [*:null]const ?[*:0]const u8,
    options: Options,
    /// As long as `options.redirects`.
    copies: []c.fd_t,
};

/// What went wrong, and doing what.
pub const Failure = struct {
    step: Step,
    err: c.E,

    pub const Step = enum(u8) { fcntl, setpgid, dup2, close, setrlimit, chdir, exec, seteuid };

    fn last(step: Step) Failure {
        return .{ .step = step, .err = c.errno(-1) };
    }
};

/// Becomes `command`. Only returns if that fails, with the options still applied.
pub fn replace(command: Command) Failure {
    return run(command);
}

pub const Spawned = struct {
    pid: c.pid_t,
    /// Set if the program never started. The child has been reaped.
    failure: ?Failure = null,
};

/// Fails if there are no more descriptors or processes.
pub fn spawn(io: std.Io, command: Command) union(enum) { child: Spawned, err: c.E } {
    fork_lock.lockUncancelable(io);
    var locked = true;
    defer if (locked) fork_lock.unlock(io);
    // Closed by a successful exec, and otherwise written to.
    var pipe: [2]c.fd_t = undefined;
    if (c.pipe(&pipe) != 0) return .{ .err = c.errno(-1) };
    for (pipe) |fd| _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));

    // A handler of ours must not run in the child, where it would write to the descriptors
    // that wake this process up.
    var old_mask: c.sigset_t = undefined;
    var ignored: c.sigset_t = undefined;
    const all = std.posix.sigfillset();
    _ = c.pthread_sigmask(c.SIG.SETMASK, &all, &old_mask);
    const pid = c.fork();
    if (pid == 0) {
        resetSignals();
        _ = c.pthread_sigmask(c.SIG.SETMASK, &old_mask, &ignored);
        _ = c.close(pipe[0]);
        // Without a copy, nothing has been changed yet and the pipe is still good for saying so.
        const aside = if (command.options.mentions(pipe[1])) command.options.copyAside(pipe[1]) else pipe[1];
        const report = aside orelse pipe[1];
        const failure: Failure = if (aside == null) .last(.fcntl) else failure: {
            if (report != pipe[1]) _ = c.close(pipe[1]);
            break :failure run(command);
        };
        const message = [2]c_int{ @backingInt(failure.step), @backingInt(failure.err) };
        _ = c.write(report, std.mem.asBytes(&message), @sizeOf(@TypeOf(message)));
        c._exit(127);
    }
    const fork_err = c.errno(pid);
    _ = c.close(pipe[1]);
    fork_lock.unlock(io);
    locked = false;
    _ = c.pthread_sigmask(c.SIG.SETMASK, &old_mask, &ignored);
    defer _ = c.close(pipe[0]);
    if (pid < 0) return .{ .err = fork_err };

    var message: [2]c_int = undefined;
    const n = while (true) {
        const n = c.read(pipe[0], std.mem.asBytes(&message), @sizeOf(@TypeOf(message)));
        if (n >= 0 or c.errno(n) != .INTR) break n;
    };
    if (n != @sizeOf(@TypeOf(message))) return .{ .child = .{ .pid = pid } };
    while (c.waitpid(pid, null, 0) < 0 and c.errno(-1) == .INTR) {}
    return .{ .child = .{ .pid = pid, .failure = .{
        .step = @fromBackingInt(@intCast(message[0])),
        .err = @fromBackingInt(@intCast(message[1])),
    } } };
}

/// Puts back the default for each signal that has a handler, as exec would.
fn resetSignals() void {
    for (1..c.NSIG) |signo| {
        var action: c.Sigaction = undefined;
        if (c.sigaction(@fromBackingInt(@intCast(signo)), null, &action) != 0) continue;
        if (action.handler.handler == c.SIG.DFL or action.handler.handler == c.SIG.IGN) continue;
        action = .{ .handler = .{ .handler = c.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
        _ = c.sigaction(@fromBackingInt(@intCast(signo)), &action, null);
    }
}

fn run(command: Command) Failure {
    if (apply(command.options, command.copies)) |failure| return failure;
    const path = command.path orelse return .{ .step = .exec, .err = .NOENT };
    const args = command.argv[1..];
    _ = c.execve(path, args.ptr, command.env);
    const failure: Failure = .last(.exec);
    if (failure.err != .NOEXEC) return failure;
    command.argv[0] = "sh";
    command.argv[1] = path;
    _ = c.execve("/bin/sh", command.argv.ptr, command.env);
    return .last(.exec);
}

fn apply(options: Options, copies: []c.fd_t) ?Failure {
    if (options.tty) |tty| {
        // Neither can fail in a way that CRuby reports.
        _ = c.setsid();
        _ = c.ioctl(tty, tiocsctty, @as(c_int, 0));
        for (0..3) |fd| {
            if (c.dup2(tty, @intCast(fd)) < 0) return .last(.dup2);
        }
        // `dup2` does nothing if the terminal is already there, which it can be if this
        // process had closed its own stdio. Then it's still close-on-exec.
        if (tty <= 2) _ = c.fcntl(tty, c.F.SETFD, @as(c_int, 0));
        if (c.seteuid(c.getuid()) != 0) return .last(.seteuid);
    }
    if (options.pgroup) |pgroup| {
        if (c.setpgid(0, pgroup) != 0) return .last(.setpgid);
    }
    if (options.umask) |mask| _ = c.umask(mask);

    // Each source is copied out of the way first, so that `a => b, b => a` swaps them.
    for (options.redirects, copies, 0..) |redirect, *copy, i| {
        copy.* = options.copyAside(redirect.from) orelse {
            const failure: Failure = .last(.dup2);
            for (copies[0..i]) |fd| _ = c.close(fd);
            return failure;
        };
    }
    defer for (copies) |fd| {
        _ = c.close(fd);
    };
    for (options.redirects, copies) |redirect, copy| {
        if (c.dup2(copy, redirect.to) < 0) return .last(.dup2);
    }
    for (options.close) |fd| {
        if (c.close(fd) != 0) return .last(.close);
    }
    if (options.close_others) |highest| {
        // Closed by the exec instead of here, as `report` is one of them.
        var fd: c.fd_t = 3;
        while (fd <= highest) : (fd += 1) {
            if (!options.redirectsTo(fd)) _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        }
    }

    // Last of these, as a limit on descriptors would get in the way of the copies.
    for (options.limits) |*limit| {
        if (c.setrlimit(limit.resource, &limit.value) != 0) return .last(.setrlimit);
    }
    if (options.chdir) |dir| {
        if (c.chdir(dir) != 0) return .last(.chdir);
    }
    return null;
}
