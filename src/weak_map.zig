//! `ObjectSpace::WeakMap`. The map is an `RWeakMap`, whose entries live in a
//! `WeakMapTable` only it points at, so nothing in Ruby can reach the table itself.
//! Both halves of an entry are weak, and an entry is gone once either half's object
//! dies.
const std = @import("std");
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const ObjectHeader = object.ObjectHeader;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const RArray = @import("array.zig").RArray;

pub const RWeakMap = struct {
    header: ObjectHeader,
    fields: Value = Value.qundef,
    /// The `WeakMapTable`, or nil until the first entry. Held strongly: the table
    /// holds the entries weakly.
    table: Value = Value.qnil,

    /// `ObjectSpace::WeakMap.allocate`
    fn alloc(rt: *Runtime, class: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const cls = scope.holdRef(class);

        const words = try rt.heap.allocCell(@sizeOf(RWeakMap));
        const m: *RWeakMap = @ptrCast(words.ptr);
        m.* = .{ .header = .{ .bits = .embedded(.weak_map, cls.get()), .class = cls.get() } };
        return Value.fromHeapPtr(m);
    }
};

/// `Primitive.rb_weakmap_setup(klass)`: `ObjectSpace::WeakMap` allocates `RWeakMap`s.
pub fn primSetup(rt: *Runtime, klass: Value) Error!Value {
    try rt.defineAllocFunc(klass, RWeakMap.alloc);
    return Value.qnil;
}

pub const WeakMapTable = struct {
    header: ObjectHeader,
    cap: u32,
    /// Entries that aren't empty, deleted and dead ones included: what a probe walks past.
    used: u32,
    // `cap` entries follow the header.

    pub const Entry = struct {
        /// The key's hash with the low four bits replaced by the flags below.
        meta: u64,
        key: Value,
        value: Value,

        /// Taken: a probe for another key keeps going past it.
        const occupied: u64 = 1 << 0;
        /// Removed by `delete`. Stays taken until a rebuild drops it.
        const deleted: u64 = 1 << 1;
        /// The key was a heap object when stored, so reading nil means the collector
        /// cleared it.
        const key_heap: u64 = 1 << 2;
        const value_heap: u64 = 1 << 3;
        const hash_mask: u64 = ~@as(u64, 0xf);

        fn isLive(self: *const Entry) bool {
            if (self.meta & occupied == 0 or self.meta & deleted != 0) return false;
            if (self.meta & key_heap != 0 and !self.key.isHeapObject()) return false;
            if (self.meta & value_heap != 0 and !self.value.isHeapObject()) return false;
            return true;
        }
    };

    const min_cap = 8;

    pub fn cellSize(cap: u32) usize {
        return @sizeOf(WeakMapTable) + @as(usize, cap) * @sizeOf(Entry);
    }

    fn init(rt: *Runtime, cap: u32) !Value {
        std.debug.assert(std.math.isPowerOfTwo(cap));
        const words = try rt.heap.allocCell(cellSize(cap));
        const t: *WeakMapTable = @ptrCast(words.ptr);
        t.* = .{ .header = .{ .bits = .{ .layout = .weak_map_table } }, .cap = cap, .used = 0 };
        // All zero: `meta` says empty, and both slots are `absent`, which no
        // collector visits.
        @memset(std.mem.sliceAsBytes(t.entries()), 0);
        return Value.fromHeapPtr(t);
    }

    fn entries(self: *WeakMapTable) []Entry {
        const base: [*]Entry = @ptrCast(@alignCast(@as([*]u8, @ptrCast(self)) + @sizeOf(WeakMapTable)));
        return base[0..self.cap];
    }

    /// From the bits above the flags, so a hash and the `meta` it became probe alike.
    fn probeStart(hash: u64, mask: u32) u32 {
        return @truncate((hash >> 4) & mask);
    }

    fn find(self: *WeakMapTable, key: Value, hash: u64) ?*Entry {
        const mask = self.cap - 1;
        var i = probeStart(hash, mask);
        var d: u32 = 0;
        while (true) {
            const e = &self.entries()[i];
            if (e.meta & Entry.occupied == 0) return null;
            if (e.isLive() and e.meta & Entry.hash_mask == hash & Entry.hash_mask and e.key == key) return e;
            d += 1;
            i = (i + d) & mask;
        }
    }

    /// The first entry on `hash`'s probe path a new key can take: an empty one, or
    /// one that is deleted or dead. Only once `find` has said the key isn't here.
    fn freeEntry(self: *WeakMapTable, hash: u64) *Entry {
        const mask = self.cap - 1;
        var i = probeStart(hash, mask);
        var d: u32 = 0;
        while (true) {
            const e = &self.entries()[i];
            if (!e.isLive()) return e;
            d += 1;
            i = (i + d) & mask;
        }
    }

    fn liveCount(self: *WeakMapTable) u32 {
        var n: u32 = 0;
        for (self.entries()) |*e| n += @intFromBool(e.isLive());
        return n;
    }

    /// Both halves of every entry not deleted: a collector clears the ones whose object
    /// died and repoints the rest.
    pub fn forEachWeakRef(self: *WeakMapTable, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
        for (self.entries()) |*e| {
            if (e.meta & Entry.occupied == 0 or e.meta & Entry.deleted != 0) continue;
            if (e.key.isHeapObject()) visit(ctx, &e.key);
            if (e.value.isHeapObject()) visit(ctx, &e.value);
        }
    }
};

/// Identity, as WeakMap compares keys: an object's identity hash survives a move.
fn hashOf(key: Value) u64 {
    return if (key.isHeapObject()) object.identityHash(key) else object.immediateHash(key.raw());
}

fn heapFlags(key: Value, value: Value) u64 {
    return (if (key.isHeapObject()) WeakMapTable.Entry.key_heap else 0) | (if (value.isHeapObject()) WeakMapTable.Entry.value_heap else 0);
}

fn tableOf(map: Value) ?*WeakMapTable {
    if (!map.isHeapObject() or map.header().bits.layout != .weak_map) return null;
    const t = map.cast(RWeakMap).table;
    return if (t.isHeapObject()) t.cast(WeakMapTable) else null;
}

/// Makes room for one more entry in `map`'s table, creating it or rebuilding it when
/// it is three-quarters full. The rebuild drops deleted and dead entries, so it can
/// come out the same size or smaller.
fn ensureRoom(rt: *Runtime, map: anytype) !*WeakMapTable {
    if (tableOf(map.get())) |t| {
        if (@as(u64, t.used + 1) * 4 <= @as(u64, t.cap) * 3) return t;
    }

    const scope = rt.newScope();
    defer scope.release();
    const live = if (tableOf(map.get())) |t| t.liveCount() else 0;
    const cap = std.math.ceilPowerOfTwo(u32, @max(WeakMapTable.min_cap, (live + 1) * 2)) catch return error.OutOfMemory;
    const fresh = scope.holdRef(try WeakMapTable.init(rt, cap));

    // A collection during `init` may have cleared or moved entries, so read the old
    // table only now. Nothing allocates from here on.
    const to = fresh.get().cast(WeakMapTable);
    if (tableOf(map.get())) |from| {
        for (from.entries()) |*e| {
            if (!e.isLive()) continue;
            const slot = to.freeEntry(e.meta);
            slot.meta = e.meta;
            rt.heap.writeRef(fresh.get(), &slot.key, e.key);
            rt.heap.writeRef(fresh.get(), &slot.value, e.value);
            to.used += 1;
        }
    }
    rt.heap.writeRef(map.get(), &map.get().cast(RWeakMap).table, fresh.get());
    return fresh.get().cast(WeakMapTable);
}

/// `Primitive.rb_weakmap_aref(map, key)`: the value stored for `key`, or nil.
pub fn primAref(_: *Runtime, map: Value, key: Value) Error!Value {
    const t = tableOf(map) orelse return Value.qnil;
    const e = t.find(key, hashOf(key)) orelse return Value.qnil;
    return e.value;
}

/// `Primitive.rb_weakmap_key_p(map, key)`
pub fn primKeyP(_: *Runtime, map: Value, key: Value) Error!Value {
    const t = tableOf(map) orelse return Value.qfalse;
    return Value.fromBool(t.find(key, hashOf(key)) != null);
}

/// `Primitive.rb_weakmap_aset(map, key, value)` -> `value`
pub fn primAset(rt: *Runtime, map_arg: Value, key_arg: Value, value_arg: Value) Error!Value {
    if (map_arg.isFrozen()) return rt.raiseFrozen(map_arg);
    const scope = rt.newScope();
    defer scope.release();
    const map = scope.holdRef(map_arg);
    const key = scope.holdRef(key_arg);
    const value = scope.holdRef(value_arg);
    // Before anything allocates: a key that moves keeps the hash it had.
    const hash = hashOf(key.get());

    if (tableOf(map.get())) |t| {
        if (t.find(key.get(), hash)) |e| {
            e.meta = (e.meta & ~WeakMapTable.Entry.value_heap) | heapFlags(Value.qnil, value.get());
            rt.heap.writeRef(Value.fromHeapPtr(t), &e.value, value.get());
            return value.get();
        }
    }

    const t = try ensureRoom(rt, &map);
    const e = t.freeEntry(hash);
    if (e.meta & WeakMapTable.Entry.occupied == 0) t.used += 1;
    e.meta = (hash & WeakMapTable.Entry.hash_mask) | WeakMapTable.Entry.occupied | heapFlags(key.get(), value.get());
    rt.heap.writeRef(Value.fromHeapPtr(t), &e.key, key.get());
    rt.heap.writeRef(Value.fromHeapPtr(t), &e.value, value.get());
    return value.get();
}

/// `Primitive.rb_weakmap_delete(map, key)` -> the value that was stored, or nil.
pub fn primDelete(rt: *Runtime, map: Value, key: Value) Error!Value {
    if (map.isFrozen()) return rt.raiseFrozen(map);
    const t = tableOf(map) orelse return Value.qnil;
    const e = t.find(key, hashOf(key)) orelse return Value.qnil;
    const value = e.value;
    e.meta |= WeakMapTable.Entry.deleted;
    // Immediates, so no barrier: the table just stops pointing at either object.
    e.key = Value.qnil;
    e.value = Value.qnil;
    return value;
}

/// `Primitive.rb_weakmap_size(map)`
pub fn primSize(_: *Runtime, map: Value) Error!Value {
    const t = tableOf(map) orelse return Value.fromInt(0);
    return Value.fromInt(t.liveCount());
}

/// `Primitive.rb_weakmap_entries(map)` -> `[key, value, key, value, ...]`, a strong
/// snapshot for iterating, so a collection mid-`each` cannot pull entries out.
pub fn primEntries(rt: *Runtime, map_arg: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const map = scope.holdRef(map_arg);
    const live = if (tableOf(map.get())) |t| t.liveCount() else 0;
    const out = scope.hold(RArray, try RArray.init(rt, @as(usize, live) * 2, rt.cArray));
    // The allocation may have collected, which only ever removes entries, so what is
    // live now still fits.
    const t = tableOf(map.get()) orelse return out.get();
    for (t.entries()) |*e| {
        if (!e.isLive()) continue;
        out.ptr().pushPresized(rt.heap, e.key);
        out.ptr().pushPresized(rt.heap, e.value);
    }
    return out.get();
}

const testing = std.testing;
const Process = @import("process.zig").Process;
const RString = @import("string.zig").RString;

fn expectEval(src: []const u8, want: []const u8) !void {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    const result = try vm.evalString(mem, src);
    try testing.expectEqualStrings(want, result.cast(RString).slice());
}

test "an entry stays while both halves are held and goes once either dies" {
    try expectEval(
        \\m = ObjectSpace::WeakMap.new
        \\k = Object.new
        \\v = Object.new
        \\m[k] = v
        \\1.times { m[Object.new] = v }
        \\1.times { m[k.dup] = Object.new }
        \\GC.start
        \\[m.size, m[k].equal?(v), m.key?(k)].inspect
    , "[1, true, true]");
}

test "an entry follows its key and value through collections" {
    try expectEval(
        \\m = ObjectSpace::WeakMap.new
        \\keys = (0...200).map { Object.new }
        \\vals = (0...200).map { |i| "v#{i}" }
        \\keys.each_with_index { |k, i| m[k] = vals[i] }
        \\3.times { GC.start }
        \\[m.size, keys.each_with_index.all? { |k, i| m[k].equal?(vals[i]) }].inspect
    , "[200, true]");
}

test "immediates are keys and values that never die" {
    try expectEval(
        \\m = ObjectSpace::WeakMap.new
        \\m[nil] = 1
        \\m[:sym] = nil
        \\m[42] = true
        \\GC.start
        \\[m.size, m[nil], m.key?(:sym), m[:sym], m[42], m.key?(43)].inspect
    , "[3, 1, true, nil, true, false]");
}

test "deleting reuses the entry and leaves other keys findable" {
    try expectEval(
        \\m = ObjectSpace::WeakMap.new
        \\ks = (0...50).map { Object.new }
        \\ks.each { |k| m[k] = k }
        \\ks.each_with_index { |k, i| m.delete(k) if i.even? }
        \\ks.each_with_index { |k, i| m[k] = i if i % 4 == 0 }
        \\[m.size, ks.each_with_index.all? { |k, i| i.odd? ? m[k].equal?(k) : (i % 4 == 0 ? m[k] == i : !m.key?(k)) }].inspect
    , "[38, true]");
}
