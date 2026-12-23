const std = @import("std");
const builtin = @import("builtin");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const RArray = @import("array.zig").RArray;

/// `std.c` has no `struct tm`, `localtime_r`, `gmtime_r`, `tzset`, `setenv`, or `unsetenv`.
/// This `struct tm` layout is shared by glibc, musl, and Darwin on 64-bit targets.
const Tm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int,
    gmtoff: c_long,
    zone: ?[*:0]const u8,
};

extern "c" fn localtime_r(clock: *const std.c.time_t, result: *Tm) ?*Tm;
extern "c" fn gmtime_r(clock: *const std.c.time_t, result: *Tm) ?*Tm;
extern "c" fn tzset() void;
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

var tz_lock: std.atomic.Mutex = .unlocked;
var tz_synced: bool = false;
var last_tz_set: bool = false;
var last_tz_len: usize = 0;
var last_tz_buf: [256]u8 = undefined;

fn syncLibcTz(tz_opt: ?[]const u8, mem: std.mem.Allocator) !void {
    if (tz_opt) |tz| {
        if (tz_synced and last_tz_set and last_tz_len == tz.len and std.mem.eql(u8, last_tz_buf[0..last_tz_len], tz)) {
            return;
        }
        if (tz.len < last_tz_buf.len) {
            var tmp: [256]u8 = undefined;
            @memcpy(tmp[0..tz.len], tz);
            tmp[tz.len] = 0;
            if (setenv("TZ", @ptrCast(&tmp), 1) != 0) {
                tz_synced = false;
                return error.OutOfMemory;
            }
            tzset();
            @memcpy(last_tz_buf[0..tz.len], tz);
            last_tz_buf[tz.len] = 0;
            last_tz_set = true;
            last_tz_len = tz.len;
            tz_synced = true;
        } else {
            const z = try mem.dupeSentinel(u8, tz, 0);
            defer mem.free(z);
            if (setenv("TZ", z.ptr, 1) != 0) {
                tz_synced = false;
                return error.OutOfMemory;
            }
            tzset();
            tz_synced = false;
        }
    } else {
        if (tz_synced and !last_tz_set) return;
        if (unsetenv("TZ") != 0) {
            tz_synced = false;
            return error.OutOfMemory;
        }
        tzset();
        last_tz_set = false;
        last_tz_len = 0;
        tz_synced = true;
    }
}

fn copyZoneName(z_opt: ?[*:0]const u8, buf: []u8, heap_out: *?[]u8, mem: std.mem.Allocator) !?[]const u8 {
    const z = z_opt orelse return null;
    const s = std.mem.span(z);
    if (s.len <= buf.len) {
        @memcpy(buf[0..s.len], s);
        return buf[0..s.len];
    }
    const copy = try mem.dupe(u8, s);
    heap_out.* = copy;
    return copy;
}

/// `Primitive.rb_time_fields(sec, utc)` -> `[year, mon, mday, hour, min, sec, utc_offset,
/// wday, yday, isdst, zone]` for the epoch second `sec`, in UTC or the process's local
/// zone, or `nil` when `sec` is outside libc's `time_t` range. `yday` counts from 0;
/// `zone` is the abbreviation, or nil when libc has none.
pub fn builtinTimeFields(rt: *Runtime, sec_arg: Value, utc: Value) Error!Value {
    if (sec_arg.isBignum()) return Value.qnil;
    if (!sec_arg.isFixnum()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(sec_arg)});
    const raw = sec_arg.toInt();
    // Match CRuby's __APPLE__ && __LP64__ cutoff so pre-1901/post-2038 dates use the
    // Gregorian fallback instead of Darwin's historical LMT offsets.
    if (comptime builtin.os.tag.isDarwin()) {
        if (raw < std.math.minInt(i32) or raw > std.math.maxInt(i32)) return Value.qnil;
    }
    const clock: std.c.time_t = std.math.cast(std.c.time_t, raw) orelse return Value.qnil;

    var tm: Tm = undefined;
    var zone_buf: [64]u8 = undefined;
    var zone_heap: ?[]u8 = null;
    defer if (zone_heap) |h| rt.mem.free(h);
    var zone_slice: ?[]const u8 = null;

    if (utc.isTruthy()) {
        if (gmtime_r(&clock, &tm) == null) return Value.qnil;
        zone_slice = try copyZoneName(tm.zone, &zone_buf, &zone_heap, rt.mem);
    } else {
        var tz_stack: [256]u8 = undefined;
        var tz_heap: ?[]u8 = null;
        defer if (tz_heap) |h| rt.mem.free(h);
        var tz_slice: ?[]const u8 = null;

        rt.lockEnv();
        if (rt.shared.environ_map.get("TZ")) |v| {
            if (v.len <= tz_stack.len) {
                @memcpy(tz_stack[0..v.len], v);
                tz_slice = tz_stack[0..v.len];
            } else {
                const copy = rt.mem.dupe(u8, v) catch {
                    rt.unlockEnv();
                    return error.OutOfMemory;
                };
                tz_heap = copy;
                tz_slice = copy;
            }
        }
        rt.unlockEnv();

        while (!tz_lock.tryLock()) std.Thread.yield() catch {};
        defer tz_lock.unlock();

        try syncLibcTz(tz_slice, rt.mem);
        if (localtime_r(&clock, &tm) == null) return Value.qnil;
        zone_slice = try copyZoneName(tm.zone, &zone_buf, &zone_heap, rt.mem);
    }

    const fields = [_]i64{ tm.year + 1900, tm.mon + 1, tm.mday, tm.hour, tm.min, tm.sec, tm.gmtoff, tm.wday, tm.yday, @intFromBool(tm.isdst > 0) };
    const scope = rt.newScope();
    defer scope.release();
    const zone = scope.holdRef(if (zone_slice) |s| blk: {
        const str = try rt.newString(s);
        str.freeze(rt);
        break :blk str;
    } else Value.qnil);
    const ary = try RArray.init(rt, fields.len + 1, rt.cArray);
    for (fields) |f| ary.cast(RArray).pushPresized(rt.heap, Value.fromInt(f));
    ary.cast(RArray).pushPresized(rt.heap, zone.get());
    ary.freeze(rt);
    return ary;
}

const testing = std.testing;
const Process = @import("process.zig").Process;
const RString = @import("string.zig").RString;

test "Time is immutable and Ractor-shareable, and utc/gmtime return new UTC instances" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\t = Time.at(1.25)
        \\local = [t.frozen?, Ractor.shareable?(t), t.utc?, t.inspect =~ /\A\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.25 [+-]\d{4}\z/, t.to_s =~ /\A\d{4}-\d\d-\d\d \d\d:\d\d:\d\d [+-]\d{4}\z/]
        \\u = t.utc
        \\diff = !u.equal?(t)
        \\same_when_utc = u.utc.equal?(u)
        \\[local, diff, same_when_utc, t.utc?, u.utc?, u.frozen?, Ractor.shareable?(u), u.inspect, u.to_s, t.gmtime.utc?,
        \\ Time.at(0).utc.inspect, Time.at(-1).utc.to_s, Time.at(1.5).utc.inspect, Time.at(1700000000).utc.inspect].inspect
    );
    try testing.expectEqualStrings(
        "[[true, true, false, 0, 0], true, true, false, true, true, true, \"1970-01-01 00:00:01.25 UTC\", \"1970-01-01 00:00:01 UTC\", true, " ++
            "\"1970-01-01 00:00:00 UTC\", \"1969-12-31 23:59:59 UTC\", \"1970-01-01 00:00:01.5 UTC\", \"2023-11-14 22:13:20 UTC\"]",
        out.cast(RString).slice(),
    );
}

test "Time#dup copies the instant and zone, and getutc is a UTC copy" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\t = Time.at(1.5)
        \\d = t.dup
        \\u = t.getutc
        \\from_at = Time.at(u)
        \\[d.equal?(t), d == t, d.utc?, u.equal?(t), u == t, u.utc?, t.utc?, u.inspect,
        \\ t.utc.dup.utc?, t.getgm.utc?, from_at.utc?, from_at == u, Time.at(t).equal?(t)].inspect
    );
    try testing.expectEqualStrings(
        "[false, true, false, false, true, true, false, \"1970-01-01 00:00:01.5 UTC\", true, true, true, true, false]",
        out.cast(RString).slice(),
    );
}

test "a local Time's offset agrees with its UTC fields" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Rebuild the local wall clock from UTC plus the reported offset, so the check
    // holds in any zone the tests run in.
    const out = try vm.evalString(mem,
        \\t = Time.at(1700000000)
        \\shifted = Time.at(t.to_i + t.utc_offset).utc.to_s.sub(" UTC", "")
        \\[t.to_s.start_with?(shifted), t.to_s =~ / [+-]\d{4}\z/ ? true : false, t.utc_offset.abs < 86400].inspect
    );
    try testing.expectEqualStrings("[true, true, true]", out.cast(RString).slice());
}

test "Time#year, Time#month, and Time#day return calendar fields" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\t = Time.at(1700000000).utc
        \\[t.year, t.month, t.mon, t.day, t.mday].inspect
    );
    try testing.expectEqualStrings("[2023, 11, 11, 14, 14]", out.cast(RString).slice());
}

test "Time.utc and Time.gm construct UTC time from calendar components" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\t1 = Time.utc(2023, 11, 14, 22, 13, 20)
        \\t2 = Time.gm(2023, "Nov", 14, 22, 13, 20)
        \\t3 = Time.utc(2000, 1, 1, 0, 0, 1.5)
        \\t4 = Time.utc(2000, 1, 1, 0, 0, 1, 500000)
        \\t5 = Time.utc(2000)
        \\t6 = Time.utc(20, 13, 22, 14, 11, 2023, 2, 318, false, "UTC")
        \\[t1.to_i, t1.utc?, t1 == t2, t1 == t6, t3.to_i, t3.nsec, t4.nsec, t5.to_s].inspect
    );
    try testing.expectEqualStrings("[1700000000, true, true, true, 946684801, 500000000, 500000000, \"2000-01-01 00:00:00 UTC\"]", out.cast(RString).slice());
}

test "Time#strftime formats directives with flags, widths and zone offsets" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\t = Time.utc(2004, 12, 31, 13, 5, 9) + 0.25
        \\bad = begin
        \\  t.strftime("abc%")
        \\rescue ArgumentError => e
        \\  e.message
        \\end
        \\[t.strftime("%F %T.%L %z %Z"), t.strftime("%a %^b %e %-d %_m %j %I%P %s"),
        \\ t.strftime("%c|%10A|%010a|%-10d|%:z|%::z|%:::z|%-z"), t.strftime("%G-W%V-%u %U %W %y %C"),
        \\ t.strftime("%3N %12N %Ey %Ed %q %:d %::::z %5%"), t.zone, bad].inspect
    );
    try testing.expectEqualStrings(
        \\["2004-12-31 13:05:09.250 +0000 UTC", "Fri DEC 31 31 12 366 01pm 1104498309", "Fri Dec 31 13:05:09 2004|    Friday|0000000Fri|31|+00:00|+00:00:00|+00|-0000", "2004-W53-5 52 52 04 20", "250 250000000000 04 %Ed %q %:d %::::z     %", "UTC", "invalid format: abc%"]
    , out.cast(RString).slice());
}
