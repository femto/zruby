const std = @import("std");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const RString = @import("string.zig").RString;

const c = std.c;

/// `openlog` keeps the pointer it's given, so this lives until the log closes.
var current_ident: ?[:0]u8 = null;

/// Ractors share the log, so one can write while another closes it.
var log_lock: std.atomic.Mutex = .unlocked;

fn lockLog() void {
    while (!log_lock.tryLock()) std.Thread.yield() catch {};
}

/// `Primitive.rb_syslog_open(ident, options, facility)` -> nil.
/// The caller has checked `ident` for null bytes.
pub fn primOpen(rt: *Runtime, ident: Value, options: Value, facility: Value) Error!Value {
    _ = rt;
    const new_ident = try std.heap.c_allocator.dupeSentinel(u8, ident.cast(RString).slice(), 0);
    lockLog();
    defer log_lock.unlock();
    c.openlog(new_ident.ptr, @intCast(options.toInt()), @intCast(facility.toInt()));
    if (current_ident) |old| std.heap.c_allocator.free(old);
    current_ident = new_ident;
    return .qnil;
}

/// `Primitive.rb_syslog_close` -> nil.
pub fn primClose(rt: *Runtime) Error!Value {
    _ = rt;
    lockLog();
    defer log_lock.unlock();
    c.closelog();
    if (current_ident) |old| std.heap.c_allocator.free(old);
    current_ident = null;
    return .qnil;
}

/// `Primitive.rb_syslog_setlogmask(mask)` -> the previous mask. A mask of 0
/// changes nothing.
pub fn primSetlogmask(rt: *Runtime, mask: Value) Error!Value {
    _ = rt;
    lockLog();
    defer log_lock.unlock();
    return Value.fromInt(c.setlogmask(@intCast(mask.toInt())));
}

/// `Primitive.rb_syslog_write(priority, message)` -> nil.
pub fn primWrite(rt: *Runtime, priority: Value, message: Value) Error!Value {
    const msg = try rt.mem.dupeSentinel(u8, message.cast(RString).slice(), 0);
    defer rt.mem.free(msg);
    lockLog();
    defer log_lock.unlock();
    c.syslog(@intCast(priority.toInt()), "%s", msg.ptr);
    return .qnil;
}
