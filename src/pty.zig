//! Opens pseudo-terminals, for `PTY`.

const std = @import("std");
const c = std.c;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const RArray = @import("array.zig").RArray;
const child = @import("child.zig");

extern "c" fn posix_openpt(flags: c_int) c.fd_t;
extern "c" fn grantpt(fd: c.fd_t) c_int;
extern "c" fn unlockpt(fd: c.fd_t) c_int;
extern "c" fn ptsname(fd: c.fd_t) ?[*:0]const u8;

/// Enough for `/dev/ttys000` and `/dev/pts/0`.
const max_name = 128;

const Pair = struct { master: c.fd_t, slave: c.fd_t, name: [max_name]u8, name_len: usize };

/// `Primitive.rb_pty_open(private)` -> the descriptors of the master and the slave, and the
/// slave's path. `private` keeps other users from writing to the terminal.
pub fn primOpen(rt: *Runtime, private: Value) Error!Value {
    const pair = open(rt.io, private.isTruthy()) orelse retry: {
        // Closing what's no longer used may be all that it takes.
        rt.gcForFd();
        break :retry open(rt.io, private.isTruthy());
    } orelse return rt.raiseWith(rt.eRuntimeError, "can't get Master/Slave device");
    errdefer {
        _ = c.close(pair.master);
        _ = c.close(pair.slave);
    }

    const scope = rt.newScope();
    defer scope.release();
    const name = scope.holdRef(try rt.newString(pair.name[0..pair.name_len]));
    const out = try RArray.init(rt, 3, rt.cArray);
    for ([_]Value{ Value.fromInt(pair.master), Value.fromInt(pair.slave), name.get() }) |v| {
        out.cast(RArray).pushPresized(rt.heap, v);
    }
    return out;
}

fn open(io: std.Io, private: bool) ?Pair {
    // No child may start before these are close-on-exec, and `ptsname` has only one buffer.
    child.fork_lock.lockUncancelable(io);
    defer child.fork_lock.unlock(io);

    const flags: c.O = .{ .ACCMODE = .RDWR, .NOCTTY = true };
    const master = posix_openpt(@bitCast(flags));
    if (master < 0) return null;
    const slave = openSlave(master, flags, private) orelse {
        _ = c.close(master);
        return null;
    };
    return slave;
}

fn openSlave(master: c.fd_t, flags: c.O, private: bool) ?Pair {
    if (c.fcntl(master, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) != 0) return null;
    if (grantpt(master) != 0 or unlockpt(master) != 0) return null;
    const name = std.mem.span(ptsname(master) orelse return null);
    var pair: Pair = .{ .master = master, .slave = -1, .name = undefined, .name_len = name.len };
    if (name.len > pair.name.len) return null;
    @memcpy(pair.name[0..name.len], name);

    var slave_flags = flags;
    slave_flags.CLOEXEC = true;
    pair.slave = c.open(@ptrCast(name.ptr), slave_flags);
    if (pair.slave < 0) return null;
    if (private and c.fchmod(pair.slave, 0o600) != 0) {
        _ = c.close(pair.slave);
        return null;
    }
    return pair;
}
